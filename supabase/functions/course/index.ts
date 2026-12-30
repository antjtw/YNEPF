// Paid course registrations (the referees course and exam): the private page, the payment, the invitation emails and refunds.
//
// What it does (the "action" in the request):
//   info          the private registration page asks for the course details. Needs the secret key from the private link.
//   register      someone submits the form: the rules are checked in the database, then a Stripe payment page is made. Returns its address.
//   send_invites  an admin or the entries team pastes email addresses; each person is sent their own invitation with the private link.
//   refund        the entries team refunds one registration through Stripe, from the editor.
// The "Stripe says it is paid" side is in the stripe-webhook function.
//
// This is ONE self-contained file: paste it in as index.ts and nothing else is needed.
// Deploy with "Verify JWT" switched OFF. The visitor actions are open to anyone who has the private link; the admin actions check the caller's login.
//
// Secrets (Edge Functions > Secrets), the same as the other functions: STRIPE_SECRET_KEY, RESEND_API_KEY, MAIL_FROM, NOTIFY_TO, SITE_URL, ALLOWED_ORIGIN.
// Supabase fills in SUPABASE_URL, SUPABASE_ANON_KEY and SUPABASE_SERVICE_ROLE_KEY by itself.

export const STRIPE_VERSION = "2024-06-20";

// ==== email template: copied from supabase/email/template.ts by scripts/sync-email-template.mjs. Do not edit between these markers. ====
export const BRAND = {
  navy: "#152C41", navyTint: "#E8EDF2", page: "#F6F8FA", iron: "#AA482C", ironDark: "#8B3C25", ironTint: "#F9EDE7",
  gold: "#D6B778", text: "#242525", muted: "#585A5B", line: "#C9D4E0", sageBg: "#E8F6EB", sageText: "#2C5238",
  name: "Yorkshire & North East Powerlifting Federation", short: "YNEPF",
};
const FONT = `-apple-system, BlinkMacSystemFont, 'Segoe UI', 'Helvetica Neue', Arial, sans-serif`;
const SITE_DEFAULT = "https://www.ynepf.co.uk";

export const esc = (s: unknown): string => String(s ?? "").replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
// Bold text inside a paragraph, and a link inside a paragraph. In the plain text version a link becomes "text (address)".
export const b = (t: unknown): string => `<strong style="color:${BRAND.navy};">${esc(t)}</strong>`;
export const a = (href: string, text: string): string => `<a class="lnk" href="${esc(href)}" target="_blank" style="color:${BRAND.navy};font-weight:600;text-decoration:underline;">${esc(text)}</a>`;

type Note = "info" | "warn" | "good";
export type Block =
  | ["h1", string] | ["h2", string]
  | ["p", string] | ["small", string]                       // html allowed: escape anything typed by a person
  | ["details", Array<[string, string] | null | false | undefined>] | ["details", Array<[string, string] | null | false | undefined>, "boldLast"]
  | ["button", string, string] | ["button", string, string, "fallback"] | ["button2", string, string]
  | ["code", string] | ["note", string, Note] | ["bullets", string[]] | ["quote", string]
  | ["qr", string, string];                                 // a QR code picture: its address (or cid: for one sent with the email) and a description
export interface EmailSpec {
  preheader?: string; blocks: Block[]; entriesEmail?: string; siteUrl?: string; why?: string; title?: string;
  noQuestions?: boolean;                                   // leave out the generic "Any questions?" line
  internal?: boolean;                                      // a note for the team: "Internal" tag, no sign-off
  tag?: string; headerNote?: string;                       // for an internal email: the gold tag (default "Internal") and the line under YNEPF (default "A note from the website for the entries team")
}

const small = (t: string) => `<p style="margin:0 0 12px;font-family:${FONT};font-size:14px;line-height:1.6;color:${BRAND.muted};">${t}</p>`;
const para = (t: string) => `<p style="margin:0 0 16px;font-family:${FONT};font-size:16px;line-height:1.6;color:${BRAND.text};">${t}</p>`;
const heading = (t: string) => `<h1 style="margin:0 0 16px;font-family:${FONT};font-size:24px;line-height:1.3;font-weight:700;color:${BRAND.navy};">${esc(t)}</h1>`;
const subheading = (t: string) => `<h2 style="margin:8px 0 12px;font-family:${FONT};font-size:18px;line-height:1.3;font-weight:700;color:${BRAND.navy};">${esc(t)}</h2>`;
const button = (label: string, href: string) => `<table role="presentation" cellpadding="0" cellspacing="0" border="0" style="margin:8px 0 24px;"><tr>
    <td align="center" bgcolor="${BRAND.iron}" style="border-radius:10px;background-color:${BRAND.iron};">
      <a href="${esc(href)}" target="_blank" style="display:inline-block;padding:14px 28px;font-family:${FONT};font-size:16px;line-height:1.2;font-weight:700;color:#FFFFFF;text-decoration:none;border-radius:10px;">${esc(label)}</a>
    </td></tr></table>`;
