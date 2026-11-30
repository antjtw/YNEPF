# YNEPF lifting order: the auto sort rules

These are the rules the **Sort the entries** button follows. They are built in `assets/js/lifting-sort.js` and tested in `docs/entry-system/lifting-sort.test.mjs`. The sort only runs when someone presses the button, and only on an empty order (after that the order is arranged by hand, or cleared and sorted again). It takes the lifters and the competition's settings and returns days, sessions and flights. Anything arranged by hand and locked is kept.

The rules were agreed after a simulation review on 30 November 2026. The decision log at the end shows what was decided and what a default was used for.

## What it knows about each lifter

| Field | Meaning |
|---|---|
| sex | Women (F) or men (M). Anything that is not F is treated as M. |
| weight class | For example 47, 52, 120, 120+. A "+" class sorts after all the numbered ones. An unreadable class sorts last of all. The class is a mandatory entry field, so an unreadable one should not happen in practice. |
| event | Full power or bench only. |
| best total | From the OpenIPF check, best total in the 12 months before the competition. May be missing ("no best total yet"). |
| best GL points | From the same check. May be missing. |
| date of best total | The date that best total was lifted, from the same check (the earlier date if the same total was lifted twice). May be missing. Used only to break ties. |

It does **not** use: age, division, equipment (classic or equipped), club, or who the lifter is. Classic and equipped lifters sit together in the same flights.

## Settings

| Setting | Default | Notes |
|---|---|---|
| Days | Worked out | 1 day for up to 3 sessions, otherwise 2. Never more days than sessions. |
| Sessions | Worked out | Half the number of ordinary flights, rounded up. If typed, the number includes prime time. |
| Full power lifters per flight | 14 | Hard limit. |
| All lifters per flight | 20 | Hard limit, bench only lifters included. |
| Prime time | Off | One session, always last. |
| Women in prime time | 14 | Maximum 14 (the full power limit). |
| Men in prime time | 14 | Maximum 14. |
| Women's flight first | On | In a session, the women's flight comes before the men's. Also decides which prime time flight goes first, and who wins a tie when flights are paired (step 4). |

## The steps, in order

### 1. Prime time (only if switched on)

- One session, always the **last** one. It counts in the number of sessions.
- Two flights: the top women and the top men (up to the settings above) by **best GL points**, highest first. "Women's flight first" decides which goes first.
- Only **full power** lifters with **GL points** can be chosen. Bench only lifters never are, even when their GL is the highest in the competition. Lifters with no GL yet never are, even with a strong best total. Prime time is GL only, with no workaround and no warning for a missing GL.
- Ties on GL: higher best total, then the earlier date of best total, then name.
- They are taken out of the other sessions, so a class can end up thinner or empty in the ordinary sessions.
- If there are fewer eligible lifters than places, the sort carries on with fewer and warns ("only X of the 14 women places can be filled"). If one sex has nobody eligible, that flight is not created. If nobody at all is eligible there is no prime time session, and the typed session count does not reserve one.
- Prime time flights are never merged into a mixed flight.

### 2. Everyone else: split by sex, line up by weight class

- Women and men are in separate flights. The only exception is the merge in step 3b.
- Each sex is lined up by weight class, lightest first. Inside a class, full power lifters come first (best total highest first, no best total last), then bench only lifters.

### 3. Cut each sex into flights

- Fewest flights that respect the limits (14 full power, 20 in all).
- As **even** as possible: 17 lifters make flights of 9 and 8, not 14 and 3.
- Then each cut is nudged by up to 2 places so that a weight class is not split between two flights, as long as both flights still fit the limits. The nearest class boundary wins.
- Flights can end up different lengths after the nudge, for example 12 and 16. That is accepted: keeping a class together matters more than equal flights.
- If the 14 full power limit leaves no room to nudge, the class stays split.
- Bench only lifters are lined up with their own weight class, so they land in the same flight as the full power lifters of that class where the limits allow. If a class has to be split, a bench only lifter can end up in either flight.

### 3b. Merging to save a session

Women and men only share a flight when it saves a session.

- Only when the number of sessions is **not typed**, and the number of ordinary flights (not counting prime time) is **odd and at least 3**. An odd number means one session would hold a single flight.
- The sort tries the lightest women's flight first, and takes the **lightest** men's flight it fits with inside the limits (14 full power, 20 in all). The two become one mixed flight. If the lightest women's flight fits with no men's flight, the next women's flight is tried.
- One merge at most. If nothing fits, the flights stay separate and the last session holds a single flight.
- The mixed flight sits where the men's flight was.
- Order inside it: full power first, bench only at the bottom. Inside each group, women then men, then weight class, best total (highest first), earlier date of best total, name.
- The builder shows a warning: "A women's flight and a men's flight were merged into one mixed flight to save a session."

Merges are rare: flights are cut as even as possible and usually near full, so two rarely fit together. They mostly happen in small competitions.

### 4. Put the flights into sessions

- Number of ordinary sessions: the number typed (minus one if prime time is used), otherwise half the number of flights (after any merge), rounded up.
- Every flight gets a **position** in its own sex's weight range: (its place in the line, counting from 1, minus a half) divided by the number of flights of that sex. First of 3 = 17%, middle = 50%, last = 83%, a single flight = 50%. A merged flight takes the men's flight's position.
- All flights are lined up by position, lightest first. On a tie the women's flight goes first (the men's if "Women's flight first" is off).
- The lined-up flights are packed in order into the sessions, as evenly as possible, with any extra going to the earlier sessions. Normally that is two flights per session.
- The effect: lighter women and lighter men lift in the early sessions, heavier women and heavier men later, and the women are not all in the morning with the men saved for the afternoon. Two flights of the same sex can share a session when the numbers force it.
- Inside a session: the women's flight first (men's first if the setting is off), lighter first within each sex.
- Worked example: 1 women's flight and 3 men's flights make 2 sessions. Session 1 is the women's flight and the lightest men's flight, session 2 is the other two men's flights. With "Women's flight first" off, the tie in the middle goes to the men, so session 1 is the two lighter men's flights and session 2 is the women's flight with the heaviest men's flight. Switching that setting changes the pairing, not just the order inside a session.
- If too few sessions are typed, a session can hold three or more flights. The typed number is kept and the builder warns: "Session N holds X flights: too few sessions typed."
- If more sessions are typed than needed, the surplus sessions are left empty at the end of the ordinary sessions, with a warning: "Session N is empty: more sessions typed than flights."

