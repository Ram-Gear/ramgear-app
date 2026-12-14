-- Undo 006_totp_approval.sql: Authenticator approval removed; rg_conn_verify / rg_check_code back to their 005 definitions.
-- The audit rows it wrote are history and are kept. pgcrypto is left installed (other things may use it). ONE transaction.
begin;
drop trigger if exists rg_totp_member_guard on public.members;
do $$ declare f record; begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public'
            and p.proname = any (array['rg_totp_code','rg_totp_step','rg_b32','rg_totp_match','rg_totp_available','rg_totp_try',
              'rg_totp_admin_status','rg_totp_admin_begin','rg_totp_admin_confirm','rg_totp_admin_reset','rg_totp_member_guard']) loop
    execute format('drop function if exists %s cascade', f.sig);
  end loop; end $$;
drop table if exists public.approval_totp cascade;
update public.join_codes set dead = true where method = 'totp' and not dead;   -- history rows; 005 never reads them

create or replace function public.rg_check_code(p_code public.join_codes, p_input text) returns boolean language plpgsql stable as $$
begin
  if p_code.method = 'code' then return p_input ~ '^\d{6}$' and public.rg_code_hash(p_code.salt, p_code.request_id, p_input) = p_code.code_hash; end if;
  return false;
end $$;

create or replace function public.rg_conn_verify(p_uid uuid, p_hash text, p_code text, p_email text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare m public.members; r public.join_requests; c public.join_codes; inp text := regexp_replace(coalesce(p_code, ''), '\s', '', 'g');
begin
  select * into m from public.members where auth_user_id = p_uid and not disabled;
  if not found then return jsonb_build_object('ok', false, 'error', 'not_member'); end if;
  if p_hash is null then return jsonb_build_object('ok', false, 'error', 'no_device'); end if;
  select * into r from public.join_requests where member_id = m.id and device_hash = p_hash and status = 'pending';
  if public.rg_banned(m.id, m.username, p_email, p_hash, r.tablet_name, r.ip) then   -- refused even with a valid code
    perform public.rg_autodeny('ban'); return jsonb_build_object('ok', false, 'error', 'banned'); end if;
  if exists (select 1 from public.approved_devices where token_hash = p_hash and not revoked) then return jsonb_build_object('ok', true, 'status', 'approved'); end if;
  if not public.rg_rate('verify-device', p_hash, 10, 60) or not public.rg_rate('verify-member', m.id, 10, 60) then
    return jsonb_build_object('ok', false, 'error', 'rate_limited'); end if;
  if r.id is null then return jsonb_build_object('ok', false, 'error', 'no_request'); end if;
  select * into c from public.join_codes where request_id = r.id order by created_at desc limit 1;
  if not found then return jsonb_build_object('ok', false, 'error', 'no_code'); end if;
  if c.used then return jsonb_build_object('ok', false, 'error', 'used'); end if;
  if c.dead then return jsonb_build_object('ok', false, 'error', 'dead'); end if;
  if c.expires_at < now() then return jsonb_build_object('ok', false, 'error', 'expired'); end if;
  if not public.rg_check_code(c, inp) then
    update public.join_codes set attempts = attempts + 1, dead = (attempts + 1 >= 5) where id = c.id returning * into c;
    if c.dead then
      perform public.rg_log('Connection code cancelled – 5 wrong tries', coalesce(r.tablet_name, 'unnamed tablet'), '', m.display_name, r.tablet_name, 'code cancelled');
      return jsonb_build_object('ok', false, 'error', 'dead'); end if;
    return jsonb_build_object('ok', false, 'error', 'wrong', 'left', 5 - c.attempts);
  end if;
  update public.join_codes set used = true, used_at = now() where id = c.id;
  update public.join_requests set status = 'approved', decided_at = now(), decided_by = c.issued_by where id = r.id;
  insert into public.approved_devices (token_hash, member_id, username, tablet_name, request_id, approved_by)
    values (p_hash, m.id, m.username, r.tablet_name, r.id, c.issued_by)
    on conflict (token_hash) do update set revoked = false, revoked_at = null, revoked_by = null, member_id = excluded.member_id, username = excluded.username,
      tablet_name = excluded.tablet_name, request_id = excluded.request_id, approved_by = excluded.approved_by, approved_at = now();
  perform public.rg_log('Connection approved', coalesce(r.tablet_name, 'unnamed tablet'), c.issued_by, m.display_name, r.tablet_name, 'approved with code');
  return jsonb_build_object('ok', true, 'status', 'approved');
end $$;

revoke all on function public.rg_check_code(public.join_codes, text) from public, anon, authenticated;
grant execute on function public.rg_check_code(public.join_codes, text) to service_role;
revoke all on function public.rg_conn_verify(uuid, text, text, text) from public, anon, authenticated;
grant execute on function public.rg_conn_verify(uuid, text, text, text) to service_role;
commit;
