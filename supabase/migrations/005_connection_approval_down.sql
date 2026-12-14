-- Undo 005_connection_approval.sql: helpers back to their 003/004 definitions (no device check), approval tables removed.
-- The 'conn-…' rows it wrote to public.audit are history and are kept. ONE transaction.
begin;
create or replace function public.is_member() returns boolean language sql stable security definer set search_path = public as
  $$ select exists (select 1 from public.members where auth_user_id = auth.uid() and not disabled) $$;
create or replace function public.is_admin() returns boolean language sql stable security definer set search_path = public as
  $$ select exists (select 1 from public.members where auth_user_id = auth.uid() and not disabled and role = 'admin') $$;
create or replace function public.can_edit() returns boolean language sql stable security definer set search_path = public as
  $$ select exists (select 1 from public.members where auth_user_id = auth.uid() and not disabled and role in ('admin', 'technician')) $$;
create or replace function public.card_role() returns text language sql stable security definer set search_path = public as
  $$ select coalesce((select card_role from public.members where auth_user_id = auth.uid() and not disabled), 'none') $$;
create or replace function public.cg_role() returns text language sql stable security definer set search_path = public as
  $$ select coalesce((select changegear_role from public.members where auth_user_id = auth.uid() and not disabled), 'none') $$;
do $$ declare f record; begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = any (array['rg_device_hash','rg_banned','rg_device_ok_for','rg_device_ok','rg_gate_ok','rg_log','rg_rate','rg_code_hash','rg_new_code','rg_check_code','rg_autodeny','rg_req_json','rg_conn_request','rg_conn_status','rg_conn_verify','rg_conn_cancel','rg_admin_ctx','rg_admin_list','rg_admin_summary','rg_admin_issue','rg_admin_deny','rg_admin_ban','rg_admin_unban','rg_admin_revoke','rg_bootstrap_device','rg_recover_approve']) loop   -- only 005's functions (002's rg_card_* stay)
    execute format('drop function if exists %s cascade', f.sig);
  end loop; end $$;
drop table if exists public.join_codes, public.approved_devices, public.bans, public.rate_events, public.rg_gate cascade;
drop table if exists public.join_requests cascade;
commit;
