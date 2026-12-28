// Lets an admin add someone on the editor's Users tab without opening Supabase.
//
// What it does, in order:
//   1. Checks the caller is signed in as an admin (the same check the database uses).
//   2. Adds the email to the editors list (the allow-list), unless it is already there.
//   3. Creates their login and emails them a link to choose a password (Supabase's own "Invite user" email).
//      If they already have a login (for example they signed in with Google before), it emails a "set a new password" link instead.
//
// "action": "add" (the default) does 2 and 3. "action": "resend" does only 3, for someone already on the list, so an admin can send the email again.
//
// This is ONE self-contained file: paste it in as index.ts and nothing else is needed.
//
// Deploy with "Verify JWT" switched OFF. The function checks the caller itself, the same way the other functions do.
//
// Secrets (Edge Functions > Secrets):
//   ALLOWED_ORIGIN   the website address, for example https://www.ynepf.co.uk (the same one the other functions use)
//   SITE_URL         optional, the website address. Links in the emails may only point here. Defaults to https://www.ynepf.co.uk
// SUPABASE_URL, SUPABASE_ANON_KEY and SUPABASE_SERVICE_ROLE_KEY are provided by Supabase itself.
//
// One more setting, in Supabase: Authentication > URL Configuration > Redirect URLs must include the editor address
// (https://www.ynepf.co.uk/admin/ and https://www.ynepf.co.uk/admin), or the emailed links will not bring people back to it.

export const ROLES = ["admin", "entries", "editor", "contributor"];

export interface InviteRequest { action: "add" | "resend"; email: string; display_name: string; role: string; redirect_to: string }

// Checks the request body. Returns the cleaned request, or { error } with a short code the editor turns into words.
export function parseInvite(body: Record<string, unknown>, site: string): InviteRequest | { error: string } {
  const email = String(body.email ?? "").trim().toLowerCase();
  if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email) || email.length > 254) return { error: "invalid_email" };
  const action = body.action === "resend" ? "resend" : "add";
  const role = String(body.role ?? "editor");
  if (action === "add" && !ROLES.includes(role)) return { error: "invalid_role" };
  const display_name = String(body.display_name ?? "").replace(/\s+/g, " ").trim().slice(0, 120);
  return { action, email, display_name, role, redirect_to: safeRedirect(String(body.redirect_to ?? ""), site) };
}

// Links in the emails may only come back to our own website, so the function cannot be used to send people anywhere else.
export function safeRedirect(wanted: string, site: string): string {
  const base = site.replace(/\/+$/, "");
  try {
    const u = new URL(wanted), s = new URL(base);
    if (u.origin === s.origin && /^\/admin\/?$/.test(u.pathname)) return u.origin + u.pathname;
  } catch { /* fall through */ }
  return base + "/admin/";
}

type Env = { get(key: string): string | undefined };

