-- Phase 20 tests: free trial of Premium (switch, one per person / device, admin tick, pop-up, security).
-- Runs after phase 2–19. Admins from phase 10: …001 owner, …002 admin, …003 viewer. New members c2…01–07.
\set ON_ERROR_STOP on
\echo '== apply migration 2100 (twice: re-runnable)'
\ir ../../supabase/migrations/20261207002100_free_trial.sql
\ir ../../supabase/migrations/20261207002100_free_trial.sql

insert into auth.users (id, email, email_confirmed_at, created_at, raw_user_meta_data) values
 ('c2000000-0000-0000-0000-000000000001','ta@p20.test', now(), now(), '{"username":"p20a"}'),
 ('c2000000-0000-0000-0000-000000000002','tb@p20.test', now(), now(), '{"username":"p20b"}'),
 ('c2000000-0000-0000-0000-000000000003','tc@p20.test', now(), now(), '{"username":"p20c"}'),
 ('c2000000-0000-0000-0000-000000000004','td@p20.test', now(), now(), '{"username":"p20d"}'),
 ('c2000000-0000-0000-0000-000000000005','te@p20.test', null,  now(), '{"username":"p20e"}'),
 ('c2000000-0000-0000-0000-000000000006','tf@p20.test', now(), now(), '{"username":"p20f"}'),
 ('c2000000-0000-0000-0000-000000000007','tg@p20.test', now(), now(), '{"username":"p20g"}')
on conflict (id) do nothing;
insert into public.profiles (user_id, username) select id, raw_user_meta_data->>'username' from auth.users where email like '%@p20.test'
on conflict (user_id) do nothing;
-- …006 already pays for Plus
insert into public.user_entitlements (user_id, plan_id, expires_at, reason) values ('c2000000-0000-0000-0000-000000000006', 'plus', now() + interval '30 days', 'admin_grant');
delete from public.trial_claims; delete from public.user_trial; delete from public.rate_limits where key like 'trial:%';
update public.app_settings set value = '{"days": 0}' where key = 'free_trial';

