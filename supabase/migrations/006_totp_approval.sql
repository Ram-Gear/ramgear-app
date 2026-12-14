-- Industrial Gearbox Data – Authenticator codes for tablet connection approval (Rev 1.12). Reusable for any Supabase project:
-- no project IDs, keys, secrets or e-mail addresses. Requires 001-005. ONE transaction; safe to re-run. Undo: 006_totp_approval_down.sql.
--
-- What it does
--   * An Admin can link an authenticator app (Google Authenticator or any RFC 6238 app) to the company cloud: Admin › Connection
--     requests › Authenticator. A tablet that is Waiting for approval can then type the CURRENT 6-digit code from that Admin's phone
--     instead of waiting for Issue code. This is the 'totp' method that 005 reserved in join_codes.method / rg_check_code.
--   * RFC 6238: HMAC-SHA-1, 6 digits, 30-second steps, one step of clock drift either way (±30 s). A code (time step) is accepted only
--     once per Admin: last_step is stored and any step at or before it is refused ("already used").
--   * The secret (160 random bits) lives only in public.approval_totp. RLS on, and NO role has table privileges – not anon, not
--     authenticated, not even service_role; only the SECURITY DEFINER rg_totp_* functions below read it. It is returned exactly once,
--     to the enrolling Admin on an approved tablet (to draw the QR code), while the enrollment is still pending. It is never written
--     to public.audit or any log.
--   * Enrollment is confirmed only after one correct code. Re-enrolling replaces the old phone; Reset turns it off. Enrollment, reset,
--     every approval by Authenticator and every refused re-used code are written to public.audit (never the secret or a code).
--   * Rate limits: the existing per-tablet / per-account limits on conn_verify (10 a minute, 60 a day) also cover Authenticator codes,
--     plus a company-wide limit of 60 Authenticator tries a minute. Enrollment confirm: 5 a minute, 30 a day per Admin.
--   * Fallbacks stay as they were: Issue code (Admin › Connection requests), the e-mailed first-Admin code, and the SQL recovery.
-- Needs pgcrypto (Supabase has it in schema "extensions"; this file creates it there when missing).

begin;

create extension if not exists pgcrypto with schema extensions;

create table if not exists public.approval_totp (
  id uuid primary key default gen_random_uuid(),
  member_id text not null references public.members(id) on delete cascade,
  username text not null,
  secret bytea not null,                                   -- never leaves the database except once, to the enrolling Admin
  status text not null default 'pending' check (status in ('pending', 'active', 'retired')),
  last_step bigint not null default 0,                     -- newest 30-second step accepted (replay guard)
  uses int not null default 0, last_used_at timestamptz,
  created_at timestamptz not null default now(), confirmed_at timestamptz,
  retired_at timestamptz, retired_by text, retire_reason text);
create unique index if not exists approval_totp_one_active on public.approval_totp (member_id) where status = 'active';
create unique index if not exists approval_totp_one_pending on public.approval_totp (member_id) where status = 'pending';
alter table public.approval_totp enable row level security;
revoke all on public.approval_totp from public, anon, authenticated, service_role;

-- ---------- RFC 4226 / 6238 core ----------
create or replace function public.rg_totp_code(p_secret bytea, p_step bigint) returns text language plpgsql immutable strict
set search_path = public, pg_temp as $$
declare h bytea; o int; v bigint;
begin
  h := extensions.hmac(int8send(p_step), p_secret, 'sha1');   -- 8-byte big-endian counter
  o := get_byte(h, 19) & 15;
  v := ((get_byte(h, o) & 127)::bigint << 24) | (get_byte(h, o + 1)::bigint << 16) | (get_byte(h, o + 2)::bigint << 8) | get_byte(h, o + 3)::bigint;
  return lpad((v % 1000000)::text, 6, '0');
end $$;

create or replace function public.rg_totp_step() returns bigint language sql volatile as
  $$ select floor(extract(epoch from clock_timestamp()) / 30)::bigint $$;

-- RFC 4648 base32 (no padding), for the otpauth:// URI
create or replace function public.rg_b32(p bytea) returns text language plpgsql immutable strict as $$
declare a text := 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567'; o text := ''; buf bigint := 0; bits int := 0; i int;
begin
  for i in 0 .. length(p) - 1 loop
    buf := (buf << 8) | get_byte(p, i); bits := bits + 8;
    while bits >= 5 loop o := o || substr(a, ((buf >> (bits - 5)) & 31)::int + 1, 1); bits := bits - 5; end loop;
    buf := buf & ((1::bigint << bits) - 1);
  end loop;
  if bits > 0 then o := o || substr(a, ((buf << (5 - bits)) & 31)::int + 1, 1); end if;
  return o;