const buttonSecondary = (label: string, href: string) => `<table role="presentation" cellpadding="0" cellspacing="0" border="0" style="margin:0 0 24px;"><tr>
    <td align="center" style="border:2px solid ${BRAND.iron};border-radius:10px;">
      <a class="btn2" href="${esc(href)}" target="_blank" style="display:inline-block;padding:12px 26px;font-family:${FONT};font-size:16px;line-height:1.2;font-weight:700;color:${BRAND.ironDark};text-decoration:none;border-radius:10px;">${esc(label)}</a>
    </td></tr></table>`;
const qrBox = (src: string, alt: string) => `<table role="presentation" cellpadding="0" cellspacing="0" border="0" align="center" style="margin:8px auto 24px;"><tr>
    <td align="center" bgcolor="#FFFFFF" style="background-color:#FFFFFF;border:2px solid ${BRAND.line};border-radius:12px;padding:14px;">
      <img src="${esc(src)}" width="220" height="220" alt="${esc(alt)}" style="display:block;width:220px;height:220px;border:0;">
    </td></tr></table>`;
const linkFallback = (href: string) => small(`If the button does not work, copy this link into your browser:<br><a class="lnk" href="${esc(href)}" style="color:${BRAND.navy};word-break:break-all;">${esc(href)}</a>`);
const codeBox = (code: string) => `<table role="presentation" cellpadding="0" cellspacing="0" border="0" width="100%" style="margin:8px 0 24px;"><tr>
  <td class="bg-code" align="center" bgcolor="${BRAND.navyTint}" style="background-color:${BRAND.navyTint};border-radius:10px;padding:18px 16px;">
    <span class="t-code" style="font-family:'SFMono-Regular',Consolas,'Liberation Mono',Menlo,monospace;font-size:28px;line-height:1.2;font-weight:700;letter-spacing:4px;color:${BRAND.navy};">${esc(code)}</span>
  </td></tr></table>`;
function detailsTable(rows: Array<[string, string] | null | false | undefined>, boldLast: boolean) {
  const list = rows.filter((r): r is [string, string] => !!r);
  const tr = list.map(([k, v], i) => {
    const last = i === list.length - 1, line = last ? "" : `border-bottom:1px solid ${BRAND.line};`;
    return `<tr><td valign="top" class="details-rule" style="padding:10px 12px 10px 0;${line}font-family:${FONT};font-size:14px;line-height:1.5;color:${BRAND.muted};width:38%;">${esc(k)}</td>
      <td valign="top" class="details-rule" style="padding:10px 0;${line}font-family:${FONT};font-size:15px;line-height:1.5;color:${BRAND.text};${boldLast && last ? "font-weight:700;" : ""}">${esc(v)}</td></tr>`;
  }).join("");
  return `<table role="presentation" cellpadding="0" cellspacing="0" border="0" width="100%" style="margin:0 0 24px;">${tr}</table>`;
}
function noteBox(html: string, kind: Note) {
  const c = kind === "good" ? [BRAND.sageBg, "#4C8F62", BRAND.sageText] : kind === "warn" ? [BRAND.ironTint, BRAND.iron, "#5A2514"] : [BRAND.navyTint, BRAND.navy, BRAND.navy];
  return `<table role="presentation" cellpadding="0" cellspacing="0" border="0" width="100%" style="margin:0 0 24px;"><tr>
    <td class="note-${kind}" bgcolor="${c[0]}" style="background-color:${c[0]};border-left:4px solid ${c[1]};border-radius:6px;padding:14px 16px;font-family:${FONT};font-size:15px;line-height:1.55;color:${c[2]};">${html}</td></tr></table>`;
}
const quoteBox = (t: string) => `<table role="presentation" cellpadding="0" cellspacing="0" border="0" width="100%" style="margin:0 0 24px;"><tr>
  <td class="bg-code" bgcolor="${BRAND.page}" style="background-color:${BRAND.page};border-left:4px solid ${BRAND.line};border-radius:6px;padding:14px 16px;font-family:${FONT};font-size:16px;line-height:1.6;color:${BRAND.text};white-space:pre-wrap;">${esc(t)}</td></tr></table>`;
const bulletList = (items: string[]) => `<ul style="margin:0 0 16px;padding:0 0 0 20px;font-family:${FONT};font-size:16px;line-height:1.6;color:${BRAND.text};">${items.map((i) => `<li style="margin:0 0 6px;">${esc(i)}</li>`).join("")}</ul>`;

// "<a href>text</a>" -> "text (address)", other tags removed. For the plain text version.
const plain = (h: string): string => String(h).replace(/<br\s*\/?>/gi, "\n")
  .replace(/<a [^>]*href="([^"]+)"[^>]*>([^<]*)<\/a>/gi, (_m, u: string, t: string) => (u.startsWith("mailto:") ? t : t && t !== u ? `${t} (${u})` : u))
  .replace(/<[^>]+>/g, "").replace(/&nbsp;/g, " ").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"').replace(/&amp;/g, "&");

