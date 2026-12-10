-- =====================================================================
-- Phase 28 · One-time 1-month purchase (card or PromptPay QR), plans and add-ons
-- =====================================================================
-- • A member can buy Plus / Premium / an add-on for 30 days, paid once (Stripe Checkout
--   in payment mode, THB, card or PromptPay). No auto-renew, nothing is charged again.
-- • The Stripe webhook (checkout.session.completed / async_payment_succeeded) calls
--   kfp_apply_onetime(): one payments row + one user_entitlements row (reason 'onetime'),
--   once per Checkout Session (idempotent). Access starts when the time already held for that
--   plan (same or higher plan) ends, so buying again early never loses days. A lower plan's
--   one-time days that overlap a newly bought higher plan move to after it.
-- • A full refund (charge.refunded) revokes that purchase's access; a partial refund keeps it.
-- • Admin "set plan / set add-ons / revoke / extend" leave paid one-time access alone
--   (same as a paid subscription — refund it in Stripe instead).
-- Additive and re-runnable.
-- =====================================================================

alter table public.payments add column if not exists purchase_kind text not null default 'subscription';
alter table public.payments add column if not exists payment_method_type text;
alter table public.payments add column if not exists provider_checkout_session_id text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'payments_purchase_kind_chk') then
    alter table public.payments add constraint payments_purchase_kind_chk check (purchase_kind in ('subscription', 'onetime'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'payments_method_type_chk') then
    alter table public.payments add constraint payments_method_type_chk check (payment_method_type is null or payment_method_type ~ '^[a-z_]{2,32}$');
  end if;
end $$;
create unique index if not exists payments_checkout_session_uidx
  on public.payments (provider, provider_checkout_session_id) where provider_checkout_session_id is not null;

alter table public.user_entitlements add column if not exists payment_id uuid references public.payments(id) on delete set null;
create unique index if not exists user_entitlements_payment_uidx
  on public.user_entitlements (payment_id) where payment_id is not null;
create index if not exists user_entitlements_onetime_idx
  on public.user_entitlements (user_id, plan_id, expires_at) where reason = 'onetime' and revoked_at is null;

-- ---------------------------------------------------------------------
-- webhook → access (service_role only)
-- p: user_id, plan_id, session_id, payment_intent_id, charge_id, customer_id, currency,
--    amount_minor, paid_at, receipt_url, method, days
-- ---------------------------------------------------------------------
create or replace function public.kfp_apply_onetime(p jsonb)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare
  v_user uuid := nullif(p->>'user_id', '')::uuid;
  v_plan text := p->>'plan_id';
  v_sess text := p->>'session_id';
  v_days int := coalesce((p->>'days')::int, 30);
  v_cur text := upper(coalesce(p->>'currency', ''));
  v_amt bigint := coalesce((p->>'amount_minor')::bigint, 0);
  v_method text := nullif(lower(coalesce(p->>'method', '')), '');
  v_kind text; v_sort int; v_name text;
  v_pay public.payments; v_ent_id uuid;
  v_base timestamptz; v_end timestamptz; v_cursor timestamptz; v_dur interval;
  r record;
begin
  if v_user is null or coalesce(v_plan, '') = '' or coalesce(v_sess, '') = '' then
    raise exception 'invalid_payload' using errcode = '22023';
  end if;
  if v_days < 1 or v_days > 366 or v_amt < 0 or v_cur !~ '^[A-Z]{3}$' then raise exception 'invalid_payload' using errcode = '22023'; end if;
  if v_method is not null and v_method !~ '^[a-z_]{2,32}$' then v_method := null; end if;
  select kind, sort, name into v_kind, v_sort, v_name from public.plans where id = v_plan;
  if v_kind is null or v_plan = 'free' then raise exception 'unknown_plan' using errcode = '22023'; end if;
  if not exists (select 1 from auth.users where id = v_user) then raise exception 'user_not_found' using errcode = 'P0002'; end if;

  perform pg_advisory_xact_lock(hashtextextended('kfp_onetime:' || v_user::text, 0));
  select * into v_pay from public.payments where provider = 'stripe' and provider_checkout_session_id = v_sess;
  if found then
    return jsonb_build_object('payment_id', v_pay.id, 'duplicate', true,
      'entitlement_id', (select id from public.user_entitlements where payment_id = v_pay.id));
  end if;

  -- start when the time already held ends (this plan or a higher one; an add-on: the same add-on)
  select max(x) into v_base from (
    select e.expires_at as x from public.user_entitlements e join public.plans ep on ep.id = e.plan_id
    where e.user_id = v_user and e.revoked_at is null and e.expires_at > now()
      and (e.plan_id = v_plan or (v_kind = 'plan' and ep.kind = 'plan' and ep.sort >= v_sort))
    union all
    select s.current_period_end from public.subscriptions s join public.plans sp on sp.id = s.plan_id
    where s.user_id = v_user and s.status in ('active', 'trialing') and s.current_period_end > now()
      and (s.plan_id = v_plan or (v_kind = 'plan' and sp.kind = 'plan' and sp.sort >= v_sort))
  ) t;
  v_base := greatest(now(), coalesce(v_base, now()));
  v_end := v_base + make_interval(days => v_days);

  insert into public.payments (user_id, provider, provider_payment_intent_id, provider_charge_id, provider_checkout_session_id,
                               plan_id, billing_interval, currency, amount_due_minor, amount_paid_minor, status,
                               period_start, period_end, hosted_invoice_url, paid_at, purchase_kind, payment_method_type)
  values (v_user, 'stripe', p->>'payment_intent_id', p->>'charge_id', v_sess,
          v_plan, null, v_cur, v_amt, v_amt, 'paid',
          v_base, v_end, case when p->>'receipt_url' ~ '^https://' then p->>'receipt_url' end,
          coalesce((p->>'paid_at')::timestamptz, now()), 'onetime', v_method)
  returning * into v_pay;

  insert into public.user_entitlements (user_id, plan_id, starts_at, expires_at, reason, note, payment_id)
  values (v_user, v_plan, v_base, v_end, 'onetime',
          'ซื้อครั้งเดียว ' || v_days || ' วัน' || case v_method when 'promptpay' then ' · PromptPay' when 'card' then ' · บัตร' else '' end,
          v_pay.id)
  returning id into v_ent_id;

  -- a lower plan's one-time days that overlap this purchase move to after it (nothing is lost)
  if v_kind = 'plan' then
    v_cursor := v_end;
    for r in select e.id, e.starts_at, e.expires_at, e.payment_id
             from public.user_entitlements e join public.plans ep on ep.id = e.plan_id
             where e.user_id = v_user and e.revoked_at is null and e.reason = 'onetime'
               and ep.kind = 'plan' and ep.sort < v_sort and e.expires_at > now()
             order by e.starts_at, e.created_at
    loop
      v_dur := r.expires_at - greatest(r.starts_at, now());
      update public.user_entitlements set starts_at = v_cursor, expires_at = v_cursor + v_dur where id = r.id;
      update public.payments set period_start = v_cursor, period_end = v_cursor + v_dur where id = r.payment_id;
      v_cursor := v_cursor + v_dur;
    end loop;
  end if;

  insert into public.user_notices (user_id, kind, items, expires_at, ref)
  values (v_user, 'purchase',
          (select coalesce(jsonb_agg(x || '{"once": true}'::jsonb), '[]'::jsonb) from jsonb_array_elements(public.kfp_notice_items(array[v_plan])) x),
          v_end, 'once:' || v_sess)
  on conflict (user_id, ref) do nothing;

  return jsonb_build_object('payment_id', v_pay.id, 'entitlement_id', v_ent_id, 'starts_at', v_base, 'expires_at', v_end, 'duplicate', false);
end;
$$;
revoke all on function public.kfp_apply_onetime(jsonb) from public, anon, authenticated;
grant execute on function public.kfp_apply_onetime(jsonb) to service_role;

-- ---------------------------------------------------------------------
-- checkout context: + held_until (one-time purchases chain after it; a cap stops buying years ahead)
-- ---------------------------------------------------------------------
create or replace function public.kfp_checkout_context(p jsonb)
returns jsonb
language sql stable security definer
set search_path = public
as $$
  select jsonb_build_object(
    'user_id',     u.id,
    'email',       u.email,
    'verified',    u.email_confirmed_at is not null,
    'legacy',      coalesce(u.email, '') ilike '%@kfp.example.com',
    'suspended',   coalesce(pr.suspended_at is not null, false),
    'kind',        (select pl.kind from public.plans pl where pl.id = p->>'plan' and pl.active),
    'price',       (select to_jsonb(pp) from public.plan_prices pp
                    where pp.active and pp.provider = 'stripe'
                      and pp.plan_id = p->>'plan' and pp.billing_interval = p->>'interval' and pp.currency = upper(p->>'currency')),
    'customer_id', (select bc.provider_customer_id from public.billing_customers bc
                    where bc.user_id = u.id and bc.provider = 'stripe'),
    -- the member's PLAN subscription (add-ons are separate)
    'active_subscription', (select jsonb_build_object(
                        'id', s.provider_subscription_id, 'plan', s.plan_id, 'status', s.status,
                        'cancel_at_period_end', s.cancel_at_period_end, 'billing_interval', s.billing_interval,
                        'currency', s.currency, 'current_period_end', s.current_period_end)
                    from public.subscriptions s join public.plans pl on pl.id = s.plan_id and pl.kind = 'plan'
                    where s.user_id = u.id and s.provider = 'stripe'
                      and s.status in ('active', 'trialing', 'past_due', 'unpaid')
                    order by s.created_at desc limit 1),
    -- live subscription of the requested add-on
    'active_addon', (select jsonb_build_object(
                        'id', s.provider_subscription_id, 'plan', s.plan_id, 'status', s.status,
                        'cancel_at_period_end', s.cancel_at_period_end, 'billing_interval', s.billing_interval,
                        'currency', s.currency, 'current_period_end', s.current_period_end)
                    from public.subscriptions s join public.plans pl on pl.id = s.plan_id and pl.kind = 'addon'
                    where s.user_id = u.id and s.provider = 'stripe' and s.plan_id = p->>'plan'
                      and s.status in ('active', 'trialing', 'past_due', 'unpaid')
                    order by s.created_at desc limit 1),
    -- latest end of time already held for this plan (same or higher plan) / add-on: one-time purchases chain after it
    'held_until', (select max(e.expires_at) from public.user_entitlements e
                   join public.plans ep on ep.id = e.plan_id
                   join public.plans rp on rp.id = p->>'plan'
                   where e.user_id = u.id and e.revoked_at is null and e.expires_at > now()
                     and (e.plan_id = rp.id or (rp.kind = 'plan' and ep.kind = 'plan' and ep.sort >= rp.sort))),
    -- the member's plan already gives everything the add-on gives (its features, and no limit where the add-on lifts one)
    'addon_included', (select coalesce((select bool_and(coalesce((bp.features->>j.key)::boolean, false))
                                        from jsonb_each(ap.features) j where j.value = 'true'::jsonb), true)
                          and coalesce((select bool_and(bp.limits->l.key is null or bp.limits->l.key = 'null'::jsonb)
                                        from jsonb_each(ap.limits) l), true)
                       from public.plans ap
                       cross join lateral (select pl2.features, pl2.limits from public.kfp_effective_plan(u.id) ep
                                           join public.plans pl2 on pl2.id = ep.plan_id) bp
                       where ap.id = p->>'plan' and ap.kind = 'addon'))
  from auth.users u
  left join public.profiles pr on pr.user_id = u.id
  where u.id = (p->>'user_id')::uuid
$$;
revoke all on function public.kfp_checkout_context(jsonb) from public, anon, authenticated;
grant execute on function public.kfp_checkout_context(jsonb) to service_role;

-- ---------------------------------------------------------------------
-- refunds: a fully refunded one-time purchase loses its access
-- ---------------------------------------------------------------------
create or replace function public.kfp_apply_refund(p jsonb)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare
  v_provider text := coalesce(p->>'provider', 'stripe');
  v_pay public.payments;
  r jsonb;
  v_ref bigint := coalesce((p->>'amount_refunded_minor')::bigint, 0);
  n_rev int := 0;
begin
  select * into v_pay from public.payments
  where provider = v_provider and (
        (p->>'provider_invoice_id' is not null and provider_invoice_id = p->>'provider_invoice_id')
     or (p->>'provider_charge_id' is not null and provider_charge_id = p->>'provider_charge_id')
     or (p->>'provider_payment_intent_id' is not null and provider_payment_intent_id = p->>'provider_payment_intent_id'))
  order by created_at desc limit 1
  for update;
  if v_pay.id is null then
    raise exception 'payment for charge % not found', p->>'provider_charge_id' using errcode = 'P0002';
  end if;

  for r in select * from jsonb_array_elements(coalesce(p->'refunds', '[]'::jsonb)) loop
    insert into public.payment_refunds (payment_id, provider, provider_refund_id, amount_minor, currency, status, reason)
    values (v_pay.id, v_provider, r->>'id', (r->>'amount_minor')::bigint, upper(coalesce(p->>'currency', v_pay.currency)),
            coalesce(r->>'status', 'succeeded'), r->>'reason')
    on conflict (provider, provider_refund_id) where provider_refund_id is not null
    do update set payment_id = excluded.payment_id, status = excluded.status, amount_minor = excluded.amount_minor, reason = excluded.reason;
  end loop;

  v_ref := least(greatest(v_ref, 0), v_pay.amount_paid_minor);
  update public.payments set
    amount_refunded_minor = v_ref,
    provider_charge_id = coalesce(provider_charge_id, p->>'provider_charge_id'),
    status = case when v_ref <= 0 then status
                  when v_ref >= amount_paid_minor then 'refunded'
                  else 'partially_refunded' end
  where id = v_pay.id;
  -- a fully refunded one-time purchase takes its access back (a partial refund keeps it)
  if v_pay.purchase_kind = 'onetime' and v_ref > 0 and v_ref >= v_pay.amount_paid_minor then
    update public.user_entitlements set revoked_at = now()
    where payment_id = v_pay.id and revoked_at is null;
    get diagnostics n_rev = row_count;
  end if;
  return jsonb_build_object('payment_id', v_pay.id, 'amount_refunded_minor', v_ref, 'access_revoked', n_rev);
end;
$$;
revoke all on function public.kfp_apply_refund(jsonb) from public, anon, authenticated;
grant execute on function public.kfp_apply_refund(jsonb) to service_role;

-- ---------------------------------------------------------------------
-- admin tools leave paid one-time access alone (same as a paid subscription)
-- ---------------------------------------------------------------------
create or replace function public.admin_set_plan(p_user uuid, p_plan text, p_expires_at timestamptz, p_reason text)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  v_before jsonb; v_after jsonb; n int; had boolean;
begin
  perform public.kfp_require_admin('admin');
  perform public.kfp_guard_target(p_user, me, p_reason);
  if p_plan not in ('free', 'plus', 'premium') then raise exception 'invalid_plan' using errcode = '22023'; end if;
  if p_expires_at is not null and (p_expires_at <= now() or p_expires_at > now() + interval '10 years') then
    raise exception 'invalid_expiry' using errcode = '22023';
  end if;
  v_before := public.kfp_access_snapshot(p_user);
  had := exists (select 1 from public.user_entitlements e where e.user_id = p_user and e.revoked_at is null and e.plan_id = p_plan
                   and e.reason <> 'staff' and (e.expires_at is null or e.expires_at > now()));
  -- replace every granted PLAN (admin grants + legacy launch); add-on grants and staff access stay
  update public.user_entitlements e set revoked_at = now(), revoked_by = me
  from public.plans p
  where e.user_id = p_user and e.revoked_at is null and e.reason not in ('staff', 'onetime') and p.id = e.plan_id and p.kind = 'plan';
  get diagnostics n = row_count;
  if p_plan <> 'free' then
    insert into public.user_entitlements (user_id, plan_id, expires_at, reason, note, granted_by)
    values (p_user, p_plan, p_expires_at, 'admin_grant', left(p_reason, 500), me);
    if not had then
      insert into public.user_notices (user_id, kind, items, expires_at, ref, created_by)
      values (p_user, 'gift', public.kfp_notice_items(array[p_plan]), p_expires_at, 'gift:' || gen_random_uuid(), me);
    end if;
  end if;
  v_after := public.kfp_access_snapshot(p_user);
  perform public.kfp_audit(case when p_plan = 'free' then 'plan.revoke_all' else 'plan.grant' end,
    p_user, 'user_entitlements', null, v_before,
    v_after || jsonb_build_object('requested_plan', p_plan, 'expires_at', p_expires_at, 'replaced', n), p_reason);
  return v_after;
end;
$$;
revoke all on function public.admin_set_plan(uuid, text, timestamptz, text) from public, anon;
grant execute on function public.admin_set_plan(uuid, text, timestamptz, text) to authenticated;

create or replace function public.admin_set_addons(p_user uuid, p_addons text[], p_expires_at timestamptz, p_reason text)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  v_before jsonb; v_after jsonb; want text[]; prev text[]; fresh text[]; bad text; n int;
begin
  perform public.kfp_require_admin('admin');
  perform public.kfp_guard_target(p_user, me, p_reason);
  want := coalesce((select array_agg(distinct x) from unnest(coalesce(p_addons, '{}')) x where x is not null and x <> ''), '{}');
  select x into bad from unnest(want) x
  where not exists (select 1 from public.plans p where p.id = x and p.kind = 'addon' and p.active) limit 1;
  if bad is not null then raise exception 'invalid_addon' using errcode = '22023'; end if;
  if p_expires_at is not null and (p_expires_at <= now() or p_expires_at > now() + interval '10 years') then
    raise exception 'invalid_expiry' using errcode = '22023';
  end if;
  v_before := public.kfp_access_snapshot(p_user);
  prev := coalesce((select array_agg(distinct e.plan_id) from public.user_entitlements e join public.plans p on p.id = e.plan_id and p.kind = 'addon'
                    where e.user_id = p_user and e.revoked_at is null and e.reason <> 'staff' and (e.expires_at is null or e.expires_at > now())), '{}');
  update public.user_entitlements e set revoked_at = now(), revoked_by = me
  from public.plans p
  where e.user_id = p_user and e.revoked_at is null and e.reason not in ('staff', 'onetime') and p.id = e.plan_id and p.kind = 'addon';
  get diagnostics n = row_count;
  insert into public.user_entitlements (user_id, plan_id, expires_at, reason, note, granted_by)
  select p_user, x, p_expires_at, 'admin_grant', left(p_reason, 500), me from unnest(want) x;
  fresh := coalesce((select array_agg(x) from unnest(want) x where not (x = any (prev))), '{}');
  if cardinality(fresh) > 0 then
    insert into public.user_notices (user_id, kind, items, expires_at, ref, created_by)
    values (p_user, 'gift', public.kfp_notice_items(fresh), p_expires_at, 'gift:' || gen_random_uuid(), me);
  end if;
  v_after := public.kfp_access_snapshot(p_user);
  perform public.kfp_audit('addon.set', p_user, 'user_entitlements', null, v_before,
    v_after || jsonb_build_object('addons', to_jsonb(want), 'expires_at', p_expires_at, 'replaced', n), p_reason);
  return v_after;
end;
$$;
revoke all on function public.admin_set_addons(uuid, text[], timestamptz, text) from public, anon;
grant execute on function public.admin_set_addons(uuid, text[], timestamptz, text) to authenticated;

create or replace function public.admin_revoke_access(p_user uuid, p_reason text)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare me uuid := auth.uid(); v_before jsonb; v_after jsonb; n int;
begin
  perform public.kfp_require_admin('admin');
  perform public.kfp_guard_target(p_user, me, p_reason);
  v_before := public.kfp_access_snapshot(p_user);
  update public.user_entitlements set revoked_at = now(), revoked_by = me
  where user_id = p_user and revoked_at is null and reason <> 'onetime';
  get diagnostics n = row_count;
  v_after := public.kfp_access_snapshot(p_user);
  perform public.kfp_audit('plan.revoke', p_user, 'user_entitlements', null, v_before, v_after || jsonb_build_object('revoked', n), p_reason);
  return v_after || jsonb_build_object('revoked', n);
end;
$$;
revoke all on function public.admin_revoke_access(uuid, text) from public, anon;
grant execute on function public.admin_revoke_access(uuid, text) to authenticated;

create or replace function public.admin_extend_access(p_user uuid, p_days int, p_reason text)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  eff record; g public.user_entitlements;
  v_before jsonb; v_after jsonb; v_until timestamptz;
begin
  perform public.kfp_require_admin('admin');
  perform public.kfp_guard_target(p_user, me, p_reason);
  if p_days is null or p_days < 1 or p_days > 3650 then raise exception 'invalid_days' using errcode = '22023'; end if;
  select * into eff from public.kfp_effective_plan(p_user) limit 1;
  if eff.plan_id = 'free' then raise exception 'nothing_to_extend' using errcode = '22023'; end if;
  if eff.valid_until is null then raise exception 'no_expiry' using errcode = '22023'; end if;
  v_before := public.kfp_access_snapshot(p_user);
  v_until := eff.valid_until + make_interval(days => p_days);
  select * into g from public.user_entitlements
  where user_id = p_user and revoked_at is null and plan_id = eff.plan_id and expires_at = eff.valid_until
    and eff.source not like 'subscription:%' and reason <> 'onetime'
  order by created_at desc limit 1 for update;
  if found then
    update public.user_entitlements set expires_at = v_until where id = g.id;
  else
    insert into public.user_entitlements (user_id, plan_id, starts_at, expires_at, reason, note, granted_by)
    values (p_user, eff.plan_id, now(), v_until, 'admin_grant', left('extend: ' || p_reason, 500), me);
  end if;
  v_after := public.kfp_access_snapshot(p_user);
  perform public.kfp_audit('plan.extend', p_user, 'user_entitlements', g.id::text, v_before,
    v_after || jsonb_build_object('days', p_days, 'until', v_until), p_reason);
  return v_after;
end;
$$;
revoke all on function public.admin_extend_access(uuid, int, text) from public, anon;
grant execute on function public.admin_extend_access(uuid, int, text) to authenticated;