create or replace function public.test_try(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'ok'; exception when others then return sqlerrm; end $$;
grant execute on function public.test_try(text) to authenticated, anon;
-- request IP as the API gateway would send it
create or replace function public.test_ip(p_ip text) returns void language sql as $$
  select set_config('request.headers', json_build_object('x-forwarded-for', p_ip || ', 10.0.0.1')::text, false) $$;
grant execute on function public.test_ip(text) to authenticated, anon;

\echo '== P20-T1 off by default: no offer, no claim'
select public.test_login(null);
do $$ begin
  assert (public.get_trial_offer('devAAAAAAAAAAAAAAAA', 'aaaaaaaa'))->>'reason' = 'off', 'anon sees off';
end $$;
reset role;
select public.test_login('c2000000-0000-0000-0000-000000000001');
do $$ begin
  assert public.test_try($q$select public.claim_trial('devAAAAAAAAAAAAAAAA', 'aaaaaaaa', '{"tiktok":true,"facebook":true}')$q$) = 'trial_off', 'claim while off';
end $$;
reset role;

\echo '== P20-T2 switch: viewer cannot, admin can (7 / 30 / off only), audited'
select public.test_login('b1000000-0000-0000-0000-000000000003');
do $$ begin
  assert (public.admin_trial_setting())->>'days' = '0', 'viewer can read';
  assert public.test_try($q$select public.admin_set_trial_setting(7, 'promo')$q$) = 'forbidden', 'viewer cannot set';
end $$;
reset role;
select public.test_login('c2000000-0000-0000-0000-000000000001');
do $$ begin assert public.test_try($q$select public.admin_trial_setting()$q$) = 'forbidden', 'member cannot read admin switch'; end $$;
reset role;
select public.test_login('b1000000-0000-0000-0000-000000000002');
do $$ begin
  assert public.test_try($q$select public.admin_set_trial_setting(14, 'promo')$q$) = 'invalid_days', '14 days rejected';
  assert public.test_try($q$select public.admin_set_trial_setting(7, '')$q$) = 'reason_required', 'reason required';
  assert (public.admin_set_trial_setting(7, 'เปิดทดลองฟรี'))->>'days' = '7', 'set 7';
end $$;
reset role;
do $$ begin
  assert exists (select 1 from public.admin_audit_logs where action = 'trial.setting' and after->>'days' = '7'), 'audit row';
end $$;

\echo '== P20-T3 guest: days + device check only'
select public.test_login(null);
select public.test_ip('203.0.113.10');
do $$ declare o jsonb := public.get_trial_offer('devAAAAAAAAAAAAAAAA', 'aaaaaaaa'); begin
  assert o->>'days' = '7' and (o->>'eligible')::boolean and o->>'reason' = 'login_required', 'guest offer ' || o;
  assert public.test_try($q$select public.claim_trial('devAAAAAAAAAAAAAAAA', 'aaaaaaaa', '{"tiktok":true,"facebook":true}')$q$) like '%permission denied%', 'anon cannot claim';
end $$;
reset role;

\echo '== P20-T4 member A claims once: both steps needed, Premium 7 days, trial pop-up'
select public.test_login('c2000000-0000-0000-0000-000000000001');
select public.test_ip('203.0.113.10');
do $$ declare r jsonb; begin
  assert (public.get_trial_offer('devAAAAAAAAAAAAAAAA', 'aaaaaaaa'))->>'reason' = 'ok', 'A eligible';
  assert public.test_try($q$select public.claim_trial('devAAAAAAAAAAAAAAAA', 'aaaaaaaa', '{"tiktok":true}')$q$) = 'steps_incomplete', 'facebook step missing';
  assert public.test_try($q$select public.claim_trial('bad id', 'aaaaaaaa', '{"tiktok":true,"facebook":true}')$q$) = 'invalid_device', 'device id checked';
  r := public.claim_trial('devAAAAAAAAAAAAAAAA', 'aaaaaaaa', '{"tiktok":true,"facebook":true}');
  assert r->>'plan' = 'premium' and (r->>'days')::int = 7, 'claimed ' || r;
  assert public.has_feature('gold_portfolio') and public.has_feature('credit_debt'), 'Premium features unlocked';
  assert (public.get_trial_offer('devAAAAAAAAAAAAAAAA', 'aaaaaaaa'))->>'reason' in ('used', 'has_plan'), 'no more button';
  assert public.test_try($q$select public.claim_trial('devAAAAAAAAAAAAAAAA', 'aaaaaaaa', '{"tiktok":true,"facebook":true}')$q$) = 'trial_used', 'second claim refused';
  assert (select count(*) from jsonb_array_elements(public.get_my_notices()) n where n->>'kind' = 'trial') = 1, 'trial pop-up waiting';
end $$;
reset role;
do $$ begin
  assert (select expires_at between now() + interval '6 days 23 hours' and now() + interval '7 days 1 minute'
          from public.user_entitlements where user_id = 'c2000000-0000-0000-0000-000000000001' and reason = 'trial'), '7-day expiry';
  assert (select ip = '203.0.113.10' and fp = 'aaaaaaaa' from public.trial_claims where user_id = 'c2000000-0000-0000-0000-000000000001'), 'IP + fp recorded';
  assert (select used and source = 'claim' from public.user_trial where user_id = 'c2000000-0000-0000-0000-000000000001'), 'A ticked';
end $$;

\echo '== P20-T5 new account B on the same device: no button, ticked automatically'
select public.test_login('c2000000-0000-0000-0000-000000000002');
select public.test_ip('198.51.100.7');
do $$ begin
  assert (public.get_trial_offer('devAAAAAAAAAAAAAAAA', 'bbbbbbbb'))->>'reason' = 'used', 'B sees used';
  assert public.test_try($q$select public.claim_trial('devAAAAAAAAAAAAAAAA', 'bbbbbbbb', '{"tiktok":true,"facebook":true}')$q$) = 'trial_used', 'B cannot claim';
  -- even from another device later, B stays ticked
  assert (public.get_trial_offer('devBBBBBBBBBBBBBBBB', 'bbbbbbbb'))->>'reason' = 'used', 'B stays used';
end $$;
reset role;
do $$ begin
  assert (select used and source = 'device_match' from public.user_trial where user_id = 'c2000000-0000-0000-0000-000000000002'), 'B auto-ticked';
end $$;

\echo '== P20-T6 cleared browser (new device id) with same fingerprint + IP: no button (not ticked)'
select public.test_login('c2000000-0000-0000-0000-000000000003');
select public.test_ip('203.0.113.10');
do $$ begin
  assert (public.get_trial_offer('devCCCCCCCCCCCCCCCC', 'aaaaaaaa'))->>'reason' = 'device_used', 'fp + ip match';
  assert public.test_try($q$select public.claim_trial('devCCCCCCCCCCCCCCCC', 'aaaaaaaa', '{"tiktok":true,"facebook":true}')$q$) = 'device_used', 'claim refused';
end $$;
select public.test_ip('192.0.2.55');   -- same phone model on another network: allowed
do $$ begin assert (public.get_trial_offer('devCCCCCCCCCCCCCCCC', 'aaaaaaaa'))->>'reason' = 'ok', 'same fp, other IP ok'; end $$;
reset role;
do $$ begin assert not exists (select 1 from public.user_trial where user_id = 'c2000000-0000-0000-0000-000000000003'), 'C not ticked'; end $$;

\echo '== P20-T7 who cannot: unverified e-mail, paying member, guest on a used device'
select public.test_login('c2000000-0000-0000-0000-000000000005');
select public.test_ip('192.0.2.77');
do $$ begin
  assert public.test_try($q$select public.claim_trial('devEEEEEEEEEEEEEEEE', 'eeeeeeee', '{"tiktok":true,"facebook":true}')$q$) = 'email_not_verified', 'verify first';
end $$;
reset role;
select public.test_login('c2000000-0000-0000-0000-000000000006');
do $$ begin
  assert (public.get_trial_offer('devFFFFFFFFFFFFFFFF', 'ffffffff'))->>'reason' = 'has_plan', 'Plus member: no button';
  assert public.test_try($q$select public.claim_trial('devFFFFFFFFFFFFFFFF', 'ffffffff', '{"tiktok":true,"facebook":true}')$q$) = 'has_plan', 'Plus cannot claim';
end $$;
reset role;
select public.test_login(null);
select public.test_ip('192.0.2.88');
do $$ begin assert (public.get_trial_offer('devAAAAAAAAAAAAAAAA', ''))->>'reason' = 'device_used', 'guest on used device'; end $$;
reset role;

\echo '== P20-T8 admin tick / un-tick'
select public.test_login('b1000000-0000-0000-0000-000000000002');
do $$ declare s jsonb; begin
  s := public.admin_set_trial_used('c2000000-0000-0000-0000-000000000004', true, 'ให้ทดลองไปแล้วก่อนหน้านี้');
  assert (s->>'used')::boolean and s->>'source' = 'admin', 'D ticked by admin';
  s := public.admin_trial_status('c2000000-0000-0000-0000-000000000001');
  assert jsonb_array_length(s->'claims') = 1 and s->'claims'->0->>'ip' = '203.0.113.*' and s->'claims'->0->>'device' = 'devAAA', 'claims listed, IP masked ' || s;
  assert public.test_try($q$select public.admin_set_trial_used('b1000000-0000-0000-0000-000000000002', true, 'self')$q$) = 'cannot_act_on_self', 'not on self';
end $$;
reset role;
select public.test_login('c2000000-0000-0000-0000-000000000004');
do $$ begin assert (public.get_trial_offer('devDDDDDDDDDDDDDDDD', 'dddddddd'))->>'reason' = 'used', 'D no button'; end $$;
reset role;
select public.test_login('b1000000-0000-0000-0000-000000000003');
do $$ begin assert public.test_try($q$select public.admin_set_trial_used('c2000000-0000-0000-0000-000000000004', false, 'x y z')$q$) = 'forbidden', 'viewer cannot tick'; end $$;
reset role;
-- A's trial ended; the admin un-ticks A → one more claim on the SAME device
update public.user_entitlements set starts_at = now() - interval '8 days', expires_at = now() - interval '1 hour'
where user_id = 'c2000000-0000-0000-0000-000000000001' and reason = 'trial';
select public.test_login('b1000000-0000-0000-0000-000000000002');
do $$ declare s jsonb; begin
  s := public.admin_set_trial_used('c2000000-0000-0000-0000-000000000001', false, 'ลูกค้าขอทดลองอีกครั้ง');
  assert not (s->>'used')::boolean and (s->>'override')::boolean and s->'claims'->0->>'released_at' is not null, 'A released ' || s;
end $$;
reset role;
select public.test_login('c2000000-0000-0000-0000-000000000001');
select public.test_ip('203.0.113.10');
do $$ begin
  assert (public.get_trial_offer('devAAAAAAAAAAAAAAAA', 'aaaaaaaa'))->>'reason' = 'ok', 'A may claim again';
  assert (public.claim_trial('devAAAAAAAAAAAAAAAA', 'aaaaaaaa', '{"tiktok":true,"facebook":true}'))->>'plan' = 'premium', 'second trial';
  assert public.test_try($q$select public.claim_trial('devAAAAAAAAAAAAAAAA', 'aaaaaaaa', '{"tiktok":true,"facebook":true}')$q$) = 'trial_used', 'still once per un-tick';
end $$;
reset role;
do $$ begin
  assert (select not admin_override and used from public.user_trial where user_id = 'c2000000-0000-0000-0000-000000000001'), 'override used up';
  assert (select count(*) from public.trial_claims where device_id = 'devAAAAAAAAAAAAAAAA' and released_at is null) = 1, 'device used again';
  assert (select count(*) from public.admin_audit_logs where action in ('trial.mark_used', 'trial.allow_again')) = 2, 'tick actions audited';
end $$;

\echo '== P20-T9 30 days; off hides everything'
select public.test_login('b1000000-0000-0000-0000-000000000001');
select public.admin_set_trial_setting(30, 'เดือนโปร');
reset role;
select public.test_login('c2000000-0000-0000-0000-000000000007');
select public.test_ip('192.0.2.99');
do $$ declare r jsonb; i int; got text; begin
  assert (public.get_trial_offer('devGGGGGGGGGGGGGGGG', 'gggggggg'))->>'days' = '30', '30 days offered';
  r := public.claim_trial('devGGGGGGGGGGGGGGGG', 'gggggggg', '{"tiktok":true,"facebook":true}');
  assert (r->>'days')::int = 30, '30-day trial';
  assert public.test_try($q$select public.claim_trial('devGGGGGGGGGGGGGGGG', 'gggggggg', '{"tiktok":true,"facebook":true}')$q$) = 'trial_used', 'only once';
end $$;
reset role;
select public.test_login('b1000000-0000-0000-0000-000000000001');
select public.admin_set_trial_setting(0, 'ปิดโปร');
reset role;
select public.test_login('c2000000-0000-0000-0000-000000000003');
do $$ begin assert (public.get_trial_offer('devCCCCCCCCCCCCCCCC', 'cccccccc'))->>'reason' = 'off', 'off again'; end $$;
reset role;

\echo '== P20-T10 browser cannot touch the tables; security report clean'
select public.test_login('c2000000-0000-0000-0000-000000000003');
do $$ begin
  assert public.test_try('select count(*) from public.trial_claims') like '%permission denied%', 'claims hidden';
  assert public.test_try('select count(*) from public.user_trial') like '%permission denied%', 'ticks hidden';
  assert public.test_try('select count(*) from public.app_settings') like '%permission denied%', 'settings hidden';
  assert public.test_try($q$update public.app_settings set value = '{"days":30}'$q$) like '%permission denied%', 'settings read-only';
end $$;
reset role;
drop function public.test_try(text); drop function public.test_ip(text);
select set_config('request.jwt.claims', '', false); select set_config('request.headers', '', false);
do $$ begin
  assert (select count(*) from public.kfp_security_report() where severity <> 'INFO' and check_name <> 'public_bucket') = 0,
    'security report: ' || coalesce((select string_agg(check_name || ' ' || object, '; ') from public.kfp_security_report() where severity <> 'INFO'), '');
end $$;
\echo '== P20 PASSED'
