// The referee course emails shared by the course and stripe-webhook functions. THIS FILE IS THE SOURCE:
// scripts/sync-email-template.mjs copies it into each of them (they cannot import it). It needs the email template above it.
// Each builder describes one email. The function that sends it turns it into HTML and plain text with renderEmail().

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
