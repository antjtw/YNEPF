// Tests for the invite-editor function.  node --experimental-strip-types docs/entry-system/invite-editor.test.mjs
import assert from "node:assert";
const ie = await import("../../supabase/functions/invite-editor/index.ts");

const ENV = { SUPABASE_URL: "https://x.supabase.co", SUPABASE_ANON_KEY: "anon-key", SUPABASE_SERVICE_ROLE_KEY: "service-key", ALLOWED_ORIGIN: "https://www.ynepf.co.uk" };
const env = (o = {}) => ({ get: (k) => ({ ...ENV, ...o })[k] });
const json = (status, body) => new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });

// a pretend Supabase: records every call and answers by what is asked
function fake(o = {}) {
  const calls = [];
  const f = async (url, init = {}) => {
    const u = String(url), method = init.method || "GET", body = init.body ? JSON.parse(init.body) : null; calls.push({ url: u, method, body, headers: init.headers || {} });
    if (u.endsWith("/rest/v1/rpc/is_admin")) return json(200, o.admin ?? true);
    if (u.endsWith("/auth/v1/user")) return json(200, { email: "boss@ynepf.co.uk" });
    if (u.endsWith("/rest/v1/editors") && method === "POST") return o.insert ? o.insert() : new Response(null, { status: 201 });
    if (u.includes("/rest/v1/editors?select=id")) return json(200, o.listed === false ? [] : [{ id: "e1" }]);
    if (u.includes("/auth/v1/invite")) return o.invite ? o.invite() : json(200, { id: "u1" });
    if (u.includes("/auth/v1/recover")) return o.recover ? o.recover() : json(200, {});
    throw new Error("unexpected call " + method + " " + u);
  };
  return { f, calls, of: (re) => calls.filter((c) => re.test(c.url)) };
}
const post = (body, o = {}) => new Request("https://x.supabase.co/functions/v1/invite-editor", { method: "POST", headers: { origin: "https://www.ynepf.co.uk", authorization: o.auth ?? "Bearer user-jwt", "content-type": "application/json" }, body: JSON.stringify(body) });
const run = async (body, o = {}, e = {}) => { const s = fake(o); const res = await ie.handle(post(body, o), env(e), s.f); return { res, s, body: await res.json().catch(() => null) }; };

// ---- the pure helpers
assert.strictEqual(ie.safeRedirect("https://www.ynepf.co.uk/admin/", "https://www.ynepf.co.uk"), "https://www.ynepf.co.uk/admin/");
assert.strictEqual(ie.safeRedirect("https://www.ynepf.co.uk/admin", "https://www.ynepf.co.uk"), "https://www.ynepf.co.uk/admin");
assert.strictEqual(ie.safeRedirect("https://evil.example/admin/", "https://www.ynepf.co.uk"), "https://www.ynepf.co.uk/admin/", "another website is replaced");
assert.strictEqual(ie.safeRedirect("https://www.ynepf.co.uk/other", "https://www.ynepf.co.uk"), "https://www.ynepf.co.uk/admin/", "so is another page of ours");
assert.strictEqual(ie.safeRedirect("javascript:alert(1)", "https://www.ynepf.co.uk/"), "https://www.ynepf.co.uk/admin/");
assert.strictEqual(ie.safeRedirect("", "https://www.ynepf.co.uk/"), "https://www.ynepf.co.uk/admin/", "blank gets the editor address");
assert.deepStrictEqual(ie.parseInvite({ email: " New@X.com ", role: "editor", display_name: "  Sam   Jones " }, "https://s"), { action: "add", email: "new@x.com", display_name: "Sam Jones", role: "editor", redirect_to: "https://s/admin/" });
assert.strictEqual(ie.parseInvite({ email: "nope", role: "editor" }, "https://s").error, "invalid_email");
assert.strictEqual(ie.parseInvite({ email: "a@b.co", role: "owner" }, "https://s").error, "invalid_role");
assert.strictEqual(ie.parseInvite({ email: "a@b.co", action: "resend" }, "https://s").action, "resend", "resend needs no role");

// ---- the function
let t = await run({ email: "a@b.co", role: "editor" }, { admin: false });
assert.strictEqual(t.res.status, 403); assert.strictEqual(t.body.error, "not_admin");
assert.strictEqual(t.s.of(/editors$/).length + t.s.of(/invite/).length + t.s.of(/recover/).length, 0, "a non-admin changes nothing and sends nothing");
t = await run({ email: "a@b.co", role: "admin" }, { auth: "Bearer anon-key" }); assert.strictEqual(t.res.status, 401, "the public key is not a signed-in admin");
t = await run({ email: "a@b.co", role: "admin" }, { auth: "" }); assert.strictEqual(t.res.status, 401, "no token");

