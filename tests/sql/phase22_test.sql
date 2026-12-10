-- Phase 22 tests: one-time 1-month purchase (card / PromptPay) for plans and add-ons.
\set ON_ERROR_STOP on
\echo '== apply migration 2300 (twice: re-runnable)'
\ir ../../supabase/migrations/20261210002300_onetime_purchase.sql
\ir ../../supabase/migrations/20261210002300_onetime_purchase.sql

insert into auth.users (id, email, email_confirmed_at, created_at, raw_user_meta_data) values
 ('c2200000-0000-0000-0000-000000000001','once.a@gmail.com', now(), now(), '{"username":"p22a"}'),
 ('c2200000-0000-0000-0000-000000000002','once.b@gmail.com', now(), now(), '{"username":"p22b"}'),
 ('c2200000-0000-0000-0000-000000000003','once.c@gmail.com', now(), now(), '{"username":"p22c"}'),
 ('c2200000-0000-0000-0000-000000000004','once.d@gmail.com', now(), now(), '{"username":"p22d"}')
on conflict (id) do nothing;
insert into public.profiles (user_id, username) select id, raw_user_meta_data->>'username' from auth.users where raw_user_meta_data->>'username' like 'p22%'
on conflict (user_id) do nothing;
create or replace function public.test_once(p_user text, p_plan text, p_sess text, p_method text default 'promptpay', p_amt bigint default 19900)
returns jsonb language sql as $$
  select public.kfp_apply_onetime(jsonb_build_object('user_id', p_user, 'plan_id', p_plan, 'session_id', p_sess,
    'payment_intent_id', 'pi_' || p_sess, 'charge_id', 'ch_' || p_sess, 'customer_id', 'cus_' || p_user, 'currency', 'thb',
    'amount_minor', p_amt, 'receipt_url', 'https://pay.stripe.com/receipts/' || p_sess, 'method', p_method, 'days', 30))
