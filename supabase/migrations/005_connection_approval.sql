-- Industrial Gearbox Data – connection approval (Rev 1.11). Reusable for any Supabase project: no project IDs, keys or e-mail addresses.
-- Requires 001-004. ONE transaction; safe to re-run. Undo: 005_connection_approval_down.sql.
--
-- What it does
--   * A tablet proves who it is with a random device token it generated itself (header "x-rg-device" on every REST, storage and
--     function call). Only the SHA-256 of that token is stored.
--   * public.is_member(), is_admin() and can_edit() – and so every QC table, the check-out lock and the 'ramgear-files' bucket –
--     now also require that the caller's device token is in approved_devices, not revoked, and that neither the account nor the
--     device is banned. A correct username + PIN on an unapproved tablet gets zero rows and no files.
--   * Cardfile (card_role) and Change Gear (cg_role, cg-manuals bucket) use the same gate only when it is switched on for that app
--     in public.rg_gate (default OFF, because those apps do not send x-rg-device yet; switching it on before they do locks them out).
--   * New tables join_requests, join_codes, approved_devices, bans, rate_events: RLS on, no client access at all. Every change goes
--     through the rg-admin Edge Function (service role) calling the rg_* functions below. Every issue / approve / deny / ban /
--     unban / revoke is written to public.audit (the app's history log, so it also shows on the tablets).
--   * Approval is per TABLET (device token): once a tablet is approved, any active member can sign in on it.
--   * Codes: 6 digits, bound to one request, valid 10 minutes, single use, 5 wrong tries kill the code; only sha256(salt:request:code)
--     is stored. join_codes.method ('code') leaves room for a later 'totp' method (rg_check_code dispatches on it).
-- Recovery (SQL editor, as postgres):  select public.rg_recover_approve('<username>');   approves that user's newest pending tablet.

begin;

-- ---------- tables ----------
create table if not exists public.join_requests (
  id uuid primary key default gen_random_uuid(),
  member_id text references public.members(id) on delete cascade,
  username text not null, email text,
  tablet_name text, device_hash text not null, ip text, user_agent text,
  status text not null default 'pending' check (status in ('pending', 'approved', 'denied', 'cancelled')),
  created_at timestamptz not null default now(), last_seen_at timestamptz not null default now(),
  decided_at timestamptz, decided_by text, note text);
create index if not exists join_requests_status on public.join_requests (status, created_at);
create index if not exists join_requests_member on public.join_requests (member_id, created_at);
create index if not exists join_requests_device on public.join_requests (device_hash, created_at);
create unique index if not exists join_requests_one_pending on public.join_requests (member_id, device_hash) where status = 'pending';

create table if not exists public.join_codes (
  id uuid primary key default gen_random_uuid(),
  request_id uuid not null references public.join_requests(id) on delete cascade,
  method text not null default 'code' check (method in ('code', 'totp')),   -- 'totp' reserved for later
  salt text not null, code_hash text not null,
  expires_at timestamptz not null, used boolean not null default false, used_at timestamptz,
  attempts int not null default 0, dead boolean not null default false,
  issued_by text, issued_via text, created_at timestamptz not null default now());
create index if not exists join_codes_request on public.join_codes (request_id, created_at);

create table if not exists public.approved_devices (
  id uuid primary key default gen_random_uuid(),
  token_hash text not null unique,
  member_id text references public.members(id) on delete set null, username text, tablet_name text,
  request_id uuid references public.join_requests(id) on delete set null,
  approved_by text, approved_at timestamptz not null default now(), last_seen_at timestamptz,
  revoked boolean not null default false, revoked_at timestamptz, revoked_by text);

create table if not exists public.bans (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind in ('member', 'username', 'email', 'tablet', 'device', 'ip')),
  value text not null, label text, reason text,
  active boolean not null default true, created_by text, created_at timestamptz not null default now(),
  lifted_by text, lifted_at timestamptz);
create unique index if not exists bans_one_active on public.bans (kind, lower(value)) where active;

