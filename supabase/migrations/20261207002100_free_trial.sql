-- =====================================================================
-- Korea Finance Planner · Free trial of Premium (07/12/2026) — migration 2100
--
--  • app_settings  ('free_trial' → {"days": 0 | 7 | 30})  — admins switch the offer off / 7 days / 30 days
--  • user_trial    one row per member: has this person used their trial?  (admin can tick / untick)
--  • trial_claims  every claim with its device id, a coarse browser fingerprint and the IP address
--
--  Member API   get_trial_offer(device, fp)  → may this browser / account see the button?  (anon too: days only + device check)
--               claim_trial(device, fp, steps) → grants Premium for N days (entitlement reason 'trial') + a "trial" pop-up
--  Admin API    admin_trial_setting() / admin_set_trial_setting(days, reason)
--               admin_trial_status(user) / admin_set_trial_used(user, used, reason)
--
--  One trial per person AND per device:
--    · the account has used it (claimed, or ticked by an admin)                      → no button
--    · the same device id claimed before (not released by an admin)                  → no button, and the new account is ticked automatically
--    · same browser fingerprint + same IP within 30 days                             → no button (catches a cleared browser)
--  An admin un-tick releases that person's own claims and lets them claim once more (device checks skipped for that one claim).
--
-- Additive and re-runnable. Rollback: drop the 6 functions, tables trial_claims / user_trial / app_settings,
-- and restore the user_notices kind check to ('purchase', 'gift').
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. tables (no browser access; functions only)
-- ---------------------------------------------------------------------
create table if not exists public.app_settings (
  key        text primary key check (key ~ '^[a-z][a-z0-9_]{1,39}$'),
  value      jsonb not null,
  updated_at timestamptz not null default now(),
  updated_by uuid references auth.users(id) on delete set null
);
alter table public.app_settings enable row level security;
revoke all on public.app_settings from anon, authenticated, public;
grant select, insert, update, delete on public.app_settings to service_role;
comment on table public.app_settings is 'Site-wide switches set by admins (e.g. free_trial). Read through functions only.';
insert into public.app_settings (key, value) values ('free_trial', '{"days": 0}') on conflict (key) do nothing;

create table if not exists public.user_trial (
  user_id        uuid primary key references auth.users(id) on delete cascade,
  used           boolean not null default true,
  source         text not null default 'claim' check (source in ('claim', 'admin', 'device_match')),
  admin_override boolean not null default false,   -- un-ticked by an admin: next claim skips the device checks
  note           text not null default '',
  updated_at     timestamptz not null default now(),
  updated_by     uuid references auth.users(id) on delete set null
);
alter table public.user_trial enable row level security;
revoke all on public.user_trial from anon, authenticated, public;
grant select, insert, update, delete on public.user_trial to service_role;
comment on table public.user_trial is 'Has this member used the free trial? Ticked by a claim, by an admin, or automatically when the device already claimed.';

create table if not exists public.trial_claims (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid references auth.users(id) on delete set null,   -- kept after account deletion: the device stays used
  device_id   text not null check (device_id ~ '^[A-Za-z0-9_-]{16,64}$'),
  fp          text not null default '' check (fp ~ '^[a-f0-9]{0,64}$'),
  ip          text,
  days        int not null check (days in (7, 30)),
  steps       jsonb not null default '{}'::jsonb,
  claimed_at  timestamptz not null default now(),
  released_at timestamptz,
  released_by uuid references auth.users(id) on delete set null
);
create index if not exists trial_claims_device_idx on public.trial_claims (device_id) where released_at is null;
create index if not exists trial_claims_fp_ip_idx on public.trial_claims (fp, ip, claimed_at) where released_at is null;
create index if not exists trial_claims_user_idx on public.trial_claims (user_id);
alter table public.trial_claims enable row level security;
revoke all on public.trial_claims from anon, authenticated, public;
grant select, insert, update, delete on public.trial_claims to service_role;
comment on table public.trial_claims is 'Every free-trial claim with device id, coarse fingerprint and IP (abuse check only).';