$$;
create or replace function public.test_try(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'ok'; exception when others then return sqlerrm; end $$;
grant execute on function public.test_try(text) to authenticated, anon;

\echo '== P22-T1 a Free member buys Premium once (PromptPay)'
do $$
declare r jsonb; u uuid := 'c2200000-0000-0000-0000-000000000001';
begin
  r := public.test_once(u::text, 'premium', 'cs_A1');
  assert not (r->>'duplicate')::boolean, 'new purchase';
  assert (select plan_id from public.kfp_effective_plan(u)) = 'premium', 'premium now';
  assert (select source from public.kfp_effective_plan(u)) = 'onetime', 'source onetime';
  assert (select valid_until between now() + interval '29 days 23 hours' and now() + interval '30 days 1 minute' from public.kfp_effective_plan(u)), '30 days';
  assert (select purchase_kind = 'onetime' and status = 'paid' and amount_paid_minor = 19900 and payment_method_type = 'promptpay'
                 and billing_interval is null and hosted_invoice_url like 'https://pay.stripe.com/%'
          from public.payments where provider_checkout_session_id = 'cs_A1'), 'payment row';
  assert (select count(*) from public.user_notices where user_id = u and kind = 'purchase' and ref = 'once:cs_A1'
          and (items->0->>'once')::boolean and items->0->>'id' = 'premium') = 1, 'purchase pop-up, marked once';
end $$;

\echo '== P22-T2 the same Checkout Session twice (webhook retry) gives nothing more'
do $$
declare r jsonb; u uuid := 'c2200000-0000-0000-0000-000000000001';
begin
  r := public.test_once(u::text, 'premium', 'cs_A1');
  assert (r->>'duplicate')::boolean, 'duplicate';
  assert (select count(*) from public.payments where user_id = u) = 1, 'one payment';
  assert (select count(*) from public.user_entitlements where user_id = u and reason = 'onetime') = 1, 'one entitlement';
end $$;

\echo '== P22-T3 buying again early adds 30 days after the current end'
do $$
declare u uuid := 'c2200000-0000-0000-0000-000000000001'; e1 timestamptz; r jsonb;
begin
  select expires_at into e1 from public.user_entitlements where user_id = u and reason = 'onetime';
  r := public.test_once(u::text, 'premium', 'cs_A2', 'card');
  assert (r->>'starts_at')::timestamptz = e1, 'starts when the first ends';
  assert (r->>'expires_at')::timestamptz = e1 + interval '30 days', 'ends 30 days later';
  assert (select valid_until from public.kfp_effective_plan(u)) = e1, 'today: still the first purchase';
  assert (public.kfp_checkout_context(jsonb_build_object('user_id', u, 'plan', 'premium', 'interval', 'month', 'currency', 'THB'))->>'held_until')::timestamptz
         = e1 + interval '30 days', 'context: held until the chained end';
  assert (public.kfp_checkout_context(jsonb_build_object('user_id', u, 'plan', 'plus', 'interval', 'month', 'currency', 'THB'))->>'held_until')::timestamptz
         = e1 + interval '30 days', 'plus counts premium time (higher plan)';
end $$;

\echo '== P22-T4 Plus bought once, then Premium: the remaining Plus days move after Premium'
do $$
declare u uuid := 'c2200000-0000-0000-0000-000000000002'; pe timestamptz; r jsonb; plus_left interval;
begin
  perform public.test_once(u::text, 'plus', 'cs_B1', 'card', 12900);
  assert (select plan_id from public.kfp_effective_plan(u)) = 'plus', 'plus';
  select expires_at - now() into plus_left from public.user_entitlements where user_id = u and plan_id = 'plus';
  r := public.test_once(u::text, 'premium', 'cs_B2');
  pe := (r->>'expires_at')::timestamptz;
  assert (select plan_id from public.kfp_effective_plan(u)) = 'premium', 'premium now';
  assert (select starts_at = pe and expires_at between pe + plus_left - interval '1 minute' and pe + plus_left + interval '1 minute'
          from public.user_entitlements where user_id = u and plan_id = 'plus'), 'plus waits for premium, nothing lost';
  assert (select period_start = pe from public.payments where provider_checkout_session_id = 'cs_B1'), 'receipt period follows';
end $$;

\echo '== P22-T5 Plus bought during a Premium trial starts after the trial'
do $$
declare u uuid := 'c2200000-0000-0000-0000-000000000003'; te timestamptz := now() + interval '7 days'; r jsonb;
begin
  insert into public.user_entitlements (user_id, plan_id, starts_at, expires_at, reason) values (u, 'premium', now(), te, 'trial');
  r := public.test_once(u::text, 'plus', 'cs_C1', 'card', 12900);
  assert (r->>'starts_at')::timestamptz = te, 'starts when the trial ends';
  assert (select plan_id from public.kfp_effective_plan(u)) = 'premium', 'still premium (trial)';
end $$;

\echo '== P22-T6 add-on once: its own clock, beside the plan'
do $$
declare u uuid := 'c2200000-0000-0000-0000-000000000003'; r jsonb;
begin
  r := public.test_once(u::text, 'addon_gold', 'cs_C2', 'promptpay', 6900);
  assert (r->>'starts_at')::timestamptz <= now() + interval '1 second', 'add-on starts now (plans do not delay it)';
  assert exists (select 1 from public.kfp_active_addons(u) where addon_id = 'addon_gold' and source = 'onetime'), 'add-on active';
  r := public.test_once(u::text, 'addon_gold', 'cs_C3', 'promptpay', 6900);
  assert (r->>'starts_at')::timestamptz > now() + interval '29 days', 'second add-on month chains';
end $$;

\echo '== P22-T7 admin tools leave paid one-time access alone'
select public.test_login('b1000000-0000-0000-0000-000000000002');
do $$ begin
  perform public.admin_set_plan('c2200000-0000-0000-0000-000000000003', 'free', null, 'ทดสอบลบสิทธิ์ที่ให้');
  perform public.admin_set_addons('c2200000-0000-0000-0000-000000000003', '{}', null, 'ทดสอบลบ add-on ที่ให้');
  perform public.admin_revoke_access('c2200000-0000-0000-0000-000000000003', 'ทดสอบยกเลิกสิทธิ์');
end $$;
reset role;
do $$
declare u uuid := 'c2200000-0000-0000-0000-000000000003';
begin
  assert (select count(*) from public.user_entitlements where user_id = u and reason = 'onetime' and revoked_at is null) = 3, 'paid rows kept';
  assert (select count(*) from public.user_entitlements where user_id = u and reason = 'trial' and revoked_at is null) = 0, 'trial was revoked';
  assert exists (select 1 from public.kfp_active_addons(u) where addon_id = 'addon_gold'), 'add-on still there';
end $$;

\echo '== P22-T8 refunds: partial keeps access, full takes it back'
do $$
declare u uuid := 'c2200000-0000-0000-0000-000000000004'; r jsonb;
begin
  perform public.test_once(u::text, 'premium', 'cs_D1');
  r := public.kfp_apply_refund('{"provider":"stripe","provider_charge_id":"ch_cs_D1","currency":"THB","amount_refunded_minor":5000,"refunds":[{"id":"re_D1a","amount_minor":5000,"status":"succeeded"}]}');
  assert (r->>'access_revoked')::int = 0, 'partial: kept';
  assert (select plan_id from public.kfp_effective_plan(u)) = 'premium', 'still premium';
  r := public.kfp_apply_refund('{"provider":"stripe","provider_charge_id":"ch_cs_D1","currency":"THB","amount_refunded_minor":19900,"refunds":[{"id":"re_D1a","amount_minor":5000,"status":"succeeded"},{"id":"re_D1b","amount_minor":14900,"status":"succeeded"}]}');
  assert (r->>'access_revoked')::int = 1, 'full: revoked';
  assert (select plan_id from public.kfp_effective_plan(u)) = 'free', 'back to free';
  assert (select status from public.payments where provider_checkout_session_id = 'cs_D1') = 'refunded', 'payment refunded';
end $$;

\echo '== P22-T9 bad input and the browser'
do $$ begin
  assert public.test_try($q$select public.test_once('c2200000-0000-0000-0000-000000000004', 'free', 'cs_X')$q$) = 'unknown_plan', 'free not sellable';
  assert public.test_try($q$select public.test_once('c2200000-0000-0000-0000-000000000004', 'gold_bar', 'cs_X')$q$) = 'unknown_plan', 'unknown plan';
  assert public.test_try($q$select public.test_once('c2200000-0000-0000-0000-00000000dead', 'plus', 'cs_X')$q$) = 'user_not_found', 'unknown user';
  assert public.test_try($q$select public.kfp_apply_onetime('{"user_id":"c2200000-0000-0000-0000-000000000004","plan_id":"plus"}')$q$) = 'invalid_payload', 'no session';
end $$;
select public.test_login('c2200000-0000-0000-0000-000000000004');
do $$ begin
  assert public.test_try($q$select public.kfp_apply_onetime('{"user_id":"c2200000-0000-0000-0000-000000000004","plan_id":"premium","session_id":"cs_hack","currency":"THB"}')$q$)
         like '%permission denied%', 'member cannot grant themselves';
  assert (select count(*) from public.payments where provider_checkout_session_id = 'cs_D1') = 1, 'member reads own payment (success page)';
  assert (select count(*) from public.payments where provider_checkout_session_id = 'cs_A1') = 0, 'not other people''s';
end $$;
reset role;
drop function public.test_try(text); drop function public.test_once(text, text, text, text, bigint);
select set_config('request.jwt.claims', '', false); select set_config('request.headers', '', false);
do $$ begin
  assert (select count(*) from public.kfp_security_report() where severity <> 'INFO' and check_name <> 'public_bucket') = 0,
    'security report: ' || coalesce((select string_agg(check_name || ' ' || object, '; ') from public.kfp_security_report() where severity <> 'INFO'), '');
end $$;
\echo '== P22 PASSED'
