// rg-admin: user administration for Industrial Gearbox Data (Rev 1.2; Rev 1.11: tablet connection approval).
// The service-role key exists only here (Supabase injects it into Edge Functions); the app never has it.
// Deploy with JWT verification OFF (the function checks the caller itself); set the secret RG_SETUP_CODE for the one-time bootstrap.
// Rev 1.11 – connection approval (migration 005). Every tablet sends its own random device token in the header x-rg-device; the
// database only serves data to a tablet whose token (sha256) is in approved_devices. This function runs the approval flow by calling
// the rg_* SQL functions (service role); the SQL does all checks, codes, rate limits and audit rows.
// Optional secrets for the owner's e-mail notice (Resend): RESEND_API_KEY, NOTIFY_EMAIL, NOTIFY_FROM. Unset = no e-mail, never an error.
// No address is written in this file.
// Rev 1.12 – Authenticator approval (migration 006): an Admin links an authenticator app (conn_totp_* actions); a waiting tablet may
// then type the current 6-digit Authenticator code instead of an issued code. The secret stays in the database (SECURITY DEFINER SQL
// does the RFC 6238 check); this function only passes it through once, at enrollment, and never logs request or response bodies.
import { createClient } from "npm:@supabase/supabase-js@2";

const URL_ = Deno.env.get("SUPABASE_URL")!;
const SERVICE = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const SETUP_CODE = Deno.env.get("RG_SETUP_CODE") || "";
const RESEND_KEY = Deno.env.get("RESEND_API_KEY") || "", NOTIFY_EMAIL = Deno.env.get("NOTIFY_EMAIL") || "", NOTIFY_FROM = Deno.env.get("NOTIFY_FROM") || "";
const RESEND_URL = Deno.env.get("RESEND_API_URL") || "https://api.resend.com/emails";   // overridable for local tests only
const APP_URL = Deno.env.get("RG_APP_URL") || "https://ram-gear.github.io/ramgear-app/";
const admin = createClient(URL_, SERVICE, { auth: { persistSession: false, autoRefreshToken: false } });
const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info, x-rg-device", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const out = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });
class Fail extends Error { constructor(msg: string, public status = 400) { super(msg); } }