function layout(o: { title?: string; preheader?: string; body: string; entriesEmail?: string; siteUrl: string; why?: string; noQuestions?: boolean; internal?: boolean; tag?: string; headerNote?: string }): string {
  const site = o.siteUrl;
  return `<!DOCTYPE html>
<html lang="en-GB" xmlns="http://www.w3.org/1999/xhtml">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="x-apple-disable-message-reformatting">
<meta name="color-scheme" content="light dark">
<meta name="supported-color-schemes" content="light dark">
<title>${esc(o.title || BRAND.short)}</title>
<style>
  body { margin:0; padding:0; -webkit-text-size-adjust:100%; -ms-text-size-adjust:100%; }
  table { border-collapse:collapse; }
  img { border:0; line-height:100%; outline:none; text-decoration:none; -ms-interpolation-mode:bicubic; }
  @media only screen and (max-width:620px) {
    .wrap { width:100% !important; }
    .pad { padding-left:20px !important; padding-right:20px !important; }
  }
  @media (prefers-color-scheme: dark) {
    .bg-page { background-color:#0E1A26 !important; }
    .bg-card { background-color:#16283A !important; }
    .t-body, .t-body p, .t-body li, .t-body td { color:#E6ECF2 !important; }
    .t-body h1, .t-body strong { color:#FFFFFF !important; }
    .t-muted, .t-muted a { color:#AAB7C4 !important; }
    .lnk { color:#9CC3EA !important; }
    .btn2 { color:#F2B9A3 !important; }
    .bg-code { background-color:#0E1A26 !important; }
    .t-code { color:#FFFFFF !important; }
    .note-info { background-color:#1F3A52 !important; color:#E6ECF2 !important; border-left-color:#9CC3EA !important; }
    .note-warn { background-color:#3A2218 !important; color:#F6DDD2 !important; border-left-color:#D9825F !important; }
    .note-good { background-color:#1D3A28 !important; color:#D7F0DE !important; border-left-color:#6BBF86 !important; }
    .note-info b, .note-warn b, .note-good b { color:#FFFFFF !important; }
    .details-rule { border-bottom-color:#2B4157 !important; }
  }
</style>
</head>
<body class="bg-page" style="margin:0;padding:0;background-color:${BRAND.page};">
<div style="display:none;max-height:0;overflow:hidden;opacity:0;color:transparent;mso-hide:all;">${esc(o.preheader || "")}${"&nbsp;&zwnj;".repeat(40)}</div>
<table role="presentation" class="bg-page" width="100%" cellpadding="0" cellspacing="0" border="0" style="background-color:${BRAND.page};">
<tr><td align="center" style="padding:24px 12px 32px;">
  <table role="presentation" class="wrap" width="600" cellpadding="0" cellspacing="0" border="0" style="width:600px;max-width:600px;">
    <tr><td bgcolor="${BRAND.navy}" style="background-color:${BRAND.navy};border-radius:14px 14px 0 0;border-bottom:4px solid ${BRAND.gold};padding:22px 32px;" class="pad">
      <table role="presentation" cellpadding="0" cellspacing="0" border="0"><tr>
        <td valign="middle" style="padding-right:14px;"><img src="${esc(site)}/assets/img/email-logo.png" width="44" height="44" alt="" style="display:block;width:44px;height:44px;"></td>
        <td valign="middle" style="font-family:${FONT};color:#FFFFFF;"><div style="font-size:18px;line-height:1.2;font-weight:700;color:#FFFFFF;">YNEPF${o.internal ? ` <span style="display:inline-block;margin-left:8px;padding:2px 8px;border-radius:999px;background-color:#D6B778;color:#07121A;font-size:11px;font-weight:700;letter-spacing:.04em;text-transform:uppercase;vertical-align:2px;">${esc(o.tag || "Internal")}</span>` : ""}</div>
          <div style="font-size:12px;line-height:1.4;color:#C9D4E0;">${o.internal ? esc(o.headerNote || "A note from the website for the entries team") : esc(BRAND.name)}</div></td>
      </tr></table>
    </td></tr>
    <tr><td class="bg-card pad t-body" bgcolor="#FFFFFF" style="background-color:#FFFFFF;padding:32px 32px 12px;">
      ${o.body}
    </td></tr>
    <tr><td class="bg-card pad t-body" bgcolor="#FFFFFF" style="background-color:#FFFFFF;padding:${o.internal ? "0 32px 8px" : "0 32px 32px"};border-radius:0 0 14px 14px;">
      ${o.internal || o.noQuestions ? "" : para("Any questions? Just reply to this email" + (o.entriesEmail ? ` or write to <a class="lnk" href="mailto:${esc(o.entriesEmail)}" style="color:${BRAND.navy};font-weight:600;">${esc(o.entriesEmail)}</a>` : "") + ".")}
      ${o.internal ? "" : `<p style="margin:0;font-family:${FONT};font-size:16px;line-height:1.6;color:${BRAND.text};">Thanks,<br><strong style="color:${BRAND.navy};">The YNEPF team</strong></p>`}
    </td></tr>
    <tr><td class="pad" style="padding:20px 32px 0;font-family:${FONT};font-size:12px;line-height:1.6;color:${BRAND.muted};text-align:center;">
      <span class="t-muted" style="color:${BRAND.muted};">${esc(o.why || (o.internal ? "An automatic note from the YNEPF website, sent to the competitions inbox." : "You are getting this email because of something you did on our website."))}<br>
      ${esc(BRAND.name)} &middot; <a href="${esc(site)}" style="color:${BRAND.muted};">www.ynepf.co.uk</a>${o.internal ? "" : ` &middot; <a href="${esc(site)}/privacy" style="color:${BRAND.muted};">Privacy</a>`}</span>
    </td></tr>
  </table>
</td></tr></table>
</body></html>`;
}