-- the trial gets its own celebration pop-up
alter table public.user_notices drop constraint if exists user_notices_kind_check;
alter table public.user_notices add constraint user_notices_kind_check check (kind in ('purchase', 'gift', 'trial'));

-- ---------------------------------------------------------------------
-- 2. internal helpers
-- ---------------------------------------------------------------------
create or replace function public.kfp_trial_days()
returns int
language sql stable security definer
set search_path = public
as $$
  select coalesce((select case when value->>'days' in ('7', '30') then (value->>'days')::int end
                   from public.app_settings where key = 'free_trial'), 0)
$$;
revoke all on function public.kfp_trial_days() from public, anon, authenticated;

-- caller IP as seen by the API gateway (first X-Forwarded-For hop); null outside an API request
create or replace function public.kfp_request_ip()
returns text
language plpgsql stable security definer
set search_path = public
as $$
declare h jsonb; v text;
begin
  begin h := nullif(current_setting('request.headers', true), '')::jsonb; exception when others then h := null; end;
  v := coalesce(h->>'cf-connecting-ip', split_part(coalesce(h->>'x-forwarded-for', ''), ',', 1), h->>'x-real-ip');
  v := nullif(btrim(v), '');
  if v is null or length(v) > 45 or v !~ '^[0-9A-Fa-f:.]+$' then return null; end if;
  return v;
end;
$$;
revoke all on function public.kfp_request_ip() from public, anon, authenticated;

-- has this device (id, or fingerprint + IP within 30 days) already claimed?
create or replace function public.kfp_trial_device_used(p_device text, p_fp text, p_ip text)
returns text
language sql stable security definer
set search_path = public
as $$
  select case
    when coalesce(p_device, '') <> '' and exists (select 1 from public.trial_claims c where c.released_at is null and c.device_id = p_device) then 'device'
    when coalesce(p_fp, '') <> '' and p_ip is not null and exists (select 1 from public.trial_claims c where c.released_at is null and c.fp = p_fp
                                                                     and c.ip = p_ip and c.claimed_at > now() - interval '30 days') then 'fingerprint'
    else null end
$$;
revoke all on function public.kfp_trial_device_used(text, text, text) from public, anon, authenticated;

create or replace function public.kfp_trial_clean_device(p_device text) returns text language sql immutable as $$
  select case when coalesce(p_device, '') ~ '^[A-Za-z0-9_-]{16,64}$' then p_device else '' end
$$;
create or replace function public.kfp_trial_clean_fp(p_fp text) returns text language sql immutable as $$
  select case when lower(coalesce(p_fp, '')) ~ '^[a-f0-9]{8,64}$' then lower(p_fp) else '' end
$$;

-- ---------------------------------------------------------------------
-- 3. member: may I see the button?   (anon: days + device check only)
-- ---------------------------------------------------------------------
create or replace function public.get_trial_offer(p_device text default null, p_fp text default null)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  v_days int := public.kfp_trial_days();
  v_dev text := public.kfp_trial_clean_device(p_device);
  v_fp text := public.kfp_trial_clean_fp(p_fp);
  v_ip text := public.kfp_request_ip();
  v_hit text; t public.user_trial; eff record; pr public.profiles;
begin
  if v_days = 0 then return jsonb_build_object('days', 0, 'eligible', false, 'reason', 'off'); end if;
  if me is null then
    v_hit := public.kfp_trial_device_used(v_dev, v_fp, v_ip);
    return jsonb_build_object('days', v_days, 'eligible', v_hit is null, 'reason', case when v_hit is null then 'login_required' else 'device_used' end);
  end if;
  select * into t from public.user_trial where user_id = me;
  if found and t.used then return jsonb_build_object('days', v_days, 'eligible', false, 'reason', 'used'); end if;
  select * into pr from public.profiles where user_id = me;
  if pr.suspended_at is not null then return jsonb_build_object('days', v_days, 'eligible', false, 'reason', 'suspended'); end if;
  select * into eff from public.kfp_effective_plan(me) limit 1;
  if eff.plan_id is distinct from 'free' then return jsonb_build_object('days', v_days, 'eligible', false, 'reason', 'has_plan'); end if;
  if not coalesce(t.admin_override, false) then
    v_hit := public.kfp_trial_device_used(v_dev, v_fp, v_ip);
    if v_hit = 'device' then
      -- this device already had a trial on another account → tick this account too
      insert into public.user_trial as u (user_id, used, source, note)
      values (me, true, 'device_match', 'device used by an earlier account')
      on conflict (user_id) do update set used = true, source = 'device_match', note = excluded.note, updated_at = now(), updated_by = null
        where not u.used;
      return jsonb_build_object('days', v_days, 'eligible', false, 'reason', 'used');
    elsif v_hit is not null then
      return jsonb_build_object('days', v_days, 'eligible', false, 'reason', 'device_used');
    end if;
  end if;
  return jsonb_build_object('days', v_days, 'eligible', true, 'reason', 'ok');
