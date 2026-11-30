/* ==========================================================================
   lifting-sort.js: the auto sort for a lifting order. Pure logic: no page, no database.
   It takes the lifters and the competition's settings and returns days, sessions and flights.
   The builder screen and the test lab both use it, and it is tested in docs/entry-system/lifting-sort.test.mjs.

   The rules (see docs/entry-system/lifting-order-rules.md for the full list, and plan.md section 7):
     * Women and men are in separate flights, except one merge that saves a session (below).
     * Flights hold at most 14 full power lifters, or 20 counting bench only lifters.
     * Prime time (optional) is ONE session, last (it counts in the number of sessions), with two flights: the top 14 women and the top 14 men by best GL points
       (full power only, and only lifters who have GL points). They are taken out of the other sessions. Inside a prime time flight: GL points, highest first.
     * The rest of each sex is lined up by weight class, lightest first, and cut into flights as evenly as possible (a class is kept together where it can be).
     * Sessions: when the number is not typed it is half the number of flights, rounded up. Every flight gets a position in its own sex's weight range, the flights
       are lined up by that position (women first on a tie) and packed into the sessions in order, so lighter women and lighter men lift early.
     * Merge: when the number of sessions is not typed and the number of flights is odd and at least 3, one women's flight and one men's flight may share a flight
       to save a session. The lightest men's flight that a women's flight fits with is used, trying the lightest women's flight first.
     * Inside an ordinary flight: full power lifters first, then bench only lifters at the bottom. Each group runs by weight class (lightest first), then best total
       (highest first), with lifters who have no best total yet last in their weight class. Equal totals: the earlier date of best total first, then name.
       (In a merged flight, women come before men inside each group.)
     * Flight letters run on through a day (A, B, C ...) and start again at A on the next day, as OpenLifter does.
   Nothing here touches who is locked or has been moved by hand: that is the builder's job (it passes `locked` placements in).
   ========================================================================== */