### 5. Put the sessions into days

- Sessions are shared out evenly across the days, with any extra going to the earlier days.
- Prime time is always the last session of the last day.
- Session numbers restart at 1 each day.
- An empty session is kept, so a whole day can end up empty.

### 6. Flight letters

- A, B, C and so on through a day, starting again at A on the next day (as OpenLifter does).

## Order inside a flight

### Ordinary flights

1. **Full power lifters first.** Bench only lifters at the **bottom** of the same flight.
2. Within each of those two groups: **weight class, lightest first**.
3. Within a class: **best total, highest first**. Equipped and classic lifters are ordered by total with no adjustment.
4. Lifters with **no best total** come **last in their weight class**.
5. Equal totals: the **earlier date of best total** first. A lifter with no date comes after those who have one. Still tied: name, then ID, so the result is always the same.

```
47 kg  #1 total
47 kg  #2 total
47 kg  no total
47 kg  no total
52 kg  #1 total
52 kg  #2 total
52 kg  no total
-- bench only --
47 kg  bench only, highest total ... lowest
52 kg  bench only, highest total ... no total
```

### Mixed flights

As step 3b: full power first, bench only at the bottom, and inside each group women then men.

### Prime time flights

- **Best GL points, highest to lowest, whatever the weight class.** The weight class rules above do not apply.
- Ties: higher best total, then earlier date of best total, then name, then ID.

## What the screen says about each lifter

Each lifter gets a short reason, for example:

- "Women, 52 kg, best total 300 kg"
- "Men, 83 kg, bench only, so at the bottom of the flight, best total 150 kg"
- "Men, 74 kg. No best total yet, so last in their weight class"
- "Prime time: 3rd highest GL points among the men (91.2)"

The prime time position is the rank after tie-breaks, not just the GL value.

Warnings appear for: prime time places that cannot be filled, lifters with no best total (counted in ordinary flights only, and told they go last in their weight class), a merged flight, a session holding three or more flights, and an empty session. There is deliberately no warning for an unreadable weight class (the field is mandatory) or for a full power lifter with a total but no GL.

## Lot numbers (separate button, after the order is set)

- Each flight takes one block of **consecutive** numbers, in flight order (flight A gets 1 to 14, flight B the next block, and so on).
- Inside a flight, the women come first and then the men, and each group is shuffled on its own.
- Random, using the browser's secure random source.

## Session times (suggested, anything typed wins)

- Weigh-in: session 1 at 08:00, session 2 at 13:00, applied to each day.
- Lift-off: two hours after weigh-in.
- Finish (awards) estimate: (full power lifters x 9 attempts + bench only lifters x 3) x seconds per attempt (default 45), plus 10 minutes between flights when there are two or more, plus 10 minutes before awards.
- Type only a lift-off and the weigh-in becomes two hours before it.
- There is no default for a third session in a day.

## Decision log (simulation review, 30 November 2026)

### Decided by Ant

| Topic | Decision |
|---|---|
| More sessions typed than flights | Warn and keep the empty sessions. |
| Which sessions each sex lifts in | Women with the lighter men first, then the heavier flights, so the women are not all in the morning. Two flights of one sex may share a session. Three flights only when there is one session or too few are typed. |
| Too few sessions typed | Keep the typed number and warn (do not raise it). |
| Prime time order | The "Women's flight first" setting decides it too. |
| Equipped and classic in one class | Keep the total order. |
| Total but no GL | Prime time is GL only. Nothing to fix and no warning. |
| Bench only and prime time | Bench only lifters can never be prime time, as intended. |
| Uneven flights after nudging | Not a concern. |
| Equal totals or GL | Earlier OpenIPF date of best total first. |
| Unreadable weight class | Cannot happen, no warning. |
| Mixed flights | Only when it saves a session, with the women matched to the lighter men. |

### Open, a default was used

| Topic | Default used |
|---|---|
| Bench only lifters when cutting a class | After the full power lifters of the class. |
| Prime time when nobody is eligible | No prime time flight, and the typed session count does not reserve one. |
| Lifters with no date when totals tie | After those with a date, then name. |
| Typed days greater than sessions | Capped at the number of sessions. |
| Name order for the last fallback | Plain "First Last" text. Surname first may suit better. |
| Default session times | Only sessions 1 and 2 have defaults, applied to each day. |
| Even cuts that break the 14 limit | Choose the valid cut with the smallest spread. |

## What the simulations showed

- **Classes split across flights.** A class is still split when the 14 full power limit leaves no room to nudge, or the class is bigger than a flight.
- **Mixed classic and equipped.** Every flight holds both. An equipped lifter with a lower GL can sit above a classic lifter with a higher GL in the same class. Accepted.
- **Strong lifters left out of prime time.** A lifter with a total but no GL stays in an ordinary flight. So does a bench only lifter with the top GL.
- **Prime time thins classes.** Heavy women's classes can lose lifters to prime time, sometimes all of them.
- **Sessions of very different size.** Session sizes are not balanced, only flights are.