end;
$$;
revoke all on function public.get_trial_offer(text, text) from public;
grant execute on function public.get_trial_offer(text, text) to anon, authenticated;

-- ---------------------------------------------------------------------
-- 4. member: claim (both follow buttons pressed)
-- ---------------------------------------------------------------------
create or replace function public.claim_trial(p_device text, p_fp text, p_steps jsonb default '{}'::jsonb)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  v_days int := public.kfp_trial_days();
  v_dev text := public.kfp_trial_clean_device(p_device);
  v_fp text := public.kfp_trial_clean_fp(p_fp);
  v_ip text := public.kfp_request_ip();
  v_until timestamptz; t public.user_trial; eff record; pr public.profiles; u auth.users; v_hit text;
begin
  if me is null then raise exception 'not_authenticated' using errcode = '28000'; end if;
  if not public.kfp_rate_hit('trial:' || me, 5, 3600) then raise exception 'rate_limited' using errcode = '54000'; end if;
  if v_days = 0 then raise exception 'trial_off' using errcode = '22023'; end if;
  if v_dev = '' then raise exception 'invalid_device' using errcode = '22023'; end if;
  if coalesce((p_steps->>'tiktok')::boolean, false) is not true or coalesce((p_steps->>'facebook')::boolean, false) is not true then
    raise exception 'steps_incomplete' using errcode = '22023';
  end if;
  -- one claim at a time per account and per device
  perform pg_advisory_xact_lock(hashtext('kfp_trial:' || me::text));
  perform pg_advisory_xact_lock(hashtext('kfp_trial_dev:' || v_dev));
  select * into pr from public.profiles where user_id = me;
  if pr.suspended_at is not null then raise exception 'suspended' using errcode = '42501'; end if;
  select * into u from auth.users where id = me;
  if u.email_confirmed_at is null and not coalesce(pr.is_legacy_email, false) then
    raise exception 'email_not_verified' using errcode = '42501';
  end if;
  select * into t from public.user_trial where user_id = me for update;
  if found and t.used then raise exception 'trial_used' using errcode = '23505'; end if;
  select * into eff from public.kfp_effective_plan(me) limit 1;
  if eff.plan_id is distinct from 'free' then raise exception 'has_plan' using errcode = '22023'; end if;
  if not coalesce(t.admin_override, false) then
    v_hit := public.kfp_trial_device_used(v_dev, v_fp, v_ip);
    if v_hit is not null then
      if v_hit = 'device' then
        insert into public.user_trial as x (user_id, used, source, note) values (me, true, 'device_match', 'device used by an earlier account')
        on conflict (user_id) do update set used = true, source = 'device_match', note = excluded.note, updated_at = now(), updated_by = null;
      end if;
      raise exception 'device_used' using errcode = '23505';
    end if;
  end if;

  v_until := now() + make_interval(days => v_days);
  insert into public.user_entitlements (user_id, plan_id, expires_at, reason, note)
  values (me, 'premium', v_until, 'trial', 'free trial ' || v_days || ' days');
  insert into public.trial_claims (user_id, device_id, fp, ip, days, steps)
  values (me, v_dev, v_fp, v_ip, v_days, jsonb_build_object('tiktok', true, 'facebook', true));
  insert into public.user_trial as x (user_id, used, source, admin_override, note)
  values (me, true, 'claim', false, 'claimed ' || v_days || ' days')
  on conflict (user_id) do update set used = true, source = 'claim', admin_override = false, note = excluded.note, updated_at = now(), updated_by = null;
  insert into public.user_notices (user_id, kind, items, expires_at, ref)
  values (me, 'trial', public.kfp_notice_items(array['premium']), v_until, 'trial:' || gen_random_uuid());
  return jsonb_build_object('plan', 'premium', 'days', v_days, 'expires_at', v_until);