const norm = (u: unknown) => String(u ?? "").trim().toLowerCase();
const hex = (s: string) => Array.from(new TextEncoder().encode(s)).map((b) => b.toString(16).padStart(2, "0")).join("");
// Same mapping as js/cloud.js: username -> sign-in e-mail, secret -> Supabase password (padded so 4-digit PINs meet the 6-char minimum).
const emailFor = (username: string) => `u${hex(norm(username))}@users.invalid`;
const cloudPw = (secret: string) => `rg1:${secret}`;
const validSecret = (s: unknown) => typeof s === "string" && (/^\d{4,8}$/.test(s) || (s.length >= 8 && !/^\d+$/.test(s)));
const unb64 = (s: string) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));
async function pbkdf2(secret: string, salt: Uint8Array, iterations: number) {
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(secret), "PBKDF2", false, ["deriveBits"]);
  return new Uint8Array(await crypto.subtle.deriveBits({ name: "PBKDF2", hash: "SHA-256", salt, iterations }, key, 256));
}
async function verifySecret(rec: any, secret: string) {
  if (!rec || !rec.hash || !rec.salt || !(rec.iterations > 0)) return false;
  const h = await pbkdf2(secret, unb64(rec.salt), rec.iterations), ref = unb64(rec.hash);
  let d = h.length ^ ref.length; for (let i = 0; i < Math.min(h.length, ref.length); i++) d |= h[i] ^ ref[i];
  return d === 0;
}
const cleanSecret = (s: any) => s && s.hash && s.salt ? { algo: String(s.algo || "PBKDF2-SHA-256"), iterations: Number(s.iterations), salt: String(s.salt), hash: String(s.hash) } : null;
// Rev 1.9: QC role admin / technician / viewer (view only); card_role = the Cardfile app permission (none / viewer / editor / admin).
// card_role is only written when the client sends a valid value, so older app versions never reset it.
const ROLES = ["admin", "technician", "viewer"], CARD_ROLES = ["none", "viewer", "editor", "admin"], CG_ROLES = ["none", "viewer", "admin"];   // Rev 1.10: changegear_role (Change Gear app)
function cleanUser(u: any) {
  const username = norm(u?.username), display_name = String(u?.displayName ?? "").trim();
  if (!u?.id || !username || !display_name) throw new Fail("user needs id, username and displayName");
  const row: any = { id: String(u.id), username, display_name, role: ROLES.includes(u.role) ? u.role : "technician", disabled: !!u.disabled };
  if (CARD_ROLES.includes(u?.cardRole)) row.card_role = u.cardRole;
  if (CG_ROLES.includes(u?.cgRole)) row.changegear_role = u.cgRole;
  return row;
}
async function memberCount() {
  const { count, error } = await admin.from("members").select("id", { count: "exact", head: true });
  if (error) throw new Fail(error.message, 500); return count ?? 0;
}
async function callerMember(req: Request) {
  const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  if (!token) throw new Fail("sign in first", 401);
  const { data, error } = await admin.auth.getUser(token);
  if (error || !data?.user) throw new Fail("session expired – sign in again", 401);
  const { data: m } = await admin.from("members").select("*").eq("auth_user_id", data.user.id).maybeSingle();
  if (!m || m.disabled) throw new Fail("not an active member", 403);
  return m;
}
/* ---------- Rev 1.11: connection approval ---------- */
// sha256 (hex) of the tablet's device token header, or null. Same hash as public.rg_device_hash() in the database.
async function deviceHash(req: Request) {
  const t = req.headers.get("x-rg-device") || "";
  if (t.length < 20 || t.length > 200) return null;
  const d = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(t)));
  return Array.from(d).map((b) => b.toString(16).padStart(2, "0")).join("");
}
const clientIp = (req: Request) => (req.headers.get("x-forwarded-for") || "").split(",")[0].trim() || req.headers.get("cf-connecting-ip") || req.headers.get("x-real-ip") || null;
async function callerUser(req: Request) {
  const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  if (!token) throw new Fail("sign in first", 401);
  const { data, error } = await admin.auth.getUser(token);
  if (error || !data?.user) throw new Fail("session expired – sign in again", 401);
  return data.user;
}
async function rpc(name: string, args: Record<string, unknown>) {
  const { data, error } = await admin.rpc(name, args);
  if (error) throw new Fail(error.message, 500);
  return data as any;
}
// what the requester sees for each refusal (a banned subject only ever gets the generic sentence)
const CONN_MSG: Record<string, string> = {
  banned: "Connection not allowed. Contact your administrator.",
  rate_limited: "Too many tries. Wait a minute and try again.",
  wrong: "That code is not right. Check it and try again.",
  expired: "That code has expired (codes work for 10 minutes). Ask your administrator for a new one.",
  used: "That code was already used. Ask your administrator for a new one.",
  dead: "Too many wrong tries – that code no longer works. Ask your administrator for a new one.",
  no_code: "No code has been issued for this tablet yet. Ask your administrator to tap Issue code.",
  no_request: "There is no open request for this tablet. Tap Cancel and connect again.",
  not_member: "This account is not an active member of the company cloud.",
  no_device: "This tablet has no device key. Update the app and try again.",
  not_admin: "Admin only, on an approved tablet.",
  not_pending: "That request is no longer waiting.",
  self: "You can't ban or revoke the tablet or account you are using right now.",
  bad_ban: "Choose what to ban and enter a value.",
  no_ban: "That ban was already lifted.",
  reused: "That Authenticator code was already used. Wait for the next code (they change every 30 seconds) and try again.",
  wrong_totp: "That code is not right. Type the current code from the administrator's Authenticator app, or ask for a code with Issue code.",
  no_pending: "Start the Authenticator setup again (tap Set up Authenticator).",
  setup_expired: "The setup took longer than 30 minutes. Start it again.",
  wrong_setup: "That code is not right. Type the 6-digit code the app shows now for Ram-Gear QC (check the phone's clock is set automatically).",
  no_totp: "No Authenticator is set up for that account.",
};
function connOut(r: any) {
  if (r && r.ok === false) return out({ ok: false, code: r.error, error: CONN_MSG[r.error] || r.error, left: r.left }, r.error === "banned" ? 403 : 200);
  const { bootstrapCode: _hidden, ...rest } = r || {};   // a first-Admin code is e-mailed only, never returned to the tablet
  return out({ ...rest, ok: true });
}
const chicago = (iso: string) => new Date(iso).toLocaleString("en-US", { timeZone: "America/Chicago", dateStyle: "medium", timeStyle: "short" }) + " (Central)";
const escH = (s: unknown) => String(s ?? "").replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]!));
// e-mail to the owner through Resend. Skipped (logged) when the secrets are not set; any failure is logged and ignored.
async function notifyOwner(subject: string, lines: string[]) {
  if (!RESEND_KEY || !NOTIFY_EMAIL || !NOTIFY_FROM) { console.log("rg-admin: e-mail notice skipped (RESEND_API_KEY / NOTIFY_EMAIL / NOTIFY_FROM not set):", subject); return false; }
  try {
    const ac = new AbortController(), t = setTimeout(() => ac.abort(), 8000);
    const r = await fetch(RESEND_URL, { method: "POST", signal: ac.signal, headers: { Authorization: `Bearer ${RESEND_KEY}`, "Content-Type": "application/json" },
      body: JSON.stringify({ from: NOTIFY_FROM, to: NOTIFY_EMAIL.split(",").map((s) => s.trim()).filter(Boolean), subject,
        text: lines.join("\n"), html: `<div style="font-family:Arial,sans-serif;font-size:15px;color:#1D2B33">${lines.map((l) => `<p style="margin:0 0 8px">${escH(l)}</p>`).join("")}</div>` }) });
    clearTimeout(t);
    if (!r.ok) { console.log("rg-admin: e-mail notice failed", r.status, (await r.text()).slice(0, 300)); return false; }
    return true;
  } catch (e) { console.log("rg-admin: e-mail notice failed", e instanceof Error ? e.message : String(e)); return false; }
}
// Rev 1.12: tell a waiting tablet whether an Admin's Authenticator code can approve it
async function withTotp(r: any) {
  if (r && r.ok !== false && r.status !== "approved") r.totp = (await rpc("rg_totp_available", {})) === true;
  return r;
}
async function connAction(action: string, body: any, req: Request) {
  const user = await callerUser(req), hash = await deviceHash(req), email = user.email || null;
  const base = { p_uid: user.id, p_hash: hash };
  if (action === "conn_request") {
    const r = await rpc("rg_conn_request", { ...base, p_tablet: String(body.tablet || "").slice(0, 80), p_ip: clientIp(req), p_ua: req.headers.get("user-agent") || "", p_email: email });
    if (r?.ok && r.created) {
      const who = `${r.displayName} (username "${r.username}", ${r.role})`, when = chicago(r.at), tab = r.tablet || "unnamed tablet";
      if (r.bootstrap && r.bootstrapCode) {
        // first Admin tablet: no approved Admin tablet exists yet, so the code goes to the owner's e-mail (never to the tablet)
        r.emailed = await notifyOwner(`QC Forms: code for the first Admin tablet – ${tab}`, [
          `${who} asked to connect the tablet "${tab}" to the company cloud on ${when}${r.ip ? ` from IP ${r.ip}` : ""}.`,
          "No approved Admin tablet exists yet, so the approval code is sent here instead of being issued in the app.",
          `Code: ${r.bootstrapCode}  (works once, for 10 minutes, only on that tablet)`,
          "If you did not ask for this, do nothing: the code expires and the tablet stays blocked. You can ban it once you are connected."]);
      } else {
        r.emailed = await notifyOwner(`QC Forms: connection request from ${r.displayName} – ${tab}`, [
          `${who} asked to connect the tablet "${tab}" to the company cloud on ${when}${r.ip ? ` from IP ${r.ip}` : ""}.`,
          "The tablet gets no company data until you approve it.",
          `To approve: open the QC Forms app on your approved tablet › Admin › Connection requests › Issue code, then text or e-mail that code to ${r.displayName}. You can also Deny or Ban it there.`,
          APP_URL]);
      }
    }
    return connOut(await withTotp(r));
  }
  if (action === "conn_status") return connOut(await withTotp(await rpc("rg_conn_status", { ...base, p_email: email })));
  if (action === "conn_verify") return connOut(await rpc("rg_conn_verify", { ...base, p_code: String(body.code || "").slice(0, 20), p_email: email }));
  if (action === "conn_cancel") return connOut(await rpc("rg_conn_cancel", base));
  const ab = { ...base, p_email: email };
  if (action === "conn_list") return connOut(await rpc("rg_admin_list", ab));
  if (action === "conn_summary") return connOut(await rpc("rg_admin_summary", ab));
  if (action === "conn_issue") return connOut(await rpc("rg_admin_issue", { ...ab, p_request: body.requestId }));
  if (action === "conn_deny") return connOut(await rpc("rg_admin_deny", { ...ab, p_request: body.requestId }));
  if (action === "conn_ban") return connOut(await rpc("rg_admin_ban", { ...ab, p_kind: body.kind || null, p_value: body.value ?? null, p_reason: body.reason || null, p_request: body.requestId || null }));
  if (action === "conn_unban") return connOut(await rpc("rg_admin_unban", { ...ab, p_ban: body.banId }));
  if (action === "conn_totp_status") return connOut(await rpc("rg_totp_admin_status", ab));
  if (action === "conn_totp_begin") return connOut(await rpc("rg_totp_admin_begin", ab));
  if (action === "conn_totp_confirm") return connOut(await rpc("rg_totp_admin_confirm", { ...ab, p_code: String(body.code || "").slice(0, 20) }));
  if (action === "conn_totp_reset") return connOut(await rpc("rg_totp_admin_reset", { ...ab, p_member: body.memberId ? String(body.memberId) : null }));
  if (action === "conn_revoke") return connOut(await rpc("rg_admin_revoke", { ...ab, p_device: body.deviceId }));
  throw new Fail("unknown action");
}
// every other signed-in action needs an approved tablet too (otherwise a username + PIN alone could manage users)
async function requireApprovedDevice(req: Request, me: any) {
  const hash = await deviceHash(req);
  const ok = await rpc("rg_device_ok_for", { p_uid: me.auth_user_id, p_hash: hash, p_email: null });
  if (ok !== true) throw new Fail("This tablet is not approved for the company cloud yet. Connect it again and enter the code from your administrator.", 403);
}