export async function handle(req: Request, env: Env, fetchImpl: typeof fetch = fetch): Promise<Response> {
  const origin = env.get("ALLOWED_ORIGIN") ?? "*";
  const cors = {
    "access-control-allow-origin": origin,
    "access-control-allow-headers": "content-type, apikey, authorization",
    "access-control-allow-methods": "POST, OPTIONS",
    "vary": "origin",
  };
  const reply = (status: number, body: Record<string, unknown>) =>
    new Response(JSON.stringify(body), { status, headers: { ...cors, "content-type": "application/json" } });

  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: cors });
  if (req.method !== "POST") return reply(405, { error: "method_not_allowed" });
  if (origin !== "*" && req.headers.get("origin") && req.headers.get("origin") !== origin) return reply(403, { error: "forbidden" });

  const url = (env.get("SUPABASE_URL") ?? "").replace(/\/+$/, ""), anon = env.get("SUPABASE_ANON_KEY") ?? "", service = env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  if (!url || !anon || !service) { console.error("Supabase settings are missing"); return reply(500, { error: "not_configured" }); }
  const site = env.get("SITE_URL") || "https://www.ynepf.co.uk";

  // 1. Is the caller an admin? Ask the database as them, so it is the same rule as everywhere else.
  const token = (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "");
  if (!token || token === anon) return reply(401, { error: "not_admin" });
  const who = await fetchImpl(`${url}/rest/v1/rpc/is_admin`, { method: "POST", headers: { apikey: anon, authorization: `Bearer ${token}`, "content-type": "application/json" }, body: "{}" });
  if (!who.ok || (await who.json().catch(() => false)) !== true) return reply(403, { error: "not_admin" });
  const me = await fetchImpl(`${url}/auth/v1/user`, { headers: { apikey: anon, authorization: `Bearer ${token}` } });
  const caller = me.ok ? String(((await me.json().catch(() => ({}))) as { email?: string }).email ?? "") : "";

  let body: Record<string, unknown>;
  try { body = await req.json(); } catch { return reply(400, { error: "bad_request" }); }
  const r = parseInvite(body, site);
  if ("error" in r) return reply(400, { error: r.error });

  const svc = { apikey: service, authorization: `Bearer ${service}`, "content-type": "application/json" };

  // 2. The allow-list.
  if (r.action === "add") {
    const ins = await fetchImpl(`${url}/rest/v1/editors`, {
      method: "POST", headers: { ...svc, prefer: "return=minimal" },
      body: JSON.stringify({ email: r.email, display_name: r.display_name, role: r.role, added_by: caller }),
    });
    if (ins.status === 409) return reply(409, { error: "exists" });
    if (!ins.ok) { console.error("editors insert failed", ins.status, await ins.text()); return reply(502, { error: "save_failed" }); }
  } else {
    const have = await fetchImpl(`${url}/rest/v1/editors?select=id&email=eq.${encodeURIComponent(r.email)}`, { headers: svc });
    const rows = have.ok ? await have.json().catch(() => []) : [];
    if (!Array.isArray(rows) || !rows.length) return reply(404, { error: "not_listed" });
  }

  // 3. Their login and the email. A new person is invited; someone who already has a login is sent a "set a new password" link.
  const to = encodeURIComponent(r.redirect_to);
  const inv = await fetchImpl(`${url}/auth/v1/invite?redirect_to=${to}`, { method: "POST", headers: svc, body: JSON.stringify({ email: r.email, data: { display_name: r.display_name } }) });
  if (inv.ok) return reply(200, { ok: true, status: "invited", added: r.action === "add" });
  const why = await inv.json().catch(() => ({})) as { error_code?: string; code?: string | number; msg?: string; message?: string };
  const code = String(why.error_code ?? why.code ?? ""), msg = String(why.msg ?? why.message ?? "");
  if (code === "email_exists" || /already (been )?registered/i.test(msg)) {
    const rec = await fetchImpl(`${url}/auth/v1/recover?redirect_to=${to}`, { method: "POST", headers: { apikey: anon, "content-type": "application/json" }, body: JSON.stringify({ email: r.email }) });
    if (rec.ok) return reply(200, { ok: true, status: "reset_sent", added: r.action === "add" });
    const rwhy = await rec.json().catch(() => ({})) as { error_code?: string };
    if (rec.status === 429 || rwhy.error_code === "over_email_send_rate_limit") return reply(429, { error: "rate_limited", added: r.action === "add" });
    console.error("recover failed", rec.status, JSON.stringify(rwhy));
    return reply(502, { error: "email_failed", added: r.action === "add" });
  }
  if (inv.status === 429 || code === "over_email_send_rate_limit") return reply(429, { error: "rate_limited", added: r.action === "add" });
  console.error("invite failed", inv.status, code, msg);
  return reply(502, { error: "email_failed", added: r.action === "add" });
}

if (typeof Deno !== "undefined") Deno.serve((req: Request) => handle(req, Deno.env, fetch));
