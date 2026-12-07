-- Phase 21 tests: free-trial hardening (same mailbox, re-registered e-mail, throw-away inboxes, IP header order).
\set ON_ERROR_STOP on
\echo '== apply migration 2200 (twice: re-runnable)'
\ir ../../supabase/migrations/20261207002200_free_trial_hardening.sql
\ir ../../supabase/migrations/20261207002200_free_trial_hardening.sql

insert into auth.users (id, email, email_confirmed_at, created_at, raw_user_meta_data) values
 ('c2100000-0000-0000-0000-000000000001','Nut.Joy+promo@GoogleMail.com', now(), now(), '{"username":"p21a"}'),
 ('c2100000-0000-0000-0000-000000000002','nutjoy@gmail.com',             now(), now(), '{"username":"p21b"}'),
 ('c2100000-0000-0000-0000-000000000003','someone@mailinator.com',       now(), now(), '{"username":"p21c"}'),
 ('c2100000-0000-0000-0000-000000000004','real.person@outlook.com',      now(), now(), '{"username":"p21d"}')
on conflict (id) do nothing;
insert into public.profiles (user_id, username) select id, raw_user_meta_data->>'username' from auth.users where raw_user_meta_data->>'username' like 'p21%'
on conflict (user_id) do nothing;
update public.app_settings set value = '{"days": 7}' where key = 'free_trial';
create or replace function public.test_try(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'ok'; exception when others then return sqlerrm; end $$;
grant execute on function public.test_try(text) to authenticated, anon;
create or replace function public.test_hdr(p jsonb) returns void language sql as $$ select set_config('request.headers', p::text, false) $$;
grant execute on function public.test_hdr(jsonb) to authenticated, anon;

\echo '== P21-T1 mailbox key'
do $$ begin
  assert public.kfp_email_key('Nut.Joy+promo@GoogleMail.com') = public.kfp_email_key('nutjoy@gmail.com'), 'gmail dots / +tag / googlemail';
  assert public.kfp_email_key('a.b@outlook.com') <> public.kfp_email_key('ab@outlook.com'), 'dots matter outside gmail';
  assert public.kfp_email_key('ab+x@outlook.com') = public.kfp_email_key('AB@outlook.com'), '+tag ignored everywhere';
  assert public.kfp_email_key('nope') is null, 'not an e-mail';
  assert public.kfp_trial_email_blocked('x@Mailinator.com') and not public.kfp_trial_email_blocked('x@gmail.com'), 'throw-away list';
end $$;

\echo '== P21-T2 the edge IP header wins over a caller-supplied X-Forwarded-For'
select public.test_login('c2100000-0000-0000-0000-000000000001');
select public.test_hdr('{"cf-connecting-ip":"203.0.113.21","x-forwarded-for":"6.6.6.6, 203.0.113.21"}');
do $$ begin
  assert (public.claim_trial('devH0000000000000000', 'a1a1a1a1', '{"tiktok":true,"facebook":true}'))->>'plan' = 'premium', 'A claims';
end $$;
reset role;
do $$ begin
  assert (select ip = '203.0.113.21' and ip_raw->>'xff' like '6.6.6.6%' and email_key = public.kfp_email_key('nutjoy@gmail.com')
          from public.trial_claims where user_id = 'c2100000-0000-0000-0000-000000000001'), 'edge IP + raw headers + mailbox key stored';
end $$;

\echo '== P21-T3 same mailbox, other address / device / network → used (ticked)'
select public.test_login('c2100000-0000-0000-0000-000000000002');
select public.test_hdr('{"cf-connecting-ip":"192.0.2.31"}');
do $$ begin
  assert (public.get_trial_offer('devI0000000000000000', 'b2b2b2b2'))->>'reason' = 'used', 'B sees used';
  assert public.test_try($q$select public.claim_trial('devI0000000000000000', 'b2b2b2b2', '{"tiktok":true,"facebook":true}')$q$) = 'trial_used', 'B cannot claim';
end $$;
reset role;
do $$ begin assert (select source = 'email_match' from public.user_trial where user_id = 'c2100000-0000-0000-0000-000000000002'), 'B ticked: email_match'; end $$;

\echo '== P21-T4 delete the account, register again with the same e-mail → still used'
delete from auth.users where id = 'c2100000-0000-0000-0000-000000000001';
insert into auth.users (id, email, email_confirmed_at, created_at, raw_user_meta_data)
values ('c2100000-0000-0000-0000-000000000005', 'nut.joy@gmail.com', now(), now(), '{"username":"p21e"}');
insert into public.profiles (user_id, username) values ('c2100000-0000-0000-0000-000000000005', 'p21e') on conflict (user_id) do nothing;
select public.test_login('c2100000-0000-0000-0000-000000000005');
select public.test_hdr('{"cf-connecting-ip":"198.51.100.41"}');
do $$ begin
  assert (public.get_trial_offer('devJ0000000000000000', 'c3c3c3c3'))->>'reason' = 'used', 're-registered: used';
  assert public.test_try($q$select public.claim_trial('devJ0000000000000000', 'c3c3c3c3', '{"tiktok":true,"facebook":true}')$q$) = 'trial_used', 're-registered cannot claim';
end $$;
reset role;

\echo '== P21-T5 throw-away inbox: no button, no claim'
select public.test_login('c2100000-0000-0000-0000-000000000003');
select public.test_hdr('{"cf-connecting-ip":"198.51.100.51"}');
do $$ begin
  assert (public.get_trial_offer('devK0000000000000000', 'd4d4d4d4'))->>'reason' = 'email_not_allowed', 'mailinator hidden';
  assert public.test_try($q$select public.claim_trial('devK0000000000000000', 'd4d4d4d4', '{"tiktok":true,"facebook":true}')$q$) = 'email_not_allowed', 'mailinator refused';
end $$;
reset role;

\echo '== P21-T6 normal new person still fine; admin un-tick overrides the mailbox match'
select public.test_login('c2100000-0000-0000-0000-000000000004');
select public.test_hdr('{"cf-connecting-ip":"198.51.100.61"}');
do $$ begin assert (public.get_trial_offer('devL0000000000000000', 'e5e5e5e5'))->>'reason' = 'ok', 'outlook user eligible'; end $$;
reset role;
select public.test_login('b1000000-0000-0000-0000-000000000002');
select public.admin_set_trial_used('c2100000-0000-0000-0000-000000000002', false, 'อนุญาตเป็นกรณีพิเศษ');
reset role;
select public.test_login('c2100000-0000-0000-0000-000000000002');
select public.test_hdr('{"cf-connecting-ip":"192.0.2.31"}');
do $$ begin
  assert (public.get_trial_offer('devI0000000000000000', 'b2b2b2b2'))->>'reason' = 'ok', 'override → eligible';
  assert (public.claim_trial('devI0000000000000000', 'b2b2b2b2', '{"tiktok":true,"facebook":true}'))->>'plan' = 'premium', 'override claim';
end $$;
reset role;

drop function public.test_try(text); drop function public.test_hdr(jsonb);
select set_config('request.jwt.claims', '', false); select set_config('request.headers', '', false);
update public.app_settings set value = '{"days": 0}' where key = 'free_trial';
do $$ begin
  assert (select count(*) from public.kfp_security_report() where severity <> 'INFO' and check_name <> 'public_bucket') = 0,
    'security report: ' || coalesce((select string_agg(check_name || ' ' || object, '; ') from public.kfp_security_report() where severity <> 'INFO'), '');
end $$;
\echo '== P21 PASSED'