async function setAuthAccount(member: any, password?: string) {
  // create or update the Supabase Auth account that belongs to a member
  const attrs: any = { app_metadata: { rg_member: member.id, role: member.role, card_role: member.card_role ?? "editor", changegear_role: member.changegear_role ?? "viewer" }, ban_duration: member.disabled ? "876000h" : "none" };
  if (password) attrs.password = cloudPw(password);
  if (member.auth_user_id) {
    const { error } = await admin.auth.admin.updateUserById(member.auth_user_id, { ...attrs, email: emailFor(member.username), email_confirm: true });
    if (error) throw new Fail(error.message, 500); return member.auth_user_id;
  }
  if (!password) return null;
  const { data, error } = await admin.auth.admin.createUser({ email: emailFor(member.username), email_confirm: true, ...attrs });
  if (error) throw new Fail(error.message, 500);
  return data.user.id;
}
async function upsertMember(row: any, password?: string) {
  const { data: existing } = await admin.from("members").select("*").eq("id", row.id).maybeSingle();
  const { data: clash } = await admin.from("members").select("id").eq("username", row.username).maybeSingle();
  if (clash && clash.id !== row.id) throw new Fail(`The username "${row.username}" is already used by another account.`, 409);
  const merged = { ...(existing || {}), ...row };
  const authId = await setAuthAccount(merged, password);
  const { data, error } = await admin.from("members").upsert({ ...row, auth_user_id: authId ?? merged.auth_user_id ?? null }).select().single();
  if (error) throw new Fail(error.message, 500);
  return data;
}
const pub = (m: any) => ({ id: m.id, username: m.username, displayName: m.display_name, role: m.role, cardRole: m.card_role, cgRole: m.changegear_role, disabled: m.disabled, cloud: !!m.auth_user_id });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const body = await req.json().catch(() => ({}));
    const action = body.action;
    if (action === "status") return out({ ok: true, bootstrapped: (await memberCount()) > 0 });

    if (action === "bootstrap") {   // first Admin of a brand-new project; needs the one-time setup code
      if (!SETUP_CODE) throw new Fail("Setup code is not configured on the server (RG_SETUP_CODE).", 500);
      if (String(body.setupCode || "").trim() !== SETUP_CODE) throw new Fail("Wrong setup code.", 403);
      if ((await memberCount()) > 0) throw new Fail("This cloud already has an Admin. Sign in with that account instead.", 409);
      const u = cleanUser(body.user); if (u.role !== "admin") throw new Fail("the first account must be an Admin");
      if (!validSecret(body.password)) throw new Fail("invalid password/PIN");
      const secret = cleanSecret(body.user.secret); if (!secret || !(await verifySecret(secret, body.password))) throw new Fail("password does not match the account");
      const m = await upsertMember({ card_role: "admin", changegear_role: "admin", ...u, disabled: false, secret, created_by: "cloud bootstrap" }, body.password);
      const h = await deviceHash(req);   // Rev 1.11: the setup code proves this is the owner's first tablet, so it is approved right away
      if (h) await rpc("rg_bootstrap_device", { p_member: m.id, p_hash: h, p_tablet: String(body.tablet || "").slice(0, 80) });
      return out({ ok: true, member: pub(m) });
    }

    if (action === "activate") {    // a user imported from a tablet (hash only) signs in to the cloud for the first time
      const username = norm(body.username), password = String(body.password || "");
      const { data: m } = await admin.from("members").select("*").eq("username", username).maybeSingle();
      if (!m || m.disabled || !(await verifySecret(m.secret, password))) throw new Fail("Wrong username or password/PIN.", 403);
      if (m.auth_user_id) return out({ ok: true, already: true });
      const authId = await setAuthAccount(m, password);
      await admin.from("members").update({ auth_user_id: authId }).eq("id", m.id);
      return out({ ok: true, activated: true });
    }

    if (typeof action === "string" && action.startsWith("conn_")) return await connAction(action, body, req);

    const me = await callerMember(req);
    await requireApprovedDevice(req, me);
    if (action === "set_own_password") {
      if (!validSecret(body.password)) throw new Fail("invalid password/PIN");
      const secret = cleanSecret(body.secret); if (!secret || !(await verifySecret(secret, body.password))) throw new Fail("hash does not match");
      await setAuthAccount(me, body.password);
      await admin.from("members").update({ secret }).eq("id", me.id);
      return out({ ok: true });
    }
    if (me.role !== "admin") throw new Fail("Admin only", 403);

    if (action === "upsert_user") {   // create / edit / disable / reset password of one user
      const u = cleanUser(body.user), secret = cleanSecret(body.user.secret), password = body.password ? String(body.password) : undefined;
      if (password && (!validSecret(password) || !secret || !(await verifySecret(secret, password)))) throw new Fail("invalid password/PIN");
      const { data: others } = await admin.from("members").select("id, role, disabled");
      const adminsLeft = (others || []).filter((x: any) => x.role === "admin" && !x.disabled && x.id !== u.id).length;
      if ((u.role !== "admin" || u.disabled) && adminsLeft === 0) throw new Fail("This is the only active Admin.", 409);
      const row: any = { ...u }; if (secret) row.secret = secret;
      const { data: existing } = await admin.from("members").select("id").eq("id", u.id).maybeSingle();
      if (!existing) row.created_by = me.display_name;
      const m = await upsertMember(row, password);
      return out({ ok: true, member: pub(m) });
    }
    if (action === "import_users") {  // first sync of a tablet: local users become members (hash only; they activate on their first online sign-in)
      const res: any[] = [];
      for (const raw of (body.users || []).slice(0, 200)) {
        const u = cleanUser(raw), secret = cleanSecret(raw.secret);
        const { data: byName } = await admin.from("members").select("id").eq("username", u.username).maybeSingle();
        const { data: byId } = await admin.from("members").select("id").eq("id", u.id).maybeSingle();
        if (byName || byId) { res.push({ id: u.id, username: u.username, result: "exists" }); continue; }
        const { error } = await admin.from("members").insert({ ...u, secret, created_by: `import by ${me.display_name}` });
        res.push({ id: u.id, username: u.username, result: error ? error.message : "imported" });
      }
      return out({ ok: true, results: res });
    }
    throw new Fail("unknown action");
  } catch (e) {
    const status = e instanceof Fail ? e.status : 500;
    return out({ ok: false, error: e instanceof Error ? e.message : String(e) }, status);
  }
});