create table if not exists public.rate_events (kind text not null, key text not null, at timestamptz not null default now());
create index if not exists rate_events_kka on public.rate_events (kind, key, at);

-- which apps enforce the device gate. qc is always enforced; card / changegear default OFF (see header).
create table if not exists public.rg_gate (app text primary key, enforced boolean not null default false);
insert into public.rg_gate (app, enforced) values ('qc', true), ('card', false), ('changegear', false) on conflict (app) do nothing;
update public.rg_gate set enforced = true where app = 'qc';

do $$ declare t text; begin
  foreach t in array array['join_requests', 'join_codes', 'approved_devices', 'bans', 'rate_events', 'rg_gate'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from public, anon, authenticated', t);
    execute format('grant all on public.%I to service_role', t);
  end loop; end $$;

-- ---------- gate helpers ----------
-- sha256 (hex) of the x-rg-device header of the current API request; null when absent. PostgREST and Supabase Storage both put
-- the request headers (lower-case names) into the 'request.headers' setting.
create or replace function public.rg_device_hash() returns text language plpgsql stable set search_path = public, pg_temp as $$
declare h text;
begin
  begin h := nullif(current_setting('request.headers', true), '')::json ->> 'x-rg-device'; exception when others then return null; end;
  if h is null or length(h) < 20 or length(h) > 200 then return null; end if;
  return encode(sha256(convert_to(h, 'UTF8')), 'hex');
end $$;

create or replace function public.rg_banned(p_member text, p_username text, p_email text, p_device text, p_tablet text, p_ip text)
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.bans b where b.active and (
       (b.kind = 'member' and b.value = p_member)
    or (b.kind = 'username' and lower(b.value) = lower(p_username))
    or (b.kind = 'email' and lower(b.value) = lower(p_email))
    or (b.kind = 'device' and b.value = p_device)
    or (b.kind = 'tablet' and lower(b.value) = lower(p_tablet))
    or (b.kind = 'ip' and b.value = p_ip))) $$;

-- the core check: active member + approved, unrevoked device + nothing banned
create or replace function public.rg_device_ok_for(p_uid uuid, p_hash text, p_email text) returns boolean
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare m public.members; d public.approved_devices;
begin
  if p_uid is null or p_hash is null then return false; end if;
  select * into m from public.members where auth_user_id = p_uid and not disabled;
  if not found then return false; end if;
  select * into d from public.approved_devices where token_hash = p_hash and not revoked;
  if not found then return false; end if;
  return not public.rg_banned(m.id, m.username, p_email, p_hash, d.tablet_name, null);
end $$;
create or replace function public.rg_device_ok() returns boolean language sql stable security definer set search_path = public, pg_temp as
  $$ select public.rg_device_ok_for(auth.uid(), public.rg_device_hash(), auth.jwt() ->> 'email') $$;
create or replace function public.rg_gate_ok(p_app text) returns boolean language sql stable security definer set search_path = public, pg_temp as
  $$ select case when coalesce((select enforced from public.rg_gate where app = p_app), p_app = 'qc') then public.rg_device_ok() else true end $$;

-- ---------- the existing helpers, now gated ----------
create or replace function public.is_member() returns boolean language sql stable security definer set search_path = public as
  $$ select exists (select 1 from public.members where auth_user_id = auth.uid() and not disabled) and public.rg_gate_ok('qc') $$;
create or replace function public.is_admin() returns boolean language sql stable security definer set search_path = public as
  $$ select exists (select 1 from public.members where auth_user_id = auth.uid() and not disabled and role = 'admin') and public.rg_gate_ok('qc') $$;
create or replace function public.can_edit() returns boolean language sql stable security definer set search_path = public as
  $$ select exists (select 1 from public.members where auth_user_id = auth.uid() and not disabled and role in ('admin', 'technician')) and public.rg_gate_ok('qc') $$;
create or replace function public.card_role() returns text language sql stable security definer set search_path = public as
  $$ select case when public.rg_gate_ok('card') then coalesce((select card_role from public.members where auth_user_id = auth.uid() and not disabled), 'none') else 'none' end $$;