t = await run({ email: "New.Person@Example.com", display_name: "New Person", role: "entries", redirect_to: "https://www.ynepf.co.uk/admin/" });
assert.strictEqual(t.res.status, 200); assert.deepStrictEqual(t.body, { ok: true, status: "invited", added: true });
const ins = t.s.of(/rest\/v1\/editors$/)[0]; assert.deepStrictEqual(ins.body, { email: "new.person@example.com", display_name: "New Person", role: "entries", added_by: "boss@ynepf.co.uk" }, "added with the caller's name, email in lower case");
assert.strictEqual(ins.headers.apikey, "service-key", "the allow-list is written with the service key");
const inv = t.s.of(/auth\/v1\/invite/)[0]; assert(inv.url.endsWith("redirect_to=" + encodeURIComponent("https://www.ynepf.co.uk/admin/")), inv.url);
assert.strictEqual(inv.headers.apikey, "service-key"); assert.deepStrictEqual(inv.body, { email: "new.person@example.com", data: { display_name: "New Person" } });

t = await run({ email: "a@b.co", role: "editor", redirect_to: "https://evil.example/admin/" });
assert(t.s.of(/auth\/v1\/invite/)[0].url.includes(encodeURIComponent("https://www.ynepf.co.uk/admin/")) && !t.s.calls.some((c) => c.url.includes("evil")), "the link in the email cannot point at another website");

t = await run({ email: "a@b.co", role: "editor" }, { insert: () => new Response("{}", { status: 409 }) });
assert.strictEqual(t.res.status, 409); assert.strictEqual(t.body.error, "exists"); assert.strictEqual(t.s.of(/invite|recover/).length, 0, "already on the list: no email");

t = await run({ email: "old@b.co", role: "editor" }, { invite: () => json(422, { error_code: "email_exists", msg: "A user with this email address has already been registered" }) });
assert.deepStrictEqual(t.body, { ok: true, status: "reset_sent", added: true }, "someone with a login gets a set-a-password link");
const rec = t.s.of(/auth\/v1\/recover/)[0]; assert.strictEqual(rec.headers.apikey, "anon-key"); assert(rec.url.includes("redirect_to=")); assert.deepStrictEqual(rec.body, { email: "old@b.co" });

t = await run({ email: "a@b.co", role: "editor" }, { invite: () => json(429, { error_code: "over_email_send_rate_limit" }) });
assert.strictEqual(t.res.status, 429); assert.deepStrictEqual([t.body.error, t.body.added], ["rate_limited", true], "added to the list, but the email hit the sending limit");
t = await run({ email: "a@b.co", role: "editor" }, { invite: () => json(500, { msg: "smtp down" }) });
assert.strictEqual(t.res.status, 502); assert.deepStrictEqual([t.body.error, t.body.added], ["email_failed", true]);

// send again
t = await run({ action: "resend", email: "a@b.co" });
assert.deepStrictEqual(t.body, { ok: true, status: "invited", added: false }); assert.strictEqual(t.s.of(/rest\/v1\/editors$/).length, 0, "sending again does not add anyone");
t = await run({ action: "resend", email: "ghost@b.co" }, { listed: false });
assert.strictEqual(t.res.status, 404); assert.strictEqual(t.body.error, "not_listed"); assert.strictEqual(t.s.of(/invite|recover/).length, 0, "no email to someone who is not on the list");

// bad input, wrong origin, missing settings
t = await run({ email: "nope", role: "editor" }); assert.strictEqual(t.res.status, 400); assert.strictEqual(t.body.error, "invalid_email");
t = await run({ email: "a@b.co", role: "boss" }); assert.strictEqual(t.body.error, "invalid_role");
const wrong = await ie.handle(new Request("https://x/f", { method: "POST", headers: { origin: "https://evil.example", authorization: "Bearer j" }, body: "{}" }), env(), fake().f);
assert.strictEqual(wrong.status, 403, "another website cannot call it");
const pre = await ie.handle(new Request("https://x/f", { method: "OPTIONS" }), env(), fake().f); assert.strictEqual(pre.status, 204);
const get = await ie.handle(new Request("https://x/f", { method: "GET" }), env(), fake().f); assert.strictEqual(get.status, 405);
t = await run({ email: "a@b.co", role: "editor" }, {}, { SUPABASE_SERVICE_ROLE_KEY: "" }); assert.strictEqual(t.res.status, 500); assert.strictEqual(t.body.error, "not_configured");
console.log("invite-editor tests passed");