end $$;

-- check one factor: the matched step (> 0) and it is consumed; -1 = right code but already used (replay); null = no match.
-- ±1 step. Row is locked so two tablets cannot use the same code at the same moment.
create or replace function public.rg_totp_match(p_factor uuid, p_input text) returns bigint language plpgsql volatile
security definer set search_path = public, pg_temp as $$
declare f public.approval_totp; cur bigint := public.rg_totp_step(); s bigint; replay boolean := false;
begin
  if p_input is null or p_input !~ '^\d{6}$' then return null; end if;
  select * into f from public.approval_totp where id = p_factor and status in ('active', 'pending') for update;
  if not found then return null; end if;
  for s in cur - 1 .. cur + 1 loop
    if public.rg_totp_code(f.secret, s) = p_input then
      if s <= f.last_step then replay := true; continue; end if;
      update public.approval_totp set last_step = s, uses = uses + 1, last_used_at = now() where id = f.id;
      return s;
    end if;
  end loop;
  return case when replay then -1 else null end;
end $$;

-- 005 reserved this branch: a join_codes row with method 'totp' keeps the approval_totp id in code_hash.
create or replace function public.rg_check_code(p_code public.join_codes, p_input text) returns boolean language plpgsql volatile as $$
begin
  if p_code.method = 'code' then return p_input ~ '^\d{6}$' and public.rg_code_hash(p_code.salt, p_code.request_id, p_input) = p_code.code_hash; end if;
  if p_code.method = 'totp' then return coalesce(public.rg_totp_match(p_code.code_hash::uuid, p_input), 0) > 0; end if;
  return false;
end $$;

-- is any active Admin's Authenticator set up? (the tablet then says it can take an Authenticator code)
create or replace function public.rg_totp_available() returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.approval_totp t join public.members m on m.id = t.member_id
                  where t.status = 'active' and m.role = 'admin' and not m.disabled) $$;

-- try a code against every active Admin's Authenticator
create or replace function public.rg_totp_try(p_input text, out factor_id uuid, out admin_name text, out replay boolean) language plpgsql volatile
security definer set search_path = public, pg_temp as $$
declare t record; s bigint;
begin
  replay := false;
  for t in select a.id, m.display_name from public.approval_totp a join public.members m on m.id = a.member_id
            where a.status = 'active' and m.role = 'admin' and not m.disabled order by a.confirmed_at loop
    s := public.rg_totp_match(t.id, p_input);
    if s > 0 then factor_id := t.id; admin_name := t.display_name; replay := false; return; end if;
    if s = -1 then replay := true; admin_name := t.display_name; end if;
  end loop;
end $$;