create or replace function public.cg_role() returns text language sql stable security definer set search_path = public as
  $$ select case when public.rg_gate_ok('changegear') then coalesce((select changegear_role from public.members where auth_user_id = auth.uid() and not disabled), 'none') else 'none' end $$;

-- ---------- internals ----------
create or replace function public.rg_log(p_action text, p_item text, p_admin text, p_user text, p_tablet text, p_result text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare i text := 'conn-' || replace(gen_random_uuid()::text, '-', '');
begin
  insert into public.audit (id, at, data, user_id) values (i, now(), jsonb_build_object('id', i, 'at', (extract(epoch from now()) * 1000)::bigint,
    'action', p_action, 'item', coalesce(p_item, ''), 'admin', coalesce(p_admin, ''), 'user', coalesce(p_user, ''),
    'tablet', coalesce(p_tablet, ''), 'result', coalesce(p_result, ''), 'source', 'cloud'), null);
end $$;

-- returns true when under the limit (and records the event)
create or replace function public.rg_rate(p_kind text, p_key text, p_per_min int, p_per_day int) returns boolean
language plpgsql security definer set search_path = public, pg_temp as $$
declare n_min int; n_day int;
begin
  delete from public.rate_events where at < now() - interval '2 days';
  select count(*) filter (where at > now() - interval '1 minute'), count(*) into n_min, n_day
    from public.rate_events where kind = p_kind and key = p_key and at > now() - interval '1 day';
  if n_min >= p_per_min or n_day >= p_per_day then return false; end if;
  insert into public.rate_events (kind, key) values (p_kind, p_key);
  return true;
end $$;

create or replace function public.rg_code_hash(p_salt text, p_request uuid, p_code text) returns text language sql immutable as
  $$ select encode(sha256(convert_to(p_salt || ':' || p_request::text || ':' || p_code, 'UTF8')), 'hex') $$;

-- new 6-digit code for a request (kills any earlier live code). 48 random bits from gen_random_uuid() (pg_strong_random).
create or replace function public.rg_new_code(p_request uuid, p_via text, p_by text) returns text
language plpgsql security definer set search_path = public, pg_temp as $$
declare c text; s text := replace(gen_random_uuid()::text, '-', '');
begin
  update public.join_codes set dead = true where request_id = p_request and not used and not dead;
  c := lpad(((('x' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 12))::bit(48)::bigint) % 1000000)::text, 6, '0');
  insert into public.join_codes (request_id, method, salt, code_hash, expires_at, issued_by, issued_via)
    values (p_request, 'code', s, public.rg_code_hash(s, p_request, c), now() + interval '10 minutes', p_by, p_via);
  return c;
end $$;

-- pluggable verify: one branch per method ('totp' would check a server-side secret here)
create or replace function public.rg_check_code(p_code public.join_codes, p_input text) returns boolean language plpgsql stable as $$
begin
  if p_code.method = 'code' then return p_input ~ '^\d{6}$' and public.rg_code_hash(p_code.salt, p_code.request_id, p_input) = p_code.code_hash; end if;
  return false;
end $$;

-- pending requests that a ban (or banned subject) covers are denied
create or replace function public.rg_autodeny(p_by text) returns int language plpgsql security definer set search_path = public, pg_temp as $$
declare n int;
begin
  update public.join_requests r set status = 'denied', decided_at = now(), decided_by = p_by, note = 'banned'
   where r.status = 'pending' and public.rg_banned(r.member_id, r.username, r.email, r.device_hash, r.tablet_name, r.ip);
  get diagnostics n = row_count;
  update public.join_codes c set dead = true from public.join_requests r
   where c.request_id = r.id and r.status = 'denied' and r.note = 'banned' and not c.used and not c.dead;
  update public.approved_devices d set revoked = true, revoked_at = now(), revoked_by = p_by
   where not d.revoked and exists (select 1 from public.bans b where b.active and ((b.kind = 'device' and b.value = d.token_hash) or (b.kind = 'tablet' and lower(b.value) = lower(d.tablet_name))));
  return n;