end;
$$;
revoke all on function public.claim_trial(text, text, jsonb) from public, anon;
grant execute on function public.claim_trial(text, text, jsonb) to authenticated;

-- ---------------------------------------------------------------------
-- 5. admin: the switch (off / 7 / 30 days)
-- ---------------------------------------------------------------------
create or replace function public.admin_trial_setting()
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
begin
  perform public.kfp_require_admin('viewer');
  return jsonb_build_object(
    'days', public.kfp_trial_days(),
    'updated_at', (select updated_at from public.app_settings where key = 'free_trial'),
    'claims_total', (select count(*) from public.trial_claims),
    'claims_30d', (select count(*) from public.trial_claims where claimed_at > now() - interval '30 days'),
    'active_now', (select count(distinct e.user_id) from public.user_entitlements e
                   where e.reason = 'trial' and e.revoked_at is null and (e.expires_at is null or e.expires_at > now())));
end;
$$;
revoke all on function public.admin_trial_setting() from public, anon;
grant execute on function public.admin_trial_setting() to authenticated;

create or replace function public.admin_set_trial_setting(p_days int, p_reason text)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare me uuid := auth.uid(); v_before int := public.kfp_trial_days();
begin
  perform public.kfp_require_admin('admin');
  if p_days is null or p_days not in (0, 7, 30) then raise exception 'invalid_days' using errcode = '22023'; end if;
  if coalesce(length(trim(p_reason)), 0) < 3 or length(p_reason) > 500 then raise exception 'reason_required' using errcode = '22023'; end if;
  insert into public.app_settings (key, value, updated_at, updated_by) values ('free_trial', jsonb_build_object('days', p_days), now(), me)
  on conflict (key) do update set value = excluded.value, updated_at = now(), updated_by = me;
  perform public.kfp_audit('trial.setting', null, 'app_settings', 'free_trial',
    jsonb_build_object('days', v_before), jsonb_build_object('days', p_days), p_reason);
  return public.admin_trial_setting();
end;
$$;
revoke all on function public.admin_set_trial_setting(int, text) from public, anon;
grant execute on function public.admin_set_trial_setting(int, text) to authenticated;

-- ---------------------------------------------------------------------
-- 6. admin: per-member tick
-- ---------------------------------------------------------------------
create or replace function public.admin_trial_status(p_user uuid)
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
declare t public.user_trial;
begin
  perform public.kfp_require_admin('viewer');
  select * into t from public.user_trial where user_id = p_user;
  return jsonb_build_object(
    'used', coalesce(t.used, false), 'source', t.source, 'override', coalesce(t.admin_override, false),
    'updated_at', t.updated_at, 'note', t.note,
    'claims', coalesce((select jsonb_agg(jsonb_build_object('claimed_at', c.claimed_at, 'days', c.days, 'device', left(c.device_id, 6),
                                                           'ip', regexp_replace(coalesce(c.ip, ''), '[0-9a-fA-F]+$', '*'), 'released_at', c.released_at)
                                         order by c.claimed_at desc)
                        from public.trial_claims c where c.user_id = p_user), '[]'::jsonb));
end;
$$;
revoke all on function public.admin_trial_status(uuid) from public, anon;
grant execute on function public.admin_trial_status(uuid) to authenticated;