(function (root, factory) {
  if (typeof module === "object" && module.exports) module.exports = factory();
  else root.LiftingSort = factory();
})(typeof self !== "undefined" ? self : this, function () {
  "use strict";

  var DEFAULTS = {
    days: null,                 // null = worked out (1 day for up to 3 sessions, else 2)
    sessions: null,             // null = worked out from the number of flights needed
    maxFullPower: 14,           // full power lifters in one flight
    maxPerFlight: 20,           // all lifters in one flight (bench only included)
    primeTime: { enabled: false, women: 14, men: 14 },
    womenFirst: true            // the women's flight comes before the men's in a session
  };

  // "83" -> 83, "120+" -> 1120 (so every "+" class sorts after the numbered ones), anything odd -> 9999
  function classKey(label) {
    var m = /^(\d+(?:\.\d+)?)(\+?)$/.exec(String(label == null ? "" : label).trim());
    return m ? parseFloat(m[1]) + (m[2] ? 1000 : 0) : 9999;
  }
  function num(x) { return typeof x === "number" && isFinite(x) ? x : null; }
  function letter(i) { var s = ""; i = i + 1; while (i > 0) { var r = (i - 1) % 26; s = String.fromCharCode(65 + r) + s; i = Math.floor((i - 1) / 26); } return s; }
  function isFP(e) { return e.event !== "bench_only"; }
  // The date the best total was lifted ("2026-03-14"). Used only to break ties: the earlier date goes first, and a lifter with no date comes after those who have one.
  function dateKey(x) { return typeof x === "string" && /^\d{4}-\d{2}-\d{2}/.test(x) ? x.slice(0, 10) : null; }
  function byDate(a, b) {
    var da = dateKey(a.bestDate), db = dateKey(b.bestDate);
    if ((da === null) !== (db === null)) return da === null ? 1 : -1;
    return da === db || da === null ? 0 : da < db ? -1 : 1;
  }

  // The order inside an ordinary flight: full power first and bench only at the bottom; in each of those, weight class (lightest first), then best total
  // (highest first) with "no total yet" last in the class. Names break ties so the result is always the same.
  function flightOrder(a, b) {
    var ta = num(a.total), tb = num(b.total);
    if (isFP(a) !== isFP(b)) return isFP(a) ? -1 : 1;
    if ((a.sex === "F") !== (b.sex === "F")) return a.sex === "F" ? -1 : 1;                 // only ever differs in a merged (mixed) flight
    if (classKey(a.classLabel) !== classKey(b.classLabel)) return classKey(a.classLabel) - classKey(b.classLabel);
    if ((ta === null) !== (tb === null)) return ta === null ? 1 : -1;
    return (ta !== null ? tb - ta : 0) || byDate(a, b) || String(a.name).localeCompare(String(b.name)) || String(a.id).localeCompare(String(b.id));
  }
  // The order inside a prime time flight: best GL points, highest first, whatever the weight class. Ties: best total, then the earlier date of best total.
  function primeOrder(a, b) {
    return (num(b.glp) || 0) - (num(a.glp) || 0) || (num(b.total) || 0) - (num(a.total) || 0) || byDate(a, b) || String(a.name).localeCompare(String(b.name)) || String(a.id).localeCompare(String(b.id));
  }
  // Class first (so a weight class stays together, bench only lifters with their own class), and inside a class the usual order. Used to cut a sex's
  // lifters into sessions and flights; the order inside each flight is then set by flightOrder.
  function classThenOrder(a, b) {
    return classKey(a.classLabel) - classKey(b.classLabel) || flightOrder(a, b);
  }

  function fits(chunk, o) {
    if (chunk.length > o.maxPerFlight) return false;
    var fp = 0; for (var i = 0; i < chunk.length; i++) if (isFP(chunk[i])) fp++;
    return fp <= o.maxFullPower;
  }

  // Cut an ordered list into the fewest flights that respect the limits, as even as possible (17 lifters make 9 and 8, not 14 and 3),
  // then nudge each cut a place or two so a weight class is not split when that is easy.
  function splitIntoFlights(list, o) {
    if (!list.length) return [];
    var n = Math.max(1, Math.ceil(list.length / o.maxPerFlight)), chunks;
    for (;; n++) {
      var base = Math.floor(list.length / n), extra = list.length % n, at = 0, cuts = [];
      for (var i = 0; i < n; i++) { at += base + (i < extra ? 1 : 0); cuts.push(at); }
      cuts.pop();
      chunks = cut(list, cuts);
      if (chunks.every(function (c) { return fits(c, o); })) break;
      if (n > list.length) break;
    }
    // snap cuts to class boundaries (within 2 places) when both neighbours still fit
    var cutsAt = []; var run = 0; for (var k = 0; k < chunks.length - 1; k++) { run += chunks[k].length; cutsAt.push(run); }
    for (var c = 0; c < cutsAt.length; c++) {
      var here = cutsAt[c];
      if (list[here - 1] && list[here] && classKey(list[here - 1].classLabel) !== classKey(list[here].classLabel)) continue;
      var best = null;
      for (var d = 1; d <= 2 && best === null; d++) {
        [here - d, here + d].forEach(function (p) {
          if (best !== null || p <= (cutsAt[c - 1] || 0) || p >= (cutsAt[c + 1] || list.length)) return;
          if (classKey(list[p - 1].classLabel) === classKey(list[p].classLabel)) return;
          var trial = cutsAt.slice(); trial[c] = p;
          if (cut(list, trial).every(function (ch) { return fits(ch, o); })) best = p;
        });
      }
      if (best !== null) cutsAt[c] = best;
    }
    return cut(list, cutsAt);
  }
  function cut(list, cuts) {
    var out = [], from = 0;
    cuts.concat([list.length]).forEach(function (to) { out.push(list.slice(from, to)); from = to; });
    return out;
  }

  // Put `flights` into `sessions` sessions: one each when there are enough sessions, otherwise spread as evenly as possible.
  function distribute(flights, sessions) {
    var out = []; for (var s = 0; s < sessions; s++) out.push([]);
    if (flights.length <= sessions) { flights.forEach(function (f, i) { out[i].push(f); }); return out; }
    var base = Math.floor(flights.length / sessions), extra = flights.length % sessions, at = 0;
    for (var i = 0; i < sessions; i++) { var take = base + (i < extra ? 1 : 0); out[i] = flights.slice(at, at + take); at += take; }
    return out;
  }

  function rank(n) { var s = ["th", "st", "nd", "rd"], v = n % 100; return n + (s[(v - 20) % 10] || s[v] || s[0]); }

  // entries: [{ id, name, sex: "M"|"F", classLabel: "83", event: "full_power"|"bench_only", total: number|null, glp: number|null }]
  function build(entries, settings) {
    var o = Object.assign({}, DEFAULTS, settings || {});
    o.primeTime = Object.assign({}, DEFAULTS.primeTime, (settings && settings.primeTime) || {});
    var warnings = [], sessions = [];
    var pool = entries.map(function (e) { return Object.assign({}, e); });      // work on copies: the caller's lifters are never changed
    var prime = { women: [], men: [] };

    // ---- prime time: the top lifters by GL points, full power only, out of the pool first
    if (o.primeTime.enabled) {
      [["F", "women", Math.min(o.primeTime.women, o.maxFullPower)], ["M", "men", Math.min(o.primeTime.men, o.maxFullPower)]].forEach(function (g) {
        var eligible = pool.filter(function (e) { return e.sex === g[0] && isFP(e) && num(e.glp) !== null; })
          .sort(primeOrder);
        var top = eligible.slice(0, g[2]);
        top.forEach(function (e, i) { e._reason = "Prime time: " + rank(i + 1) + " highest GL points among the " + g[1] + " (" + e.glp + ")"; });
        prime[g[1]] = top;
        var ids = {}; top.forEach(function (e) { ids[e.id] = true; });
        pool = pool.filter(function (e) { return !ids[e.id]; });
        if (top.length < g[2]) warnings.push("Prime time: only " + top.length + " of the " + g[2] + " " + g[1] + " places can be filled (the others have no GL points yet, or are bench only).");
      });
    }

    // ---- the rest: each sex ordered by class, cut into flights
    var women = pool.filter(function (e) { return e.sex === "F"; }).sort(classThenOrder);
    var men = pool.filter(function (e) { return e.sex !== "F"; }).sort(classThenOrder);
    var wFlights = splitIntoFlights(women, o).map(function (l) { return { sex: "F", lifters: l }; });
    var mFlights = splitIntoFlights(men, o).map(function (l) { return { sex: "M", lifters: l }; });
    var primeSession = prime.women.length || prime.men.length ? 1 : 0;      // the sessions setting counts prime time, which is always the last session
    var typed = o.sessions ? Math.max(1, Math.floor(o.sessions)) : 0;

    // ---- merge: an odd number of flights (3 or more) would leave a session with one flight. When the number of sessions is not typed, one women's flight
    // and one men's flight share a flight instead, if they fit within the limits. Lightest women's flight first, and the lightest men's flight it fits with.
    var count = wFlights.length + mFlights.length;
    if (!typed && count >= 3 && count % 2 === 1) {
      merge: for (var wi = 0; wi < wFlights.length; wi++) {
        for (var mi = 0; mi < mFlights.length; mi++) {
          if (fits(wFlights[wi].lifters.concat(mFlights[mi].lifters), o)) {
            mFlights[mi] = { sex: "X", lifters: wFlights[wi].lifters.concat(mFlights[mi].lifters) };       // it sits where the men's flight was
            wFlights.splice(wi, 1);
            warnings.push("A women's flight and a men's flight were merged into one mixed flight to save a session.");
            break merge;
          }
        }
      }
    }

    // ---- put the flights into sessions. A flight's position is how far through its own sex's weight range it is (first of 3 = 17%, middle = 50%, last = 83%).
    // All flights are lined up by position (women first on a tie, or men first if that setting is off) and packed in order, as evenly as possible.
    var womanRank = o.womenFirst ? 0 : 1;
    function rankOf(f) { return f.sex === "F" ? womanRank : 1 - womanRank; }
    wFlights.forEach(function (f, i) { f.pos = (i + 0.5) / wFlights.length; });
    mFlights.forEach(function (f, i) { f.pos = (i + 0.5) / mFlights.length; });
    var ordinary = wFlights.concat(mFlights);
    ordinary.forEach(function (f, i) { f.seq = i; });
    ordinary.sort(function (a, b) { return a.pos - b.pos || rankOf(a) - rankOf(b) || a.seq - b.seq; });
    var sessionCount = typed ? Math.max(1, typed - primeSession) : Math.ceil(ordinary.length / 2);
    var packed = distribute(ordinary, sessionCount);

    var main = [];
    packed.forEach(function (fl, s) {
      fl.sort(function (a, b) { return rankOf(a) - rankOf(b) || a.pos - b.pos; });         // inside a session: women's flight first (men's if that setting is off), lighter first
      fl.forEach(function (f) { f.lifters = f.lifters.slice().sort(flightOrder); });
      if (fl.length >= 3) warnings.push("Session " + (s + 1) + " holds " + fl.length + " flights: too few sessions typed.");
      if (!fl.length) warnings.push("Session " + (s + 1) + " is empty: more sessions typed than flights.");
      main.push({ prime: false, flights: fl });
    });
    if (prime.women.length || prime.men.length) {
      var pf = [];
      var order = o.womenFirst ? [["F", prime.women], ["M", prime.men]] : [["M", prime.men], ["F", prime.women]];
      order.forEach(function (p) { if (p[1].length) pf.push({ sex: p[0], lifters: p[1].slice().sort(primeOrder) }); });
      main.push({ prime: true, flights: pf });
    }

    // ---- days: sessions in order, prime time always last
    var total = main.length;
    var days = o.days ? Math.max(1, Math.floor(o.days)) : (total <= 3 ? 1 : 2);
    days = Math.min(days, Math.max(total, 1));
    var perDay = Math.floor(total / days), extraDays = total % days, at = 0;
    main.forEach(function (sess, i) { sess.index = i; });
    for (var d = 0; d < days; d++) {
      var take = perDay + (d < extraDays ? 1 : 0);
      for (var j = 0; j < take; j++) { var sx = main[at++]; sx.day = d + 1; sx.sessionNo = j + 1; }
    }

    // ---- letters, reasons, positions, warnings
    var li = 0, noTotal = 0, flightTotal = 0, lastDay = null;
    main.forEach(function (sess) {
      sess.name = sess.prime ? "Prime time" : "";
      if (sess.day !== lastDay) { li = 0; lastDay = sess.day; }        // as in OpenLifter, the letters start again at A each day
      sess.flights.forEach(function (f) {
        flightTotal++;
        f.letter = letter(li++);
        f.lifters.forEach(function (e, i) {
          e.position = i + 1;
          if (!e._reason) {
            e._reason = (e.sex === "F" ? "Women" : "Men") + ", " + e.classLabel + " kg" + (isFP(e) ? "" : ", bench only, so at the bottom of the flight") +
              (num(e.total) !== null ? ", best total " + e.total + " kg" : ". No best total yet, so last in their weight class");
          }
          if (num(e.total) === null && !sess.prime) noTotal++;
        });
        f.counts = { all: f.lifters.length, fullPower: f.lifters.filter(isFP).length };
      });
    });
    if (noTotal) warnings.push(noTotal + (noTotal === 1 ? " lifter has" : " lifters have") + " no best total yet, and " + (noTotal === 1 ? "goes" : "go") + " last in their weight class.");
    return {
      days: days,
      sessions: main.map(function (s) {
        return { index: s.index, day: s.day, sessionNo: s.sessionNo, prime: s.prime, name: s.name,
          flights: s.flights.map(function (f) { return { letter: f.letter, sex: f.sex === "X" ? "mixed" : f.sex, counts: f.counts, lifters: f.lifters.map(function (e) { return { id: e.id, name: e.name, sex: e.sex, classLabel: e.classLabel, event: e.event, total: num(e.total), glp: num(e.glp), position: e.position, reason: e._reason }; }) }; }) };
      }),
      warnings: warnings,
      stats: { lifters: entries.length, sessions: main.length, flights: flightTotal }
    };
  }

  // ---- lot numbers --------------------------------------------------------------------------------------------------
  // A random whole number from 0 to n-1 with no bias: crypto when there is any, Math.random only as a last resort (old test runners).
  function randomBelow(n) {
    var c = (typeof globalThis !== "undefined" && globalThis.crypto) || null;
    if (!c || !c.getRandomValues) return Math.floor(Math.random() * n);
    var limit = Math.floor(4294967296 / n) * n, buf = new Uint32Array(1);
    do { c.getRandomValues(buf); } while (buf[0] >= limit);
    return buf[0] % n;
  }
  function shuffle(a, below) { for (var i = a.length - 1; i > 0; i--) { var j = below(i + 1), t = a[i]; a[i] = a[j]; a[j] = t; } return a; }

  // Lot numbers, as the federation's spec has it: each flight takes one block of consecutive numbers, in flight order (flight A gets 1 to 14,
  // flight B the next ones, and so on). Inside a flight the women's lifters come first and then the men's, and each of those two groups is
  // shuffled on its own, so nobody's lot number is ever outside their own flight. `flights` = [{ lifters: [{ id, sex }] }] in flight order.
  // Returns { id: lot }. `below` (optional) is the random source: below(n) gives 0 to n-1. Tests pass a seeded one.
  function assignLots(flights, below) {
    var pick = below || randomBelow, out = {}, next = 1;
    flights.forEach(function (f) {
      var w = [], m = [];
      f.lifters.forEach(function (l) { (l.sex === "F" ? w : m).push(l.id); });
      shuffle(w, pick).concat(shuffle(m, pick)).forEach(function (id) { out[id] = next++; });
    });
    return out;
  }

  // ---- session times ---------------------------------------------------------------------------------------------------
  // Usual weigh-in times by session of the day (UK time): session 1 at 08:00, session 2 at 13:00. Lift-off defaults to two hours after weigh-in.
  // The finish (awards) is estimated from the attempts:
  //   (full power lifters x 9 + bench only lifters x 3) x seconds per attempt, plus 10 minutes between flights when there are two or more,
  //   plus 10 minutes before awards. 45 seconds an attempt gives about 3.5 hours for two full flights of 14.
  // Anything typed by hand wins. Type only a lift-off and the weigh-in becomes two hours before it; type only a weigh-in and lift-off follows it.
  var DEFAULT_WEIGH_IN = { 1: "08:00", 2: "13:00" };
  function estimateMinutes(flights, secondsPerAttempt) {
    var attempts = 0;
    flights.forEach(function (f) { f.lifters.forEach(function (l) { attempts += l.event === "bench_only" ? 3 : 9; }); });
    var n = flights.filter(function (f) { return f.lifters.length; }).length;
    return Math.round(attempts * (secondsPerAttempt || 45) / 60) + (n >= 2 ? 10 : 0) + 10;
  }
  // s = { liftOff, weighIn, awards: ms or null (typed), defaultWeighIn: ms or null (the usual time for this session), flights: [{ lifters: [{ event }] }] }
  function sessionTimes(s, secondsPerAttempt) {
    var has = function (k) { return typeof s[k] === "number"; }, H = 120 * 60000;
    var weigh = has("weighIn") ? s.weighIn : has("liftOff") ? s.liftOff - H : typeof s.defaultWeighIn === "number" ? s.defaultWeighIn : null;
    var lift = has("liftOff") ? s.liftOff : weigh !== null ? weigh + H : null;
    var awards = has("awards") ? s.awards : lift !== null ? lift + estimateMinutes(s.flights, secondsPerAttempt) * 60000 : null;
    return { weighIn: weigh, liftOff: lift, awards: awards, weighInAuto: !has("weighIn") && weigh !== null, liftOffAuto: !has("liftOff") && lift !== null, awardsAuto: !has("awards") && awards !== null };
  }

  return { build: build, classKey: classKey, letter: letter, flightOrder: flightOrder, assignLots: assignLots, sessionTimes: sessionTimes, estimateMinutes: estimateMinutes, DEFAULT_WEIGH_IN: DEFAULT_WEIGH_IN, DEFAULTS: DEFAULTS };
});