-- ---------- tablet side: 005's rg_conn_verify, now also taking an Authenticator code ----------
create or replace function public.rg_conn_verify(p_uid uuid, p_hash text, p_code text, p_email text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare m public.members; r public.join_requests; c public.join_codes; inp text := regexp_replace(coalesce(p_code, ''), '\s', '', 'g');
        t record; totp_on boolean := false; replay boolean := false; by_name text;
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

  -- Rev 1.12: an Authenticator code from an active Admin's phone approves the tablet directly
  totp_on := public.rg_totp_available();
  if totp_on and inp ~ '^\d{6}$' then
    if not public.rg_rate('totp-try', 'all', 60, 5000) then return jsonb_build_object('ok', false, 'error', 'rate_limited'); end if;
    select * into t from public.rg_totp_try(inp);
    replay := coalesce(t.replay, false);
    if t.factor_id is not null then
      by_name := t.admin_name || ' (Authenticator)';
      update public.join_codes set dead = true where request_id = r.id and not used and not dead;
      insert into public.join_codes (request_id, method, salt, code_hash, expires_at, used, used_at, issued_by, issued_via)
        values (r.id, 'totp', '-', t.factor_id::text, now(), true, now(), by_name, 'authenticator');
      update public.join_requests set status = 'approved', decided_at = now(), decided_by = by_name where id = r.id;
      insert into public.approved_devices (token_hash, member_id, username, tablet_name, request_id, approved_by)
        values (p_hash, m.id, m.username, r.tablet_name, r.id, by_name)
        on conflict (token_hash) do update set revoked = false, revoked_at = null, revoked_by = null, member_id = excluded.member_id, username = excluded.username,
          tablet_name = excluded.tablet_name, request_id = excluded.request_id, approved_by = excluded.approved_by, approved_at = now();
      perform public.rg_log('Connection approved', coalesce(r.tablet_name, 'unnamed tablet'), by_name, m.display_name, r.tablet_name, 'approved with Authenticator code');
      return jsonb_build_object('ok', true, 'status', 'approved', 'via', 'authenticator');
    end if;
    if replay then
      perform public.rg_log('Authenticator code refused – already used', coalesce(r.tablet_name, 'unnamed tablet'), coalesce(t.admin_name, ''), m.display_name, r.tablet_name, 'refused (re-used code)');
    end if;
  end if;

  -- the Admin-issued one-time code (005), unchanged
  select * into c from public.join_codes where request_id = r.id and method = 'code' order by created_at desc limit 1;
  if not found or c.used or c.dead or c.expires_at < now() then
    if replay then return jsonb_build_object('ok', false, 'error', 'reused'); end if;
    if totp_on then return jsonb_build_object('ok', false, 'error', 'wrong_totp'); end if;
    if not found then return jsonb_build_object('ok', false, 'error', 'no_code'); end if;
    if c.used then return jsonb_build_object('ok', false, 'error', 'used'); end if;
    if c.dead then return jsonb_build_object('ok', false, 'error', 'dead'); end if;
    return jsonb_build_object('ok', false, 'error', 'expired');
  end if;
  if not public.rg_check_code(c, inp) then
    update public.join_codes set attempts = attempts + 1, dead = (attempts + 1 >= 5) where id = c.id returning * into c;
    if c.dead then
      perform public.rg_log('Connection code cancelled – 5 wrong tries', coalesce(r.tablet_name, 'unnamed tablet'), '', m.display_name, r.tablet_name, 'code cancelled');
      return jsonb_build_object('ok', false, 'error', 'dead'); end if;
    if replay then return jsonb_build_object('ok', false, 'error', 'reused', 'left', 5 - c.attempts); end if;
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

-- ---------- Admin side (an active Admin on an approved tablet; rg_admin_ctx from 005) ----------
create or replace function public.rg_totp_admin_status(p_uid uuid, p_hash text, p_email text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare a public.members := public.rg_admin_ctx(p_uid, p_hash, p_email);
begin
  if a.id is null then return jsonb_build_object('ok', false, 'error', 'not_admin'); end if;
  return jsonb_build_object('ok', true, 'available', public.rg_totp_available(),
    'me', jsonb_build_object('memberId', a.id, 'username', a.username,
      'active', (select jsonb_build_object('confirmedAt', confirmed_at, 'lastUsedAt', last_used_at, 'uses', uses) from public.approval_totp where member_id = a.id and status = 'active'),
      'pending', exists (select 1 from public.approval_totp where member_id = a.id and status = 'pending')),
    'admins', coalesce((select jsonb_agg(jsonb_build_object('memberId', m.id, 'username', m.username, 'displayName', m.display_name, 'disabled', m.disabled,
                 'confirmedAt', t.confirmed_at, 'lastUsedAt', t.last_used_at, 'uses', t.uses, 'me', m.id = a.id) order by t.confirmed_at)
               from public.approval_totp t join public.members m on m.id = t.member_id where t.status = 'active'), '[]'));
end $$;

-- start (or restart) enrollment: a new secret, pending until confirmed. The ONLY place the secret is ever returned.
create or replace function public.rg_totp_admin_begin(p_uid uuid, p_hash text, p_email text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare a public.members := public.rg_admin_ctx(p_uid, p_hash, p_email); f public.approval_totp; issuer text := 'Ram-Gear QC'; b32 text;
begin
  if a.id is null then return jsonb_build_object('ok', false, 'error', 'not_admin'); end if;
  if not public.rg_rate('totp-begin', a.id, 3, 20) then return jsonb_build_object('ok', false, 'error', 'rate_limited'); end if;
  update public.approval_totp set status = 'retired', retired_at = now(), retired_by = a.display_name, retire_reason = 'setup restarted'
   where member_id = a.id and status = 'pending';
  insert into public.approval_totp (member_id, username, secret) values (a.id, a.username, extensions.gen_random_bytes(20)) returning * into f;
  b32 := public.rg_b32(f.secret);
  perform public.rg_log('Authenticator setup started', 'connection approval – ' || a.username, a.display_name, a.display_name, '', 'pending');
  return jsonb_build_object('ok', true, 'issuer', issuer, 'account', a.username, 'secret', b32,
    'uri', 'otpauth://totp/' || replace(issuer, ' ', '%20') || ':' || replace(a.username, ' ', '%20') || '?secret=' || b32
           || '&issuer=' || replace(issuer, ' ', '%20') || '&algorithm=SHA1&digits=6&period=30',
    'replaces', exists (select 1 from public.approval_totp where member_id = a.id and status = 'active'));
end $$;

-- confirm with the first code from the phone; replaces any earlier active Authenticator of this Admin
create or replace function public.rg_totp_admin_confirm(p_uid uuid, p_hash text, p_email text, p_code text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare a public.members := public.rg_admin_ctx(p_uid, p_hash, p_email); f public.approval_totp; s bigint; inp text := regexp_replace(coalesce(p_code, ''), '\s', '', 'g'); re boolean;
begin
  if a.id is null then return jsonb_build_object('ok', false, 'error', 'not_admin'); end if;
  select * into f from public.approval_totp where member_id = a.id and status = 'pending';
  if not found then return jsonb_build_object('ok', false, 'error', 'no_pending'); end if;
  if f.created_at < now() - interval '30 minutes' then
    update public.approval_totp set status = 'retired', retired_at = now(), retired_by = 'system', retire_reason = 'setup expired' where id = f.id;
    return jsonb_build_object('ok', false, 'error', 'setup_expired'); end if;
  if not public.rg_rate('totp-confirm', a.id, 5, 30) then return jsonb_build_object('ok', false, 'error', 'rate_limited'); end if;
  s := public.rg_totp_match(f.id, inp);
  if s is null or s < 0 then return jsonb_build_object('ok', false, 'error', 'wrong_setup'); end if;
  re := exists (select 1 from public.approval_totp where member_id = a.id and status = 'active');
  update public.approval_totp set status = 'retired', retired_at = now(), retired_by = a.display_name, retire_reason = 're-enrolled'
   where member_id = a.id and status = 'active';
  update public.approval_totp set status = 'active', confirmed_at = now(), uses = 0 where id = f.id;
  perform public.rg_log(case when re then 'Authenticator re-enrolled' else 'Authenticator enrolled' end, 'connection approval – ' || a.username, a.display_name, a.display_name, '', 'enrolled');
  return jsonb_build_object('ok', true, 'reenrolled', re);
end $$;

-- turn an Admin's Authenticator off (own, or – lost phone – another Admin's). Pending setups are cancelled too.
create or replace function public.rg_totp_admin_reset(p_uid uuid, p_hash text, p_email text, p_member text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare a public.members := public.rg_admin_ctx(p_uid, p_hash, p_email); target public.members; n int;
begin
  if a.id is null then return jsonb_build_object('ok', false, 'error', 'not_admin'); end if;
  select * into target from public.members where id = coalesce(nullif(trim(p_member), ''), a.id);
  if not found then return jsonb_build_object('ok', false, 'error', 'no_totp'); end if;
  update public.approval_totp set status = 'retired', retired_at = now(), retired_by = a.display_name, retire_reason = 'reset'
   where member_id = target.id and status in ('active', 'pending');
  get diagnostics n = row_count;
  if n = 0 then return jsonb_build_object('ok', false, 'error', 'no_totp'); end if;
  perform public.rg_log('Authenticator reset', 'connection approval – ' || target.username, a.display_name, target.display_name, '', 'reset');
  return jsonb_build_object('ok', true);
end $$;

-- a deleted / demoted / disabled Admin's Authenticator stops working at once (rg_totp_try only uses active Admins);
-- this trigger also retires it so it does not come back if the account is re-enabled.
create or replace function public.rg_totp_member_guard() returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.disabled or new.role <> 'admin' then
    update public.approval_totp set status = 'retired', retired_at = now(), retired_by = 'system',
      retire_reason = case when new.disabled then 'account disabled' else 'no longer Admin' end
     where member_id = new.id and status in ('active', 'pending');
  end if;
  return new;
end $$;
drop trigger if exists rg_totp_member_guard on public.members;
create trigger rg_totp_member_guard after update of role, disabled on public.members for each row execute function public.rg_totp_member_guard();

-- ---------- privileges: internal helpers for nobody; the RPCs the rg-admin function calls for the service role ----------
do $$ declare f record; begin
  for f in select p.oid::regprocedure as sig, p.proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname = any (array['rg_totp_code','rg_totp_step','rg_b32','rg_totp_match','rg_check_code','rg_totp_available','rg_totp_try',
              'rg_conn_verify','rg_totp_admin_status','rg_totp_admin_begin','rg_totp_admin_confirm','rg_totp_admin_reset','rg_totp_member_guard']) loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    if f.proname in ('rg_conn_verify', 'rg_totp_available', 'rg_totp_admin_status', 'rg_totp_admin_begin', 'rg_totp_admin_confirm', 'rg_totp_admin_reset', 'rg_check_code') then
      execute format('grant execute on function %s to service_role', f.sig);
    else execute format('revoke all on function %s from service_role', f.sig); end if;
  end loop; end $$;

commit;