end $$;

create or replace function public.rg_req_json(r public.join_requests) returns jsonb language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object('id', r.id, 'username', r.username, 'displayName', (select display_name from public.members where id = r.member_id),
    'role', (select role from public.members where id = r.member_id), 'tablet', r.tablet_name, 'ip', r.ip, 'status', r.status,
    'createdAt', r.created_at, 'decidedAt', r.decided_at, 'decidedBy', r.decided_by, 'note', r.note,
    'code', (select jsonb_build_object('issuedAt', c.created_at, 'expiresAt', c.expires_at, 'used', c.used, 'dead', c.dead, 'attempts', c.attempts, 'via', c.issued_via)
               from public.join_codes c where c.request_id = r.id order by c.created_at desc limit 1)) $$;

-- ---------- requester side (called by rg-admin with the verified auth user id + device hash) ----------
create or replace function public.rg_conn_request(p_uid uuid, p_hash text, p_tablet text, p_ip text, p_ua text, p_email text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare m public.members; r public.join_requests; boot boolean; c text; n_min int; n_day int;
begin
  select * into m from public.members where auth_user_id = p_uid and not disabled;
  if not found then return jsonb_build_object('ok', false, 'error', 'not_member'); end if;
  if p_hash is null or p_hash !~ '^[0-9a-f]{64}$' then return jsonb_build_object('ok', false, 'error', 'no_device'); end if;
  if public.rg_banned(m.id, m.username, p_email, p_hash, p_tablet, p_ip) then
    perform public.rg_autodeny('ban');
    return jsonb_build_object('ok', false, 'error', 'banned');
  end if;
  if exists (select 1 from public.approved_devices where token_hash = p_hash and not revoked) then
    update public.approved_devices set last_seen_at = now() where token_hash = p_hash;
    return jsonb_build_object('ok', true, 'status', 'approved');
  end if;
  select * into r from public.join_requests where member_id = m.id and device_hash = p_hash and status = 'pending';
  if found then
    update public.join_requests set last_seen_at = now(), tablet_name = coalesce(nullif(trim(p_tablet), ''), tablet_name), ip = coalesce(p_ip, ip) where id = r.id;
    return jsonb_build_object('ok', true, 'status', 'pending', 'requestId', r.id,
      'codeIssued', exists (select 1 from public.join_codes where request_id = r.id and not used and not dead and expires_at > now()));
  end if;
  -- rate limit: new requests per member and per device, 1 a minute and 10 a day
  select count(*) filter (where created_at > now() - interval '1 minute'), count(*) into n_min, n_day
    from public.join_requests where member_id = m.id and created_at > now() - interval '1 day';
  if n_min >= 1 or n_day >= 10 then return jsonb_build_object('ok', false, 'error', 'rate_limited'); end if;
  select count(*) filter (where created_at > now() - interval '1 minute'), count(*) into n_min, n_day
    from public.join_requests where device_hash = p_hash and created_at > now() - interval '1 day';
  if n_min >= 1 or n_day >= 10 then return jsonb_build_object('ok', false, 'error', 'rate_limited'); end if;
  insert into public.join_requests (member_id, username, email, tablet_name, device_hash, ip, user_agent)
    values (m.id, m.username, p_email, nullif(trim(p_tablet), ''), p_hash, p_ip, left(p_ua, 300)) returning * into r;
  perform public.rg_log('Connection requested', coalesce(r.tablet_name, 'unnamed tablet'), '', m.display_name, r.tablet_name, 'pending');
  -- bootstrap: an Admin asks and no tablet of an active Admin is approved yet -> the code is e-mailed to the owner (NOTIFY_EMAIL)
  boot := m.role = 'admin' and not exists (select 1 from public.approved_devices d join public.members a on a.id = d.member_id
                                              where not d.revoked and a.role = 'admin' and not a.disabled);
  if boot then
    c := public.rg_new_code(r.id, 'bootstrap-email', 'first Admin tablet (e-mailed)');
    perform public.rg_log('Connection code issued', coalesce(r.tablet_name, 'unnamed tablet') || ' – first Admin tablet, code e-mailed to the owner', 'system', m.display_name, r.tablet_name, 'e-mailed');
  end if;
  return jsonb_build_object('ok', true, 'status', 'pending', 'requestId', r.id, 'created', true, 'notify', true, 'bootstrap', boot,
    'bootstrapCode', c, 'username', m.username, 'displayName', m.display_name, 'role', m.role, 'tablet', r.tablet_name, 'ip', r.ip, 'at', r.created_at);
end $$;

create or replace function public.rg_conn_status(p_uid uuid, p_hash text, p_email text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare m public.members; r public.join_requests;
begin
  select * into m from public.members where auth_user_id = p_uid and not disabled;
  if not found then return jsonb_build_object('ok', false, 'error', 'not_member'); end if;
  if p_hash is null then return jsonb_build_object('ok', false, 'error', 'no_device'); end if;
  if public.rg_banned(m.id, m.username, p_email, p_hash, (select tablet_name from public.approved_devices where token_hash = p_hash), null) then
    perform public.rg_autodeny('ban'); return jsonb_build_object('ok', false, 'error', 'banned'); end if;
  if exists (select 1 from public.approved_devices where token_hash = p_hash and not revoked) then
    update public.approved_devices set last_seen_at = now() where token_hash = p_hash;
    return jsonb_build_object('ok', true, 'status', 'approved'); end if;
  select * into r from public.join_requests where member_id = m.id and device_hash = p_hash order by created_at desc limit 1;
  if not found then return jsonb_build_object('ok', true, 'status', 'none'); end if;
  if r.status = 'pending' then update public.join_requests set last_seen_at = now() where id = r.id; end if;
  return jsonb_build_object('ok', true, 'status', case when r.status = 'approved' then 'none' else r.status end, 'requestId', r.id,
    'codeIssued', exists (select 1 from public.join_codes where request_id = r.id and not used and not dead and expires_at > now()));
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

create or replace function public.rg_conn_cancel(p_uid uuid, p_hash text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare n int;
begin
  update public.join_requests r set status = 'cancelled', decided_at = now(), decided_by = 'requester'
   from public.members m where m.auth_user_id = p_uid and r.member_id = m.id and r.device_hash = p_hash and r.status = 'pending';
  get diagnostics n = row_count;
  update public.join_codes c set dead = true from public.join_requests r where c.request_id = r.id and r.status = 'cancelled' and r.device_hash = p_hash and not c.used and not c.dead;
  return jsonb_build_object('ok', true, 'cancelled', n);
end $$;

-- ---------- admin side (the caller must be an active Admin on an approved tablet) ----------
create or replace function public.rg_admin_ctx(p_uid uuid, p_hash text, p_email text) returns public.members
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare m public.members;
begin
  select * into m from public.members where auth_user_id = p_uid and not disabled and role = 'admin';
  if not found or not public.rg_device_ok_for(p_uid, p_hash, p_email) then return null; end if;
  return m;
end $$;

create or replace function public.rg_admin_list(p_uid uuid, p_hash text, p_email text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare a public.members := public.rg_admin_ctx(p_uid, p_hash, p_email);
begin
  if a.id is null then return jsonb_build_object('ok', false, 'error', 'not_admin'); end if;
  return jsonb_build_object('ok', true,
    'requests', coalesce((select jsonb_agg(public.rg_req_json(r) order by r.status <> 'pending', r.created_at desc) from public.join_requests r
                           where r.status = 'pending' or r.created_at > now() - interval '7 days'), '[]'),
    'devices', coalesce((select jsonb_agg(jsonb_build_object('id', d.id, 'username', d.username, 'displayName', (select display_name from public.members where id = d.member_id),
                           'tablet', d.tablet_name, 'approvedBy', d.approved_by, 'approvedAt', d.approved_at, 'lastSeenAt', d.last_seen_at,
                           'revoked', d.revoked, 'revokedAt', d.revoked_at, 'revokedBy', d.revoked_by, 'thisTablet', d.token_hash = p_hash)
                           order by d.revoked, d.approved_at desc) from public.approved_devices d), '[]'),
    'bans', coalesce((select jsonb_agg(jsonb_build_object('id', b.id, 'kind', b.kind, 'value', case when b.kind = 'device' then left(b.value, 8) || '…' else b.value end,
                           'label', b.label, 'reason', b.reason, 'createdBy', b.created_by, 'createdAt', b.created_at) order by b.created_at desc)
                       from public.bans b where b.active), '[]'));
end $$;

create or replace function public.rg_admin_summary(p_uid uuid, p_hash text, p_email text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if (public.rg_admin_ctx(p_uid, p_hash, p_email)).id is null then return jsonb_build_object('ok', false, 'error', 'not_admin'); end if;
  return jsonb_build_object('ok', true, 'pending', (select count(*) from public.join_requests where status = 'pending'));
end $$;

create or replace function public.rg_admin_issue(p_uid uuid, p_hash text, p_email text, p_request uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare a public.members := public.rg_admin_ctx(p_uid, p_hash, p_email); r public.join_requests; c text;
begin
  if a.id is null then return jsonb_build_object('ok', false, 'error', 'not_admin'); end if;
  select * into r from public.join_requests where id = p_request;
  if not found then return jsonb_build_object('ok', false, 'error', 'no_request'); end if;
  if public.rg_banned(r.member_id, r.username, r.email, r.device_hash, r.tablet_name, r.ip) then
    perform public.rg_autodeny('ban'); return jsonb_build_object('ok', false, 'error', 'banned'); end if;
  if r.status <> 'pending' then return jsonb_build_object('ok', false, 'error', 'not_pending', 'status', r.status); end if;
  if not public.rg_rate('issue-request', r.id::text, 1, 20) or not public.rg_rate('issue-admin', a.id, 10, 100) then
    return jsonb_build_object('ok', false, 'error', 'rate_limited'); end if;
  c := public.rg_new_code(r.id, 'admin', a.display_name);
  perform public.rg_log('Connection code issued', coalesce(r.tablet_name, 'unnamed tablet') || ' for ' || r.username, a.display_name, r.username, r.tablet_name, 'code shown to admin');
  return jsonb_build_object('ok', true, 'code', c, 'expiresAt', now() + interval '10 minutes', 'request', public.rg_req_json(r));
end $$;

create or replace function public.rg_admin_deny(p_uid uuid, p_hash text, p_email text, p_request uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare a public.members := public.rg_admin_ctx(p_uid, p_hash, p_email); r public.join_requests;
begin
  if a.id is null then return jsonb_build_object('ok', false, 'error', 'not_admin'); end if;
  update public.join_requests set status = 'denied', decided_at = now(), decided_by = a.display_name where id = p_request and status = 'pending' returning * into r;
  if r.id is null then return jsonb_build_object('ok', false, 'error', 'not_pending'); end if;
  update public.join_codes set dead = true where request_id = r.id and not used and not dead;
  perform public.rg_log('Connection denied', coalesce(r.tablet_name, 'unnamed tablet') || ' for ' || r.username, a.display_name, r.username, r.tablet_name, 'denied');
  return jsonb_build_object('ok', true);
end $$;

-- ban one thing (p_kind + p_value), or – with p_request and no p_kind – the request's account and its device
create or replace function public.rg_admin_ban(p_uid uuid, p_hash text, p_email text, p_kind text, p_value text, p_reason text, p_request uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare a public.members := public.rg_admin_ctx(p_uid, p_hash, p_email); r public.join_requests; d public.approved_devices; v text := trim(coalesce(p_value, '')); n int := 0; kinds text[]; vals text[]; labels text[]; i int;
begin
  if a.id is null then return jsonb_build_object('ok', false, 'error', 'not_admin'); end if;
  if p_request is not null and p_kind is null then
    select * into r from public.join_requests where id = p_request;
    if not found then return jsonb_build_object('ok', false, 'error', 'no_request'); end if;
    kinds := array['member', 'device']; vals := array[r.member_id, r.device_hash];
    labels := array[r.username, 'tablet "' || coalesce(r.tablet_name, '?') || '" (' || r.username || ')'];
  elsif p_kind = 'device' and p_request is null then   -- from the approved tablets list: p_value is approved_devices.id
    select * into d from public.approved_devices where id::text = v;
    if not found then return jsonb_build_object('ok', false, 'error', 'no_device'); end if;
    kinds := array['device']; vals := array[d.token_hash]; labels := array['tablet "' || coalesce(d.tablet_name, '?') || '" (' || coalesce(d.username, '?') || ')'];
  else
    if p_kind is null or p_kind not in ('username', 'email', 'tablet', 'ip', 'member') or v = '' then return jsonb_build_object('ok', false, 'error', 'bad_ban'); end if;
    kinds := array[p_kind]; vals := array[case when p_kind in ('username', 'email', 'tablet') then lower(v) else v end]; labels := array[v];
  end if;
  for i in 1 .. array_length(kinds, 1) loop
    if vals[i] is null then continue; end if;
    -- never let an Admin lock out the tablet / account they are using right now
    if (kinds[i] = 'device' and vals[i] = p_hash) or (kinds[i] = 'member' and vals[i] = a.id) or (kinds[i] = 'username' and vals[i] = a.username)
       or (kinds[i] = 'tablet' and vals[i] = lower((select tablet_name from public.approved_devices where token_hash = p_hash))) then
      return jsonb_build_object('ok', false, 'error', 'self'); end if;
  end loop;
  for i in 1 .. array_length(kinds, 1) loop
    if vals[i] is null then continue; end if;
    insert into public.bans (kind, value, label, reason, created_by) values (kinds[i], vals[i], labels[i], nullif(trim(p_reason), ''), a.display_name)
      on conflict do nothing;
    if found then n := n + 1; perform public.rg_log('Banned', kinds[i] || ': ' || labels[i], a.display_name, coalesce(r.username, ''), coalesce(r.tablet_name, d.tablet_name), 'banned'); end if;
  end loop;
  perform public.rg_autodeny('ban by ' || a.display_name);
  return jsonb_build_object('ok', true, 'added', n);
end $$;

create or replace function public.rg_admin_unban(p_uid uuid, p_hash text, p_email text, p_ban uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare a public.members := public.rg_admin_ctx(p_uid, p_hash, p_email); b public.bans;
begin
  if a.id is null then return jsonb_build_object('ok', false, 'error', 'not_admin'); end if;
  update public.bans set active = false, lifted_at = now(), lifted_by = a.display_name where id = p_ban and active returning * into b;
  if b.id is null then return jsonb_build_object('ok', false, 'error', 'no_ban'); end if;
  perform public.rg_log('Unbanned', b.kind || ': ' || coalesce(b.label, b.value), a.display_name, '', '', 'unbanned');
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.rg_admin_revoke(p_uid uuid, p_hash text, p_email text, p_device uuid) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare a public.members := public.rg_admin_ctx(p_uid, p_hash, p_email); d public.approved_devices;
begin
  if a.id is null then return jsonb_build_object('ok', false, 'error', 'not_admin'); end if;
  select * into d from public.approved_devices where id = p_device;
  if not found or d.revoked then return jsonb_build_object('ok', false, 'error', 'no_device'); end if;
  if d.token_hash = p_hash then return jsonb_build_object('ok', false, 'error', 'self'); end if;
  update public.approved_devices set revoked = true, revoked_at = now(), revoked_by = a.display_name where id = d.id;
  perform public.rg_log('Tablet approval revoked', coalesce(d.tablet_name, 'unnamed tablet') || ' (' || coalesce(d.username, '?') || ')', a.display_name, coalesce(d.username, ''), d.tablet_name, 'revoked');
  return jsonb_build_object('ok', true);
end $$;

-- the very first cloud Admin (rg-admin 'bootstrap', proved by the RG_SETUP_CODE secret) approves the tablet it runs on
create or replace function public.rg_bootstrap_device(p_member text, p_hash text, p_tablet text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare m public.members;
begin
  select * into m from public.members where id = p_member;
  if not found or p_hash is null or p_hash !~ '^[0-9a-f]{64}$' then return jsonb_build_object('ok', false); end if;
  insert into public.approved_devices (token_hash, member_id, username, tablet_name, approved_by) values (p_hash, m.id, m.username, nullif(trim(p_tablet), ''), 'cloud setup code')
    on conflict (token_hash) do update set revoked = false, revoked_at = null, revoked_by = null, approved_at = now(), approved_by = 'cloud setup code';
  perform public.rg_log('Connection approved', coalesce(nullif(trim(p_tablet), ''), 'unnamed tablet') || ' – first tablet (cloud setup code)', 'cloud setup', m.display_name, p_tablet, 'approved');
  return jsonb_build_object('ok', true);
end $$;

-- RECOVERY ONLY (SQL editor as postgres; not callable through the API): approve the newest pending tablet of a user.
create or replace function public.rg_recover_approve(p_username text) returns text
language plpgsql security definer set search_path = public, pg_temp as $$
declare r public.join_requests;
begin
  select * into r from public.join_requests where username = lower(trim(p_username)) and status = 'pending' order by created_at desc limit 1;
  if not found then return 'No pending connection request for "' || p_username || '". On the tablet tap Connect (or Check again) first.'; end if;
  update public.join_requests set status = 'approved', decided_at = now(), decided_by = 'recovery (SQL editor)' where id = r.id;
  update public.join_codes set dead = true where request_id = r.id and not used and not dead;
  insert into public.approved_devices (token_hash, member_id, username, tablet_name, request_id, approved_by)
    values (r.device_hash, r.member_id, r.username, r.tablet_name, r.id, 'recovery (SQL editor)')
    on conflict (token_hash) do update set revoked = false, revoked_at = null, revoked_by = null, approved_at = now(), approved_by = 'recovery (SQL editor)', request_id = r.id;
  update public.bans set active = false, lifted_at = now(), lifted_by = 'recovery (SQL editor)'
   where active and ((kind = 'device' and value = r.device_hash) or (kind = 'member' and value = r.member_id) or (kind = 'username' and lower(value) = r.username));
  perform public.rg_log('Connection approved', coalesce(r.tablet_name, 'unnamed tablet') || ' – recovery (SQL editor)', 'recovery', r.username, r.tablet_name, 'approved');
  return 'Approved tablet "' || coalesce(r.tablet_name, '?') || '" for ' || r.username || '. Tap Check again on the tablet.';
end $$;

-- ---------- privileges: rg_* are for the service role (rg-admin) only; recovery is for the SQL editor only ----------
do $$ declare f record; begin
  for f in select p.oid::regprocedure as sig, p.proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname = any (array['rg_device_hash','rg_banned','rg_device_ok_for','rg_device_ok','rg_gate_ok','rg_log','rg_rate','rg_code_hash','rg_new_code','rg_check_code','rg_autodeny','rg_req_json','rg_conn_request','rg_conn_status','rg_conn_verify','rg_conn_cancel','rg_admin_ctx','rg_admin_list','rg_admin_summary','rg_admin_issue','rg_admin_deny','rg_admin_ban','rg_admin_unban','rg_admin_revoke','rg_bootstrap_device','rg_recover_approve']) loop   -- only this migration's functions (002's rg_card_* are left alone)
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    if f.proname <> 'rg_recover_approve' then execute format('grant execute on function %s to service_role', f.sig);
    else execute format('revoke all on function %s from service_role', f.sig); end if;
  end loop; end $$;
do $$ declare f text; begin
  foreach f in array array['is_member', 'is_admin', 'can_edit', 'card_role', 'cg_role'] loop
    execute format('revoke all on function public.%I() from public, anon', f);
    execute format('grant execute on function public.%I() to authenticated', f);
  end loop; end $$;

commit;