export function renderEmail(e: EmailSpec): { html: string; text: string } {
  const html: string[] = [], text: string[] = [];
  for (const k of e.blocks) {
    const t = k[0];
    if (t === "h1") { html.push(heading(k[1])); text.push(k[1], ""); }
    else if (t === "h2") { html.push(subheading(k[1])); text.push(k[1].toUpperCase(), ""); }
    else if (t === "p") { html.push(para(k[1])); text.push(plain(k[1]), ""); }
    else if (t === "small") { html.push(small(k[1])); text.push(plain(k[1]), ""); }
    else if (t === "details") { html.push(detailsTable(k[1], k[2] === "boldLast")); text.push(...k[1].filter((r): r is [string, string] => !!r).map(([x, y]) => `${x}: ${y}`), ""); }
    else if (t === "button") { html.push(button(k[1], k[2])); if (k[3] === "fallback") html.push(linkFallback(k[2])); text.push(`${k[1]}: ${k[2]}`, ""); }
    else if (t === "button2") { html.push(buttonSecondary(k[1], k[2])); text.push(`${k[1]}: ${k[2].startsWith("mailto:") ? k[2].slice(7).split("?")[0] : k[2]}`, ""); }
    else if (t === "code") { html.push(codeBox(k[1])); text.push(`   ${k[1]}`, ""); }
    else if (t === "quote") { html.push(quoteBox(k[1])); text.push(`> ${String(k[1]).replace(/\n/g, "\n> ")}`, ""); }
    else if (t === "note") { html.push(noteBox(k[1], k[2])); text.push(plain(k[1]), ""); }
    else if (t === "bullets") { html.push(bulletList(k[1])); text.push(...k[1].map((x) => `- ${x}`), ""); }
    else if (t === "qr") { html.push(qrBox(k[1], k[2])); }
  }
  const siteUrl = (e.siteUrl || SITE_DEFAULT).replace(/\/$/, "");
  const body = html.join("\n");
  const out = layout({ title: e.title, preheader: e.preheader, body, entriesEmail: e.entriesEmail, siteUrl, why: e.why, noQuestions: e.noQuestions, internal: e.internal, tag: e.tag, headerNote: e.headerNote });
  const why = e.why || (e.internal ? "An automatic note from the YNEPF website, sent to the competitions inbox." : "");
  const tail = e.internal ? [why]
    : [...(e.noQuestions ? [] : [`Any questions? Just reply to this email${e.entriesEmail ? ` or write to ${e.entriesEmail}` : ""}.`, ""]), "Thanks,", "The YNEPF team", "", why, `${BRAND.name} - www.ynepf.co.uk`];
  return { html: out, text: [...text, ...tail].join("\n") };
}