create or replace function public.admin_set_trial_used(p_user uuid, p_used boolean, p_reason text)
returns jsonb
language plpgsql volatile security definer
set search_path = public
as $$
declare me uuid := auth.uid(); v_before jsonb; n int := 0;
begin
  perform public.kfp_require_admin('admin');
  perform public.kfp_guard_target(p_user, me, p_reason);
  if p_used is null then raise exception 'invalid_value' using errcode = '22023'; end if;
  v_before := (select to_jsonb(t) - 'updated_by' from public.user_trial t where t.user_id = p_user);
  if p_used then
    insert into public.user_trial as x (user_id, used, source, admin_override, note, updated_at, updated_by)
    values (p_user, true, 'admin', false, left(p_reason, 500), now(), me)
    on conflict (user_id) do update set used = true, source = 'admin', admin_override = false, note = excluded.note, updated_at = now(), updated_by = me;
  else
    -- allow one more claim: release this member's devices and skip the device checks for that claim
    update public.trial_claims set released_at = now(), released_by = me where user_id = p_user and released_at is null;
    get diagnostics n = row_count;
    insert into public.user_trial as x (user_id, used, source, admin_override, note, updated_at, updated_by)
    values (p_user, false, 'admin', true, left(p_reason, 500), now(), me)
    on conflict (user_id) do update set used = false, source = 'admin', admin_override = true, note = excluded.note, updated_at = now(), updated_by = me;
  end if;
  perform public.kfp_audit(case when p_used then 'trial.mark_used' else 'trial.allow_again' end, p_user, 'user_trial', p_user::text,
    v_before, jsonb_build_object('used', p_used, 'released_devices', n), p_reason);
  return public.admin_trial_status(p_user);
end;
$$;
revoke all on function public.admin_set_trial_used(uuid, boolean, text) from public, anon;
grant execute on function public.admin_set_trial_used(uuid, boolean, text) to authenticated;

-- ---------------------------------------------------------------------
-- 7. security self-check: allowlist the new functions (same as migration 2000 + the trial API)
-- ---------------------------------------------------------------------
create or replace function public.kfp_security_report()
returns table (severity text, check_name text, object text, detail text)
language plpgsql stable security definer
set search_path = public, pg_catalog
as $$
declare
  -- the complete browser API (anything else that is SECURITY DEFINER must not be callable)
  api_anon text[] := array['is_username_available', 'get_trial_offer'];
  api_auth text[] := array['is_username_available', 'has_feature', 'is_admin', 'get_my_entitlements', 'get_my_billing',
                           'get_my_gold', 'save_my_gold', 'touch_activity',
                           'admin_whoami', 'admin_overview', 'admin_list_users', 'admin_user_detail', 'admin_revenue',
                           'admin_audit_list', 'admin_list_prices', 'admin_set_price', 'admin_deactivate_price',
                           'admin_set_plan', 'admin_extend_access', 'admin_revoke_access', 'admin_set_suspended',
                           'admin_activity_analytics', 'admin_user_activity', 'export_my_gold', 'admin_set_role',
                           -- Smart Credit & Debt (migration 1700)
                           'get_my_debt_access', 'export_my_debt', 'debt_save_card', 'debt_set_card_status', 'debt_delete_card',
                           'debt_save_installment', 'debt_set_installment_status', 'debt_delete_installment', 'debt_confirm_schedule',
                           'debt_record_payment', 'debt_cancel_payment', 'debt_save_transfer', 'debt_set_transfer_status',
                           'debt_delete_transfer', 'debt_add_adjustment', 'debt_cancel_adjustment',
                           'debt_save_payoff_plan', 'debt_delete_payoff_plan',
                           'admin_set_addons', 'get_my_notices', 'ack_my_notices',
                           -- support chat + announcements (migration 1900)
                           'get_my_support_unread', 'get_my_support', 'support_send', 'support_mark_read',
                           'admin_support_threads', 'admin_support_thread', 'admin_support_reply', 'admin_support_set_status',
                           'admin_announcements', 'admin_announce', 'admin_announce_delete',
                           -- pictures in the support chat (migration 2000; kfp_support_img_ok is the storage upload rule)
                           'support_send_image', 'admin_support_image_sweep', 'kfp_support_img_ok',
                           -- free trial (migration 2100)
                           'get_trial_offer', 'claim_trial', 'admin_trial_setting', 'admin_set_trial_setting',
                           'admin_trial_status', 'admin_set_trial_used'];
  anon_read text[] := array['plans', 'plan_prices'];
