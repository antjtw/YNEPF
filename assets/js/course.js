/* ==========================================================================
   course.js: the private page for registering and paying for a course (the referees course and exam).
   The address carries the course (?c=) and its secret key (&k=). Without the right key the page says the link
   does not look right. Everything is checked again on the server: this page only gives helpful early feedback.
   ?done=1 is where Stripe sends people after paying; ?cancelled=1 is where it sends them if they back out.
   Nothing here is built from HTML strings: text goes in with textContent, so a name or a note cannot inject anything.
   ========================================================================== */
(function () {
  "use strict";
  var q = new URLSearchParams(location.search), slug = q.get("c") || "", key = q.get("k") || "";
  var CFG = window.YNEPF_CONFIG || {};
  var $ = function (id) { return document.getElementById(id); };
  var STATES = ["loading", "notfound", "closed", "done", "form"];
  var course = null;

  function show(name) {
    STATES.forEach(function (s) { var n = $("state-" + s); if (n) n.hidden = s !== name; });
    var h = document.querySelector("#state-" + name + " h1, #state-" + name + " h2");
    if (h && name !== "loading") { h.setAttribute("tabindex", "-1"); h.focus({ preventScroll: false }); }
  }

  function pounds(p) { return "£" + (p % 100 === 0 ? String(p / 100) : (p / 100).toFixed(2)); }
  function longDate(iso) {
    var m = /^(\d{4})-(\d{2})-(\d{2})/.exec(iso || ""); if (!m) return iso || "";
    return new Date(Date.UTC(+m[1], +m[2] - 1, +m[3], 12)).toLocaleDateString("en-GB", { timeZone: "Europe/London", dateStyle: "long" });
  }
  function clock(t) {
    var m = /^(\d{1,2}):(\d{2})/.exec(t || ""); if (!m) return "";
    var h = +m[1], mi = m[2]; if (h === 12 && mi === "00") return "noon"; if (h === 0 && mi === "00") return "midnight";
    return (h % 12 || 12) + (mi === "00" ? "" : ":" + mi) + (h >= 12 ? "pm" : "am");
  }
  function times(a, b) { var s = clock(a), e = clock(b); return s && e && s !== e ? s + " to " + e : s; }

  // ---- talking to the course function -------------------------------------------------------------------------------
  function call(body) {
    return fetch(CFG.supabaseUrl.replace(/\/$/, "") + "/functions/v1/course", {
      method: "POST", headers: { "Content-Type": "application/json", apikey: CFG.supabaseAnonKey || "", Authorization: "Bearer " + (CFG.supabaseAnonKey || "") },
      body: JSON.stringify(body)
    }).then(function (r) { return r.json().catch(function () { return { ok: false, error: "unavailable" }; }).then(function (b) { b.status = r.status; return b; }); });
  }

  // ---- the words for each answer the server can give ------------------------------------------------------------
  function words(b) {
    switch (b.error) {
      case "under_18": return ["date_of_birth", "You need to be 18 or over on the day of the exam (" + longDate(b.exam_date) + "). You will be eligible to sit a later exam from " + longDate(b.eligible_from) + "."];
      case "membership_not_confirmed": return ["membership", "To sit the exam you need to have been a British Powerlifting member for the last two years without a break. Please tick the box to confirm."];
      case "invalid_name": return ["full_name", "Enter your full name."];
      case "invalid_email": return ["email", "Enter an email address like name@example.com."];
      case "invalid_bp_number": return ["bp_number", "Enter your British Powerlifting membership number, using letters, numbers and dashes only."];
      case "invalid_dob": return ["date_of_birth", "Enter your date of birth as a real date, for example 27 3 1990."];
      case "already_registered": return ["", "Someone has already registered and paid with that email address or membership number. If this is you, your confirmation email has been sent. If you think this is a mistake, please contact the team."];
      case "full": return ["", "Sorry, every place on this course has been taken. Please contact the team to be put on a list for the next one."];
      case "closed": return ["", "Registration for this course has now closed."];
      case "slow_down": return ["", "That is a lot of tries in a short time. Please wait a little while and try again."];
      default: return ["", "We could not take you to payment just now. Nothing has been charged. Please try again in a moment, or contact the team."];
    }
  }
  function clearErrors() {
    document.querySelectorAll("#course-form .field").forEach(function (f) { f.classList.remove("has-error"); });
    document.querySelectorAll("#course-form .field-error").forEach(function (e) { e.hidden = true; e.textContent = ""; });
  }
  function fail(field, text) {
    var box = field ? $(field + "-error") : $("submit-error");
    if (!box) box = $("submit-error");
    box.textContent = text; box.hidden = false;
    var wrap = field ? document.querySelector('[data-field="' + field + '"]') : null; if (wrap) wrap.classList.add("has-error");
    var input = field === "membership" ? $("membership") : field ? $(field) : null; if (input) input.focus();
  }

  // ---- date of birth: three boxes, the same as the entry form ----
  function dobISO() {
    var d = +$("dob-dd").value, m = +$("dob-mm").value, y = +$("dob-yyyy").value;
    if (!d || !m || !y || $("dob-yyyy").value.trim().length !== 4) return null;
    var dt = new Date(Date.UTC(y, m - 1, d));
    if (dt.getUTCFullYear() !== y || dt.getUTCMonth() !== m - 1 || dt.getUTCDate() !== d) return null;
    return y + "-" + ("0" + m).slice(-2) + "-" + ("0" + d).slice(-2);
  }
  // the date they turn 18, as YYYY-MM-DD
  function eighteenth(iso) { return (+iso.slice(0, 4) + 18) + iso.slice(4); }
  // Says at once, as the date is typed, if they will not be 18 on the day of the exam.
  function checkAge() {
    var box = $("date_of_birth-error"), wrap = document.querySelector('[data-field="date_of_birth"]'), iso = dobISO();
    if (iso && course && eighteenth(iso) > course.start_date) {
      box.textContent = words({ error: "under_18", exam_date: course.start_date, eligible_from: eighteenth(iso) })[1]; box.hidden = false; wrap.classList.add("has-error"); return true;
    }
    box.hidden = true; box.textContent = ""; wrap.classList.remove("has-error"); return false;
  }
  ["dob-dd", "dob-mm", "dob-yyyy"].forEach(function (id) { $(id).addEventListener("input", checkAge); $(id).addEventListener("change", checkAge); });

  // ---- the page -------------------------------------------------------------------------------------------------------
  function dd(label, value) {
    var row = document.createElement("div"); row.className = "summary-row";
    var t = document.createElement("dt"); t.textContent = label; var d = document.createElement("dd"); d.textContent = value;
    row.appendChild(t); row.appendChild(d); return row;
  }
  function render(c) {
    course = c;
    $("course-name").textContent = c.name;
    var facts = $("course-facts"); facts.replaceChildren();
    var when = longDate(c.start_date) + (c.end_date && c.end_date !== c.start_date ? " to " + longDate(c.end_date) : "");
    facts.appendChild(dd("Date", when));
    var t = times(c.start_time, c.end_time); if (t) facts.appendChild(dd("Time", t));
    var where = [c.venue_name, c.venue_address].filter(Boolean).join(", "); if (where) facts.appendChild(dd("Where", where));
    facts.appendChild(dd("Course fee", pounds(c.price_pence)));
    if (c.places_left !== null && c.places_left !== undefined && c.places_left <= 10) facts.appendChild(dd("Places left", String(c.places_left)));
    var note = $("course-note"); note.hidden = !c.note; note.textContent = c.note || "";
    $("fee-line").textContent = "Course fee: " + pounds(c.price_pence);
    $("pay-btn").textContent = "Continue to payment (" + pounds(c.price_pence) + ")";
    document.title = c.name + " (registration) — YNEPF";
  }
  function closed(c) {
    $("closed-title").textContent = c.past ? "This course has already taken place" : c.full ? "This course is full" : "Registration is closed";
    $("closed-text").textContent = c.past ? "Registration closed on the day of the course." : c.full ? "Every place has been taken. Contact the team to be put on a list for the next one." : "This course is not taking registrations right now.";
    show("closed");
  }

  $("course-form").addEventListener("submit", function (e) {
    e.preventDefault(); clearErrors();
    var v = function (id) { return $(id).value.trim(); };
    var name = v("full_name"), email = v("email"), bp = v("bp_number"), dob = dobISO(), ok = $("membership").checked;
    // quick checks so people do not wait for the server; the server checks them all again
    if (!name) return fail("full_name", "Enter your full name.");
    if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email)) return fail("email", "Enter an email address like name@example.com.");
    if (!/^[A-Za-z0-9\/-]{3,20}$/.test(bp.replace(/\s+/g, ""))) return fail("bp_number", "Enter your British Powerlifting membership number, using letters, numbers and dashes only.");
    if (!dob) return fail("date_of_birth", "Enter your date of birth as a real date, for example 27 3 1990.");
    if (checkAge()) return $("date_of_birth").focus();
    if (!ok) return fail("membership", words({ error: "membership_not_confirmed" })[1]);
    var btn = $("pay-btn"); btn.disabled = true; var label = btn.textContent; btn.textContent = "Taking you to payment…";
    call({ action: "register", slug: slug, key: key, full_name: name, email: email, bp_number: bp, date_of_birth: dob, membership_declared: true }).then(function (b) {
      if (b.ok && b.url) { location.href = b.url; return; }
      btn.disabled = false; btn.textContent = label;
      if (b.error === "not_found") return show("notfound");
      var w = words(b); fail(w[0], w[1]);
    }).catch(function () { btn.disabled = false; btn.textContent = label; fail("", words({}) [1]); });
  });

  // ---- start ------------------------------------------------------------------------------------------------------
  if (!CFG.supabaseUrl || !/^[a-z0-9-]+$/i.test(slug) || !/^[0-9a-f]{32,128}$/i.test(key)) {
    // after paying, Stripe sends people back without the key: the thank-you page does not need it
    if (q.get("done") === "1") return show("done");
    return show("notfound");
  }
  if (q.get("done") === "1") return show("done");
  call({ action: "info", slug: slug, key: key }).then(function (b) {
    if (!b.ok) return show("notfound");
    render(b);
    if (!b.open || b.past || b.full) return closed(b);
    if (q.get("cancelled") === "1") $("cancelled-note").hidden = false;
    show("form");
  }).catch(function () { show("notfound"); });
})();