// The reminder that goes in the confirmation, the entries-closed and the lifting order emails. The links are the IPF's own pages.
export const TECH_RULES_URL = "https://www.powerlifting.sport/rules/codes/info/technical-rules";
export const APPROVED_LIST_URL = "https://www.powerlifting.sport/rules/codes/info/approved-list";
export const RULES_AND_KIT: Block[] = [
  ["h2", "Before competition day"],
  ["p", `Please make sure you know the current ${a(TECH_RULES_URL, "IPF Technical Rules")}. It is up to you to have read and understood them before you lift.`],
  ["p", `Please also check that your kit is on the ${a(APPROVED_LIST_URL, "IPF approved list")}. Any kit that is not compliant will be rejected, and referees will not make exceptions, so check it now rather than at weigh-in.`],
  ["p", `Not sure about something? Email us at ${a("mailto:info@ynepf.co.uk", "info@ynepf.co.uk")} and we will help.`],
];
// ==== end of email template ====
// ==== course emails: copied from supabase/email/course-emails.ts by scripts/sync-email-template.mjs. Do not edit between these markers. ====
const cgbp = (pence: number): string => "£" + (pence % 100 === 0 ? String(pence / 100) : (pence / 100).toFixed(2));
// "2027-02-27" -> "27 February 2027"
const cDate = (d: string): string => /^\d{4}-\d{2}-\d{2}/.test(d) ? new Date(d.slice(0, 10) + "T12:00:00Z").toLocaleDateString("en-GB", { timeZone: "Europe/London", dateStyle: "long" }) : d;
// "10:00:00" -> "10am", "13:30:00" -> "1:30pm"; a start and an end -> "10am to 4pm"; nothing -> ""
const cClock = (t?: string | null): string => {
  const m = String(t ?? "").match(/^(\d{1,2}):(\d{2})/); if (!m) return "";
  const h = +m[1], mi = m[2]; if (h === 12 && mi === "00") return "noon"; if (h === 0 && mi === "00") return "midnight";
  return (h % 12 || 12) + (mi === "00" ? "" : ":" + mi) + (h >= 12 ? "pm" : "am");
};
export const courseTimes = (start?: string | null, end?: string | null): string => { const s = cClock(start), e = cClock(end); return s && e && s !== e ? `${s} to ${e}` : s; };
const IPF_RULES_URL = "https://www.powerlifting.sport/rules/codes/info/technical-rules";
const rulesLine = (): string => `The course is based on the latest ${a(IPF_RULES_URL, "IPF Technical Rules book")}, so get studying.`;
const ONLINE = "The exam is taken online. Please bring a laptop or a suitable tablet that can get on the internet and has a web browser. A phone will not be suitable.";
const ELIGIBILITY = "To sit the exam you need to be 18 or over on the day of the exam, and to have been a British Powerlifting member for the last two years without a break.";
type CourseInfo = { course: string; date: string; times?: string; venue?: string; address?: string; mapUrl?: string };
const where = (o: CourseInfo): string => [o.venue, o.address].filter(Boolean).join(", ");
const courseDetails = (o: CourseInfo, extra: Array<[string, string] | null> = []): Block => ["details", [["Date", cDate(o.date)], o.times ? ["Time", o.times] : null, where(o) ? ["Where", where(o)] : null, ...extra]];

// ---- to someone you have invited to sign up ---------------------------------------------------------------------------------------------
export function courseInviteEmail(o: CourseInfo & { feePence: number; link: string; note?: string; entriesEmail: string }): EmailSpec {
  return {
    entriesEmail: o.entriesEmail, why: "You are getting this email because you asked to sign up for a YNEPF course.",
    preheader: `Register and pay for the ${o.course} on ${cDate(o.date)}.`,
    blocks: [
      ["h1", `${o.course}: your place`],
      ["p", `Thank you for signing up to the ${b(o.course)}. Here is everything you need, and the link to secure your place.`],
      courseDetails(o, [["Course fee", cgbp(o.feePence)]]),
      ["p", rulesLine()],
      ["note", esc(ELIGIBILITY), "info"],
      ["note", esc(ONLINE), "warn"],
      ["button", `Register and pay ${cgbp(o.feePence)}`, o.link, "fallback"],
      ["p", `Once you have paid, we will email you a confirmation with a link to join the course WhatsApp group. Our technical officer, who runs the course, is in there and is happy to answer any questions ahead of time.`],
      ...(o.note ? [["p", esc(o.note)] as Block] : []),
      ["small", "This link is just for people we have invited. Please do not pass it on."],
    ],
  };
}

// ---- to the person who has paid ---------------------------------------------------------------------------------------------------------
export function courseConfirmationEmail(o: CourseInfo & { name: string; pence: number; receiptUrl?: string; whatsappUrl?: string; note?: string; entriesEmail: string }): EmailSpec {
  const first = String(o.name).trim().split(/\s+/)[0] || "there";
  return {
    entriesEmail: o.entriesEmail, why: "You are getting this email because you registered for a YNEPF course.",
    preheader: `You are booked on the ${o.course} on ${cDate(o.date)}. Your place is paid for.`,
    blocks: [
      ["h1", `You're booked, ${first}.`],
      ["p", `Your place on the ${b(o.course)} is confirmed and paid for. Thank you.`],
      courseDetails(o, [["Paid", cgbp(o.pence)]]),
      ["p", rulesLine()],
      ["note", esc(ONLINE), "warn"],
      ...(o.whatsappUrl ? [
        ["p", "<b>Join the course WhatsApp group.</b> Our technical officer, who runs the course, is in there and is happy to answer any questions before the day."] as Block,
        ["button", "Join the WhatsApp group", o.whatsappUrl, "fallback"] as Block,
      ] : []),
      ...(o.note ? [["p", esc(o.note)] as Block] : []),
      ...(o.receiptUrl ? [["small", `Your receipt: ${a(o.receiptUrl, "view or save it")}.`] as Block] : []),
      ["small", `Cannot make it any more? Email us at ${a(`mailto:${o.entriesEmail}?subject=${encodeURIComponent("The " + o.course)}`, o.entriesEmail)} and we will sort it out.`],
    ],
  };
}