begin
  -- service_role (Edge/CI) or the SQL Editor (database owner session, no API token)
  if not (coalesce(auth.role(), '') = 'service_role' or public.kfp_is_db_owner_session()) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  return query
  select 'HIGH', 'rls_disabled', c.relname::text, 'table without row level security'
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public' and c.relkind in ('r', 'p') and not c.relrowsecurity;

  return query
  select 'HIGH', 'definer_without_search_path', p.oid::regprocedure::text, 'SECURITY DEFINER without SET search_path'
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public' and p.prosecdef
    and not exists (select 1 from unnest(coalesce(p.proconfig, '{}')) c where c like 'search_path=%');

  return query
  select 'HIGH', 'definer_callable_by_anon', p.oid::regprocedure::text, 'not part of the public API'
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public' and p.prosecdef and has_function_privilege('anon', p.oid, 'execute')
    and not (p.proname = any (api_anon));

  return query
  select 'HIGH', 'definer_callable_by_authenticated', p.oid::regprocedure::text, 'not part of the member/admin API'
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public' and p.prosecdef and has_function_privilege('authenticated', p.oid, 'execute')
    and not (p.proname = any (api_auth));

  return query
  select 'HIGH', 'anon_write_grant', g.table_name::text, string_agg(g.privilege_type, ',')
  from information_schema.role_table_grants g
  where g.table_schema = 'public' and g.grantee in ('anon', 'PUBLIC') and g.privilege_type in ('INSERT', 'UPDATE', 'DELETE', 'TRUNCATE')
  group by g.table_name;

  return query
  select 'HIGH', 'authenticated_write_grant', g.table_name::text, string_agg(g.privilege_type, ',')
  from information_schema.role_table_grants g
  where g.table_schema = 'public' and g.grantee = 'authenticated' and g.privilege_type in ('INSERT', 'UPDATE', 'DELETE', 'TRUNCATE')
    and not (g.table_name = 'user_data' and g.privilege_type in ('INSERT', 'UPDATE', 'DELETE'))
  group by g.table_name;

  return query
  select 'HIGH', 'authenticated_column_update', (c.table_name || '.' || c.column_name)::text, 'browser can change this column'
  from information_schema.column_privileges c
  where c.table_schema = 'public' and c.grantee = 'authenticated' and c.privilege_type = 'UPDATE'
    and not ((c.table_name = 'profiles' and c.column_name in ('nickname', 'country'))
          or (c.table_name = 'user_data' and c.column_name in ('user_id', 'data', 'updated_at')));

  return query
  select 'MEDIUM', 'anon_readable_table', g.table_name::text, 'readable without login'
  from information_schema.role_table_grants g
  where g.table_schema = 'public' and g.grantee in ('anon', 'PUBLIC') and g.privilege_type = 'SELECT'
    and not (g.table_name = any (anon_read));

  return query
  select 'MEDIUM', 'open_policy', (pl.tablename || '.' || pl.policyname)::text, coalesce(pl.qual, '(no USING)')
  from pg_policies pl
  where pl.schemaname = 'public' and pl.cmd in ('SELECT', 'ALL')
    and (pl.qual is null or pl.qual in ('true', '(true)'))
    and not (pl.tablename = any (anon_read));

  -- support pictures must stay in a private bucket
  if to_regclass('storage.buckets') is not null then
    return query
    select 'HIGH', 'public_bucket', b.id::text, 'support pictures must not be public'
    from storage.buckets b where b.id = 'support-images' and b.public;
  end if;

  return query
  select 'INFO', 'no_owner', 'admin_roles', 'no owner yet — add one with SQL (docs/SETUP.md Phase 6)'
  where not exists (select 1 from public.admin_roles where role = 'owner');
end;
$$;
revoke all on function public.kfp_security_report() from public, anon, authenticated;
grant execute on function public.kfp_security_report() to service_role;
