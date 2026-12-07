-- =====================================================================
-- Korea Finance Planner · Free trial hardening (07/12/2026) — migration 2200
--
-- Closes three ways to get the trial again (found in the review after migration 2100):
--   1. the same mailbox under another address  (Gmail ignores dots and "+tag": a.b+1@gmail.com = ab@gmail.com)
--   2. delete the account, register again with the same e-mail  (user_trial was deleted with the account)
--   3. throw-away inboxes (mailinator, 10minutemail, …)
-- Each claim now stores a hash of the normalised e-mail (kept after account deletion, like the device id),
-- and the raw IP headers (cf-connecting-ip / x-real-ip / x-forwarded-for) so the IP source can be audited.
-- An admin un-tick still allows one more claim (it releases that member's claims, e-mail included).
--
-- Additive and re-runnable. Rollback: re-run migration 2100 (restores both functions), drop kfp_email_key,
-- kfp_trial_email_blocked, columns trial_claims.email_key / ip_raw.
-- =====================================================================

alter table public.trial_claims add column if not exists email_key text;
alter table public.trial_claims add column if not exists ip_raw jsonb;
create index if not exists trial_claims_email_idx on public.trial_claims (email_key) where released_at is null;

alter table public.user_trial drop constraint if exists user_trial_source_check;
alter table public.user_trial add constraint user_trial_source_check check (source in ('claim', 'admin', 'device_match', 'email_match'));

-- normalised mailbox → sha256 (the address itself is not stored twice)
create or replace function public.kfp_email_key(p_email text)
returns text
language plpgsql immutable
set search_path = public, pg_catalog
as $$
declare e text := lower(btrim(coalesce(p_email, ''))); l text; d text;
begin
  if position('@' in e) = 0 then return null; end if;
  l := split_part(e, '@', 1); d := split_part(e, '@', 2);
  l := split_part(l, '+', 1);                                   -- name+tag@ → name@
  if d in ('gmail.com', 'googlemail.com') then l := replace(l, '.', ''); d := 'gmail.com'; end if;
  if l = '' or d = '' then return null; end if;
  return encode(sha256(convert_to(l || '@' || d, 'UTF8')), 'hex');
end;
$$;
revoke all on function public.kfp_email_key(text) from public, anon, authenticated;

-- throw-away inbox services (only used for the free trial; signing up still works)
create or replace function public.kfp_trial_email_blocked(p_email text)
returns boolean
language sql immutable
set search_path = public, pg_catalog
as $$
  select split_part(lower(btrim(coalesce(p_email, ''))), '@', 2) = any (array[
    'mailinator.com', '10minutemail.com', '10minutemail.net', 'guerrillamail.com', 'guerrillamail.net', 'sharklasers.com',
    'grr.la', 'yopmail.com', 'yopmail.net', 'temp-mail.org', 'tempmail.com', 'tempmail.net', 'temp-mail.io', 'tempmailo.com',
    'dispostable.com', 'trashmail.com', 'getnada.com', 'nada.email', 'maildrop.cc', 'mailnesia.com', 'mohmal.com',
    'emailondeck.com', 'fakeinbox.com', 'throwawaymail.com', 'moakt.com', 'mintemail.com', 'spamgourmet.com',
    'tmail.ws', 'tmpmail.org', 'tmpmail.net', 'burnermail.io', 'mail.tm', 'mailpoof.com', 'inboxkitten.com', 'byom.de'])
$$;
revoke all on function public.kfp_trial_email_blocked(text) from public, anon, authenticated;

create or replace function public.kfp_request_ip()
returns text
language plpgsql stable security definer
set search_path = public
as $$
declare h jsonb; v text;
begin
  begin h := nullif(current_setting('request.headers', true), '')::jsonb; exception when others then h := null; end;
  -- headers set by the edge first; the first X-Forwarded-For hop can be sent by the caller, so it is the last resort
  v := coalesce(nullif(btrim(h->>'cf-connecting-ip'), ''), nullif(btrim(h->>'x-real-ip'), ''), nullif(btrim(split_part(coalesce(h->>'x-forwarded-for', ''), ',', 1)), ''));
  if v is null or length(v) > 45 or v !~ '^[0-9A-Fa-f:.]+$' then return null; end if;
  return v;
end;
$$;
revoke all on function public.kfp_request_ip() from public, anon, authenticated;

create or replace function public.kfp_request_ip_raw()
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
declare h jsonb;
begin
  begin h := nullif(current_setting('request.headers', true), '')::jsonb; exception when others then h := null; end;
  if h is null then return null; end if;
  return jsonb_strip_nulls(jsonb_build_object('cf', left(h->>'cf-connecting-ip', 64), 'xri', left(h->>'x-real-ip', 64), 'xff', left(h->>'x-forwarded-for', 200)));
end;
$$;
revoke all on function public.kfp_request_ip_raw() from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- offer: + mailbox already used / throw-away inbox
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
  v_hit text; v_email text; v_key text; t public.user_trial; eff record; pr public.profiles;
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
  select email into v_email from auth.users where id = me;
  if public.kfp_trial_email_blocked(v_email) then return jsonb_build_object('days', v_days, 'eligible', false, 'reason', 'email_not_allowed'); end if;
  if not coalesce(t.admin_override, false) then
    v_key := public.kfp_email_key(v_email);
    if v_key is not null and exists (select 1 from public.trial_claims c where c.released_at is null and c.email_key = v_key and c.user_id is distinct from me) then
      insert into public.user_trial as u (user_id, used, source, note) values (me, true, 'email_match', 'same mailbox as an earlier account')
      on conflict (user_id) do update set used = true, source = 'email_match', note = excluded.note, updated_at = now(), updated_by = null where not u.used;
      return jsonb_build_object('days', v_days, 'eligible', false, 'reason', 'used');
    end if;
    v_hit := public.kfp_trial_device_used(v_dev, v_fp, v_ip);
    if v_hit = 'device' then
      insert into public.user_trial as u (user_id, used, source, note) values (me, true, 'device_match', 'device used by an earlier account')
      on conflict (user_id) do update set used = true, source = 'device_match', note = excluded.note, updated_at = now(), updated_by = null where not u.used;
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
-- claim: same checks + records the mailbox hash and raw IP headers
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
  v_until timestamptz; v_key text; t public.user_trial; eff record; pr public.profiles; u auth.users; v_hit text;
begin
  if me is null then raise exception 'not_authenticated' using errcode = '28000'; end if;
  if not public.kfp_rate_hit('trial:' || me, 5, 3600) then raise exception 'rate_limited' using errcode = '54000'; end if;
  if v_days = 0 then raise exception 'trial_off' using errcode = '22023'; end if;
  if v_dev = '' then raise exception 'invalid_device' using errcode = '22023'; end if;
  if coalesce((p_steps->>'tiktok')::boolean, false) is not true or coalesce((p_steps->>'facebook')::boolean, false) is not true then
    raise exception 'steps_incomplete' using errcode = '22023';
  end if;
  select * into u from auth.users where id = me;
  v_key := public.kfp_email_key(u.email);
  -- one claim at a time per account, per device and per mailbox
  perform pg_advisory_xact_lock(hashtext('kfp_trial:' || me::text));
  perform pg_advisory_xact_lock(hashtext('kfp_trial_dev:' || v_dev));
  if v_key is not null then perform pg_advisory_xact_lock(hashtext('kfp_trial_mail:' || v_key)); end if;
  select * into pr from public.profiles where user_id = me;
  if pr.suspended_at is not null then raise exception 'suspended' using errcode = '42501'; end if;
  if u.email_confirmed_at is null and not coalesce(pr.is_legacy_email, false) then
    raise exception 'email_not_verified' using errcode = '42501';
  end if;
  if public.kfp_trial_email_blocked(u.email) then raise exception 'email_not_allowed' using errcode = '42501'; end if;
  select * into t from public.user_trial where user_id = me for update;
  if found and t.used then raise exception 'trial_used' using errcode = '23505'; end if;
  select * into eff from public.kfp_effective_plan(me) limit 1;
  if eff.plan_id is distinct from 'free' then raise exception 'has_plan' using errcode = '22023'; end if;
  if not coalesce(t.admin_override, false) then
    if v_key is not null and exists (select 1 from public.trial_claims c where c.released_at is null and c.email_key = v_key and c.user_id is distinct from me) then
      insert into public.user_trial as x (user_id, used, source, note) values (me, true, 'email_match', 'same mailbox as an earlier account')
      on conflict (user_id) do update set used = true, source = 'email_match', note = excluded.note, updated_at = now(), updated_by = null;
      raise exception 'trial_used' using errcode = '23505';
    end if;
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
  insert into public.trial_claims (user_id, device_id, fp, ip, ip_raw, email_key, days, steps)
  values (me, v_dev, v_fp, v_ip, public.kfp_request_ip_raw(), v_key, v_days, jsonb_build_object('tiktok', true, 'facebook', true));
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