// ---- to the team: someone has registered and paid ---------------------------------------------------------------------------------------
export function courseNotification(o: { name: string; email: string; bp: string; age: number; course: string; date: string; pence: number; places?: string; deskUrl?: string }): EmailSpec {
  return {
    internal: true, tag: "Course", headerNote: "A new registration through the website", preheader: `${o.name} has paid ${cgbp(o.pence)} for the ${o.course}.`,
    blocks: [
      ["h1", "Someone registered and paid"],
      ["p", `${b(o.name)} has paid ${b(cgbp(o.pence))} for the ${b(o.course)} on ${esc(cDate(o.date))}.`],
      ["details", [["Name", o.name], ["Email", o.email], ["Membership number", o.bp], ["Age on the day", String(o.age)], o.places ? ["Places", o.places] : null]],
      ["note", "<b>To check:</b> they said they have been a British Powerlifting member for two years without a break. Please check their membership number, then tick them off in the editor.", "warn"],
      ...(o.deskUrl ? [["button", "Open the registrations", o.deskUrl] as Block] : []),
    ],
  };
}

// ---- a refund ---------------------------------------------------------------------------------------------------------------------------
export function courseRefundEmail(o: { name: string; course: string; refundedPence: number; reason?: string; entriesEmail: string }): EmailSpec {
  const first = String(o.name).trim().split(/\s+/)[0] || "there";
  return {
    entriesEmail: o.entriesEmail, why: "You are getting this email because you registered for a YNEPF course.",
    preheader: `We have refunded ${cgbp(o.refundedPence)} for the ${o.course}.`,
    blocks: [
      ["h1", `Your payment has been refunded, ${first}.`],
      ["p", `We have refunded ${b(cgbp(o.refundedPence))} to the card you paid with, for your place on the ${b(o.course)}. It usually reaches your account within 5 to 10 working days.`],
      ...(o.reason ? [["details", [["Reason", o.reason]]] as Block] : []),
      ["p", "Your place on the course has been released. If this was a mistake, or you would like to come to a later course, just reply to this email."],
    ],
  };
}
export function courseRefundNotification(o: { by: string; name: string; email: string; course: string; refundedPence: number; reason?: string; deskUrl?: string }): EmailSpec {
  return {
    internal: true, tag: "Course", headerNote: "A refund for a course place", preheader: `${o.by} refunded ${cgbp(o.refundedPence)} to ${o.name}.`,
    blocks: [
      ["h1", "A course payment was refunded"],
      ["p", `${b(o.by)} refunded ${b(cgbp(o.refundedPence))} to ${esc(o.name)} for the ${b(o.course)}.`],
      ["details", [["Email", o.email], o.reason ? ["Reason", o.reason] : null]],
      ["small", "Stripe keeps its processing fee on a refund."],
      ...(o.deskUrl ? [["button", "Open the registrations", o.deskUrl] as Block] : []),
    ],
  };
}
// ==== end of course emails ====

const HOUR = 60 * 60 * 1000;
const tries: Record<string, number[]> = {};
// A few tries per address or visitor, per hour. Best effort: it lives only as long as the running instance.
export function allowTry(key: string, max: number, now = Date.now()): boolean {
  const list = (tries[key] ??= []).filter((t) => now - t < HOUR); tries[key] = list;
  if (list.length >= max) return false;
  list.push(now); return true;
}

// The pasted list of addresses -> the clean list, and the ones that are not addresses.
export function parseEmails(raw: unknown): { emails: string[]; bad: string[] } {
  const parts = (Array.isArray(raw) ? raw.map(String) : String(raw ?? "").split(/[\s,;]+/)).map((s) => s.trim().toLowerCase().replace(/^<|>$/g, "")).filter(Boolean);
  const seen = new Set<string>(), emails: string[] = [], bad: string[] = [];
  for (const p of parts) { if (seen.has(p)) continue; seen.add(p); (/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(p) && p.length <= 254 ? emails : bad).push(p); }
  return { emails, bad };
}

export function courseLink(site: string, slug: string, key: string): string { return `${site.replace(/\/+$/, "")}/course?c=${encodeURIComponent(slug)}&k=${encodeURIComponent(key)}`; }

type Env = { get(key: string): string | undefined };
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

export async function handle(req: Request, env: Env, fetchImpl: typeof fetch = fetch, pace = 550): Promise<Response> {
  const origin = env.get("ALLOWED_ORIGIN") ?? "*";
  const cors = { "access-control-allow-origin": origin, "access-control-allow-headers": "content-type, apikey, authorization", "access-control-allow-methods": "POST, OPTIONS", "vary": "origin" };
  const reply = (status: number, body: Record<string, unknown>) => new Response(JSON.stringify(body), { status, headers: { ...cors, "content-type": "application/json" } });
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: cors });
  if (req.method !== "POST") return reply(405, { error: "method_not_allowed" });
  if (origin !== "*" && req.headers.get("origin") && req.headers.get("origin") !== origin) return reply(403, { error: "forbidden" });

  const url = (env.get("SUPABASE_URL") ?? "").replace(/\/+$/, ""), anon = env.get("SUPABASE_ANON_KEY") ?? "", svc = env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  if (!url || !anon || !svc) { console.error("Supabase settings are missing"); return reply(500, { error: "not_configured" }); }
  const site = (env.get("SITE_URL") || "https://www.ynepf.co.uk").replace(/\/+$/, ""), copy = env.get("NOTIFY_TO") ?? "competitions@ynepf.co.uk";
  const H = { apikey: svc, authorization: `Bearer ${svc}`, "content-type": "application/json" };
  const rpc = async (fn: string, args: Record<string, unknown>) => (await fetchImpl(`${url}/rest/v1/rpc/${fn}`, { method: "POST", headers: H, body: JSON.stringify(args) })).json().catch(() => null);
  const send = async (to: string[], subject: string, spec: EmailSpec): Promise<boolean> => {
    const key = env.get("RESEND_API_KEY"); if (!key) { console.error("RESEND_API_KEY is not set"); return false; }
    const { html, text } = renderEmail({ ...spec, title: subject, siteUrl: site });
    const r = await fetchImpl("https://api.resend.com/emails", { method: "POST", headers: { authorization: `Bearer ${key}`, "content-type": "application/json" },
      body: JSON.stringify({ from: env.get("MAIL_FROM") ?? "YNEPF <onboarding@resend.dev>", to, subject, html, text, reply_to: copy }) });
    if (!r.ok) console.error("Resend failed", r.status, await r.text().catch(() => ""));
    return r.ok;
  };
  const stripe = (path: string, body: URLSearchParams, idem: string) => fetchImpl(`https://api.stripe.com/v1/${path}`, { method: "POST",
    headers: { authorization: `Bearer ${env.get("STRIPE_SECRET_KEY")}`, "stripe-version": STRIPE_VERSION, "content-type": "application/x-www-form-urlencoded", "idempotency-key": idem }, body: body.toString() });

  let body: Record<string, unknown>;
  try { body = await req.json(); } catch { return reply(400, { error: "bad_request" }); }
  const action = String(body.action ?? "");

  // ---- visitors with the private link --------------------------------------------------------------------------------------------------
  if (action === "info") {
    const r = await rpc("course_info", { p_slug: String(body.slug ?? ""), p_key: String(body.key ?? "") });
    if (!r || r.ok !== true) return reply(404, { ok: false, error: "not_found" });
    return reply(200, r);
  }
  if (action === "register") {
    const ip = (req.headers.get("x-forwarded-for") ?? "").split(",")[0].trim() || "unknown", email = String(body.email ?? "").trim().toLowerCase();
    if (!allowTry("ip:" + ip, 20) || !allowTry("em:" + email, 6)) return reply(429, { ok: false, error: "slow_down" });
    const slug = String(body.slug ?? ""), key = String(body.key ?? "");
    const r = await rpc("course_register", { p_slug: slug, p_key: key, p: { email, full_name: body.full_name, bp_number: body.bp_number, date_of_birth: body.date_of_birth, membership_declared: String(body.membership_declared === true) } });
    if (!r) return reply(502, { ok: false, error: "unavailable" });
    if (r.ok !== true) return reply(r.error === "not_found" ? 404 : 200, r);          // a rule said no: the page shows the words (200 so it is read as an answer, not a fault)
    const p = new URLSearchParams({
      mode: "payment", customer_email: r.email, "line_items[0][quantity]": "1", "line_items[0][price_data][currency]": "gbp", "line_items[0][price_data][unit_amount]": String(r.amount_pence),
      "line_items[0][price_data][product_data][name]": r.course, "metadata[course_registration_id]": r.id, "payment_intent_data[metadata][course_registration_id]": r.id,
      success_url: `${site}/course?c=${encodeURIComponent(slug)}&done=1`, cancel_url: courseLink(site, slug, key) + "&cancelled=1", expires_at: String(Math.floor(Date.now() / 1000) + 31 * 60),
    });
    const res = await stripe("checkout/sessions", p, `course-${r.id}`);
    const session = await res.json().catch(() => ({})) as { id?: string; url?: string };
    if (!res.ok || !session.id || !session.url) {
      console.error("Stripe could not make the payment page", res.status, JSON.stringify(session));
      await fetchImpl(`${url}/rest/v1/course_registrations?id=eq.${r.id}`, { method: "PATCH", headers: { ...H, prefer: "return=minimal" }, body: JSON.stringify({ status: "failed" }) });
      return reply(502, { ok: false, error: "payment_unavailable" });
    }
    await rpc("course_attach_session", { p_id: r.id, p_session: session.id });
    return reply(200, { ok: true, url: session.url });
  }

  // ---- the entries team: the login is checked, in the database, as that person ---------------------------------------------------------
  const token = (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "");
  if (!token || token === anon) return reply(401, { error: "not_allowed" });
  const who = await fetchImpl(`${url}/rest/v1/rpc/is_entries`, { method: "POST", headers: { apikey: anon, authorization: `Bearer ${token}`, "content-type": "application/json" }, body: "{}" });
  if (!who.ok || (await who.json().catch(() => false)) !== true) return reply(401, { error: "not_allowed" });
  const me = await fetchImpl(`${url}/auth/v1/user`, { headers: { apikey: anon, authorization: `Bearer ${token}` } });
  const caller = me.ok ? String(((await me.json().catch(() => ({}))) as { email?: string }).email ?? "") : "";
  const desk = (eventId: string) => `${site}/admin/#competitions/${eventId}/registration`;

  if (action === "send_invites") {
    const eventId = String(body.event_id ?? "");
    const { emails, bad } = parseEmails(body.emails);
    if (bad.length) return reply(400, { ok: false, error: "bad_emails", bad });
    if (!emails.length) return reply(400, { ok: false, error: "no_emails" });
    if (emails.length > 150) return reply(400, { ok: false, error: "too_many" });
    const rows = await (await fetchImpl(`${url}/rest/v1/competitions?id=eq.${encodeURIComponent(eventId)}&kind=eq.event&select=name,slug,start_date,start_time,end_time,venue_name,venue_address,course_settings(open,price_pence,link_key,note)`, { headers: H })).json().catch(() => []);
    const c = Array.isArray(rows) ? rows[0] : null, s = c ? (Array.isArray(c.course_settings) ? c.course_settings[0] : c.course_settings) : null;
    if (!c || !s) return reply(404, { ok: false, error: "no_course" });
    if (!s.link_key) return reply(409, { ok: false, error: "no_link" });
    if (!s.open) return reply(409, { ok: false, error: "not_open" });
    const link = courseLink(site, c.slug, s.link_key);
    let sent = 0; const failed: string[] = [];
    for (const to of emails) {
      const ok = await send([to], `${c.name}: your place`, courseInviteEmail({ course: c.name, date: c.start_date, times: courseTimes(c.start_time, c.end_time), venue: c.venue_name, address: c.venue_address, feePence: s.price_pence, link, note: s.note, entriesEmail: copy }));
      if (ok) sent++; else failed.push(to);
      if (pace) await sleep(pace);                         // one at a time, under the sending limit
    }
    if (sent) await rpc("course_invited", { p_event: eventId, p_n: sent });
    return reply(200, { ok: true, sent, failed });
  }

  if (action === "refund") {
    const id = String(body.registration_id ?? ""), reason = String(body.reason ?? "").slice(0, 300), notify = body.notify !== false;
    const rows = await (await fetchImpl(`${url}/rest/v1/course_registrations?id=eq.${encodeURIComponent(id)}&select=id,event_id,status,amount_pence,refunded_pence,stripe_payment_intent`, { headers: H })).json().catch(() => []);
    const r = Array.isArray(rows) ? rows[0] : null;
    if (!r) return reply(404, { ok: false, error: "not_found" });
    if (r.status !== "paid" || !r.stripe_payment_intent) return reply(409, { ok: false, error: "not_paid" });
    const left = r.amount_pence - (r.refunded_pence ?? 0);
    if (left <= 0) return reply(409, { ok: false, error: "nothing_left" });
    const res = await stripe("refunds", new URLSearchParams({ payment_intent: r.stripe_payment_intent, amount: String(left), reason: "requested_by_customer", "metadata[course_registration_id]": r.id, "metadata[by]": caller }), `course-refund-${r.id}`);
    const out = await res.json().catch(() => ({})) as { error?: { message?: string } };
    if (!res.ok) { console.error("Stripe refund failed", res.status, JSON.stringify(out)); return reply(502, { ok: false, error: "stripe_failed", message: out.error?.message ?? "Stripe would not refund it." }); }
    const done = await rpc("course_mark_refunded", { p_id: r.id, p_pence: r.amount_pence, p_by: caller || "the entries team", p_reason: reason });
    if (!done || done.ok !== true) return reply(200, { ok: true, recorded: false });
    const reg = done.registration, course = done.course;
    if (notify) await send([reg.email], `Your payment for ${course.name} has been refunded`, courseRefundEmail({ name: reg.full_name, course: course.name, refundedPence: left, reason, entriesEmail: copy }));
    await send([copy], `Course refund: ${reg.full_name}, ${course.name}`, courseRefundNotification({ by: caller || "The entries team", name: reg.full_name, email: reg.email, course: course.name, refundedPence: left, reason, deskUrl: desk(course.id) }));
    return reply(200, { ok: true, recorded: true });
  }

  return reply(400, { error: "unknown_action" });
}

if (typeof Deno !== "undefined") Deno.serve((req: Request) => handle(req, Deno.env, fetch));
