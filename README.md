# Water Bottle: HidrateKit

Talk to a HidrateSpark PRO water bottle directly over Bluetooth, without the official app.

* **`HidrateKit`** (Swift package, iOS 17+ / macOS 14+): CoreBluetooth client, protocol
  decoding (handshake, sip records, weight, cap state, LED), two-point calibration,
  stable-reading filter, drink detection, and a HealthKit water logger.
* **`hidrate-cli`** (macOS): scan and monitor a bottle from the terminal.
* **`App/HidrateTestApp`** (iOS): a daily-use hydration app. **Today** shows progress
  toward your goal and an animated bottle whose water sloshes with device tilt and
  ripples when tapped, draining as you drink, with a celebration when you hit the goal.
  Swipe right to step back through the last month, or pick a day from the strip along the
  top; a past day drops the bottle and the connection line, which are only true of now,
  but keeps the one-tap amounts. A tap on one logs it at once, as the widget does — today
  at the time it is now, and on a past day at midday, since the time now says nothing
  about a glass forgotten yesterday; tap the drink to set when you really had it. Only
  the plus beside them opens the sheet, for another amount or a chosen time.
  That sideways swipe is why a drink row has none of its own: delete one from the drink
  itself, or from its long-press menu — or tap Select, pick several, and delete them
  together.
  Any drink can be tapped for its details — where it came from and whether it reached
  Apple Health. One that didn't can be saved there, or from its long-press menu, and the
  button turns into what became of it: saving, saved, or why Health wouldn't take it. One you logged by hand, in the app or on the widget or watch, can also be corrected
  there; one the bottle weighed cannot, since editing a measurement would quietly disagree
  with the level the app is tracking, and one from Health belongs to the app that wrote it.
  **Progress** charts daily/weekly/monthly intake from Apple Health with streaks and
  stats, and leads to every day there is — filter to the ones that missed the goal, and
  open one to see what it holds and to add, correct or remove drinks on it, the same as
  Today. Days load a season at a time as you scroll back. **Settings** opens on the
  bottles you own — one opens onto its water level, its calibration, what it is, and the
  red Disconnect button — then your goal, units (oz or mL), drink reminders, the bottle's
  lights, Health access, and a Debug area with the engineering tools.
* **`App/HidrateWidgets`** (iOS widget): the day's ring on the home screen, with one-tap
  amounts on the medium size, plus lock-screen accessory sizes.
* **`App/HidrateWatchApp`** (watchOS) and **`App/HidrateWatchWidgets`**: the same ring on
  the wrist with the day's drinks listed under it — swipe one away to delete it, tap the
  plus for the one-tap amounts — and a complication showing the ring with the number
  inside it.
* **`docs/PROTOCOL.md`**: everything known about the BLE protocol.
  **`docs/FIRMWARE.md`**: what changing the firmware would actually take.

## The widget, the watch and the complication

All three draw the same thing: today's total as a ring against your goal, and the amounts
from the app's log sheet as one-tap buttons. The watch app also lists the day's drinks
under the ring, and a swipe deletes one.

They share one small value, `HydrationSnapshot` — today's total, the goal, your unit, and
the day's drinks as amounts, times and where each came from — that the phone app writes to
the `group.com.rickybloomfield.HidrateTestApp` app group after every change, and pushes to
the watch over WatchConnectivity. Nothing else crosses the boundary, so the widget and the
watch never need HidrateKit, Bluetooth or Health.

A tap on the watch does not wait for the phone. It goes into a pending queue
next to the snapshot and counts toward the displayed total straight away; when the phone
app next runs it adopts those drinks into its history and writes them to Apple Health —
trying again at each catch-up if Health refused the write, as it can for an app woken in
the background — then echoes their ids back so the sender stops counting them itself. So a drink logged on
a watch out of range of the phone still lands, exactly once.

A tap on the widget runs in the phone app, which iOS launches in the background for it if
need be, so the drink is in the history and on its way to the watch as the widget redraws.
It used to run in the widget, which can reach neither Health nor the watch, and wait in the
same kind of queue for something else to launch the app. Over 26 days of one phone's log
the typical wait was about twenty minutes and the longest nearly six hours, and opening the
watch app ended it, because that asks the phone for the numbers: a complication that only
updated when you tapped it. Choosing where a widget's button runs needs iOS 27; before that
the queue is still how it works. The app hands the tap back as soon as the drink is adopted
and finishes with Health afterwards, because until it does the widget neither redraws nor
takes another tap.

A swipe on the watch is the same thing in reverse. The drink leaves the list and the total
at once, and a deletion request goes to the phone, which removes the drink from its history
and echoes the request's id back — the request's, not the drink's, because the drink's id
may already have been echoed when it was adopted, and that would have the watch treat the
deletion as done before it was. Until the echo, the watch keeps the drink hidden through
any snapshot that still lists it. The drink's Health sample follows separately: Health is
sealed while the phone is locked, which is where a phone in a pocket is when the request
arrives, so the phone writes the sample down as owed and takes it out when the phone next
unlocks or the app next catches up, leaving it out of every total in the meantime. (It used
to put the drink back when Health refused, which had a swiped-away drink reappear on the
wrist a moment later.) A drink tapped on the watch and swiped away before the phone has
taken it is simply un-tapped, and its queued transfer withdrawn — and the phone remembers
the deleted id, so a copy of the drink that overtook the deletion is not adopted after it.

Keeping the three of them agreeing takes three rules:

* **The phone publishes only when the numbers change.** Widget reloads come out of a daily
  budget. Republishing on every Health re-read and every scene change spent that budget on
  nothing, and then a real change had no reload left to spend.
* **The watch asks, rather than only waiting to be told.** When the watch app opens, or the
  phone comes back into range, it sends a message — which wakes the phone, has it catch up
  with Health and anything left in the widget's queue, and replies with the result.
* **A drink or a deletion from the watch goes out twice**, as a live message and as a
  queued transfer. The phone keys both by id, so arriving twice costs nothing, and
  arriving late does.

The circular complication takes its size from a gauge and everything else from us. A
complication's circle is not the size of its slot — measured off a photograph of a real
face, every system complication on it is a 45 pt circle with a 5 pt stroke, and none of
them fills the slot it sits in — and nothing inside a widget can be asked how big that
circle is. Filling the slot came out heavier than everything beside it. Measuring a gauge's
ideal size in the app and drawing to that came out a tenth of the size, because a gauge
reports about 50 pt of ideal size in an app and about 10 pt in a widget.

What works is what the first version of the view did: give a gauge a real label and let it
lay itself out. That was the right size; it was only white and had no pace dot, because a
gauge draws its own ring and takes its colour from the widget rather than from us. So the
gauge is kept for its layout and hidden, and the ring is drawn into it. Two things are
load-bearing: the gauge's label is an image and not an `EmptyView`, which is what collapsed
it to a dot, and there is no `fixedSize`, because that is the app's number and not the
widget's.

Past the goal the ring keeps going, in one shade the whole way round — it should read as
one ring that went further, not as a ring that started over. What separates the second lap
from the first is a soft shadow laid just ahead of its leading end. A shadow rather than a
second colour, because a watch face and the lock screen render a complication in a single
colour: a difference in brightness survives that, a difference in hue does not.

Every ring carries a tick showing where the day's pace says you should be by
now, spread evenly across the drink window from the reminder settings — ahead of the tick
you're on track, behind it you're falling back. The tick keeps time on its own rather than
moving only when a drink is logged: the widget and the complication carry a timeline entry
for each step it takes (a hundredth of the window, and never more often than every five
minutes), and the watch app and the phone's Today screen redraw it on the minute while
they're open. The complication has no room for a unit, so it shows
the number alone; whether that number is ounces or millilitres follows the app's setting. The phone spends a budgeted
complication transfer only when the number on the face would actually change.

The number inside a ring is sized for three digits and left there, rather than sized for
the ring and shrunk to fit: `minimumScaleFactor` only ever shrinks, so a font big enough to
need it at 103 did not need it at 52, and the number grew and shrank as the day went on.
The temperature in Weather's circle holds still, and so does this.

The home-screen sizes are dark whatever the phone's appearance, to sit with the widgets
they sit among. The lock-screen sizes are left to the system, which renders those itself.

## One question, one answer

How much water was drunk on a given day is asked in three places — Today, a day opened
from Progress, and the row in the day list — and for a while they answered differently.
The row read a HealthKit statistics collection query; the others summed the samples. On a
real account the collection query came back with exactly the day's samples *minus the ones
this app had written*: two days checked, each short by precisely our own contribution,
while a sample query over the same window returned all of them. Whatever the cause, the
lesson stands on its own — `dailyTotalsML` now buckets the samples itself, so every screen
is answered by one query under one rule.

`AppState.dailyTotals(days:)` adds the drinks this app holds that never reached Health, the
same as a single day does, so a failed write cannot put a row out of step with the day it
opens either.

## Keeping up while nothing is on screen

Five things wake the app, and each ends in the same place — republish the snapshot, reload
the widget, push to the watch:

* **CoreBluetooth restoration.** The client is created with a restore identifier, so iOS
  relaunches the app when the bottle reconnects and hands the peripheral back.
* **A drink from the watch**, delivered by WatchConnectivity even if the phone was asleep.
* **A tap on the widget**, whose buttons run in the app (from iOS 27).
* **Water logged in Health by another app.** Background delivery is enabled on the water
  type, so the observer fires without the app being open.
* **A background refresh**, roughly every fifteen minutes when iOS feels like it, which
  adopts anything left in the widget's queue, prods a stalled bottle connection, and
  re-reads Health.

All of them need `AppState` to exist before any view does, so it is a single instance built
by the app delegate at launch rather than by the first view. The watch app does the same
with its `WKApplicationDelegate`: the phone link is listening from launch, so a snapshot
pushed for the complication is taken in the background instead of waiting for someone to
open the app.

None of them may wait on Health where the app can't afford to. Health lives in another
process, and asking what this app is allowed to write, which reads like looking up a
property, blocks until that process answers. One morning it was crashing over and over on a
question from a different app, and this one, which asked on the main thread at launch and at
every catch-up, was killed by iOS for not responding, five times in two minutes and four of
them on its launch screen. So `HealthKitWaterLogger`
asks on a queue of its own, and the app opens on the answer it had last time. With Health
away you can still log, correct and delete drinks; they are written when it comes back, each
once however many times the app tried meanwhile, and one that was corrected or deleted while
its write was stuck is put right in Health afterwards. The rings for the week and the streak
wait for it.

That holds when the app closes before Health is back, too. Each drink records, as it is
logged, whether it is meant for Health, and any that is and isn't there is written at the
next catch-up. The app used to try again only for a write that had failed, and one still
waiting when the app went away hadn't, so four drinks logged one morning while Health was
down stayed out of it. Before writing a drink again it asks Health for a sample carrying that
drink's id, since the earlier write can have landed without the app hearing of it; that
sample is taken over, or removed if the drink has been corrected since. It waits for the
phone to be unlocked, because Health can't be asked while it is locked.

A background refresh that iOS calls time on is ended there and then, whatever it was still
waiting for. The watch app has a limit of its own: it lets go of a delivery it is holding
after 12 seconds, because watchOS kills it at 15.

The link itself is believed only as far as CoreBluetooth confirms it. When the bottle
turns up under a new address, the pending connect to the old one is cancelled, and the
callback reporting that cancel can arrive minutes later or never. For a while a flag set
for the cancel outlived it, and the next real disconnect of the live session was taken for
the cancel and swallowed: no reconnect issued, and the page saying "Connected" all night
with nothing behind it, which is what 21:58 to 06:13 on the night of 13 September looked
like. A cancel is now remembered by the address it was for and only ever honoured for a
connect that never completed; a live session's link dropping is handled as one however it
is reported. Once a minute, alongside the keep-alive, the client also checks
CoreBluetooth's own view of the peripheral, and a session still marked active on one that
is no longer connected is recovered as if the link had just dropped. A relaunch no longer
re-aims the connect at the address saved last time when a scan has already found the
bottle under a fresh one, either, which cost one reconnect 27 seconds. And every launch
writes whether it began in the foreground — someone tapped the icon — or the background,
which is the system's doing, so the log can say whether CoreBluetooth is relaunching the
app for the bottle at all.

The widget's timeline asks to be woken hourly and at midnight, but a wake is only a
request, and a watch face runs out of them. So nothing the clock alone changes waits on
one: the midnight rollover and a day of pace-tick positions are already entries in the
timeline, and the hourly wake is a safety net for a day when the app never runs.

## More than one bottle

Settings opens on the bottles you own, and **Add Bottle** appends to the list. Each row opens onto everything
about that bottle: what's in it, when it was calibrated, its model, firmware and serial,
a name you can give it, and the two ways of being done with it — Forget This Bottle, and
a red Disconnect at the bottom that stops the app connecting to it until you tap Connect
again.

Exactly one bottle is in use at a time, marked **Active** in the list, and the app picks
it: the closest one. Everything about that is per bottle — a bottle's calibration, its
level and the baseline the tracker measures against live under its own keys, and switching
points the model at another set of them, because a reading is only meaningful through the
calibration of the bottle it came from. The bottle carried over from before there was a
list keeps the keys it already had, so nothing about it is lost.

The identity a bottle is filed under is its **advertised name** (`h2oDB618BB`), not its
CoreBluetooth identifier: a PRO 2 changes its Bluetooth address every quarter of an hour,
so the identifier is only ever the address it happened to be wearing. The address is kept
alongside as a hint and replaced whenever the bottle turns up under a new one.

### Which one is closest

Radio strength stands in for distance, and it is a noisy stand-in: two bottles on the same
desk trade places several times a minute, and every trade would cost a disconnect, a
handshake and a hole in the weight stream. So `ProximitySelector` makes a challenger earn
it. It has to be heard **8 dB louder**, keep that lead for **30 seconds**, and wait until
the bottle in possession has had a **two-minute turn**. Two bottles the same distance apart
therefore never trade — the margin is never met — while one you actually pick up takes over
within half a minute. A bottle that has gone quiet for three minutes hands over at once,
with no margin and no waiting, and one you pick by hand gets a full turn before the radio
is allowed to change its mind.

Hearing the other bottles takes a scan, and a scan costs battery, so it is duty-cycled:
six seconds of listening every forty-five, and only when there is more than one bottle to
choose between. The connected bottle stops advertising, so it can't be heard that way —
it is asked directly with `readRSSI()` at the top of each window, which is the only reading
comparable with the ones that are still advertising.

CoreBluetooth allows one scan at a time and three things want one — the Add Bottle sheet,
a reconnect chasing an address change, and this — so the client holds them as a set of
purposes and the widest wins. Only the sheet asks for repeat advertisements, because only
it is showing live signal strength; the other two get one sighting per scan, which is far
less radio and far less log.

## Calibration, and the zero that won't sit still

Two numbers describe the bottle's scale: how many raw units a millilitre is worth, and
where empty sits. Only the first is stable. Measured across a morning's session log, the
resting reading drifts about **5 mL a minute** while nothing is happening, and it changes
sign — it ran +3 mL/min before the bottle was emptied and −5 to −9 mL/min for an hour
afterwards, decaying as it went. That is load-cell creep after a change in weight, not
noise, and it means an absolute calibration is stale within the hour.

So the app stops treating a full calibration as the fix for drift:

* **Re-zeroing keeps the scale and moves only the empty point** — `rezeroed(toEmptyRaw:)`.
  A drink measured before a re-zero measures the same after it, because only the origin
  moved, so the tracker carries on uninterrupted.
* **Only a person moves the zero.** The bottle's page has two overrides, **Empty** and
  **Full**, each behind an alert that says what it will do. Empty sets the zero at the
  reading in hand. Full sets the level to the bottle's capacity and moves the zero so the
  reading in hand means exactly that — given the scale, a full bottle says where empty
  sits as surely as an empty one does. Neither is a calibration, and neither re-dates one:
  the page said "Calibrated just now" after every move of the zero, which is how moving
  it looked like calibrating.
* **Empty offers to log what was left.** A bottle marked empty while the app still
  believed water was in it usually means the drink that emptied it measured short — the
  load cell reads high for the first minutes after a big unloading — so the alert offers
  to log that remainder as a drink. It never does so unasked.
* **Drift is internal.** Readings below empty are where a sunk zero puts an empty bottle,
  and they are tracked like any others: the tracker measures differences, so a drink
  taken from a bottle that reads under nothing still reads as a drink, and a relaunch
  picks the tracker up wherever it was. Nothing moves the zero on its own. The app used
  to, whenever readings sat below empty for a while, and that is how one evening's zero
  ended up 788 mL below where the bottle rested by morning: the reading sinks for an hour
  after an emptying and comes back up overnight, and a zero that only ever follows it
  down reads a full bottle as three.
* **A drink is at most what the bottle held.** The believed level caps every drink. A
  drop past it is the zero sinking, or a hand taking some of the weight off the sensor,
  and a bottle believed empty has nothing to give — but only where the scale agrees it
  was empty. The believed level moves only by what was measured, so a refill read small
  through a drifted zero leaves it low, and left at nothing it cancelled every drink
  after it: no drink was logged, so no refill was ever needed to explain one, and the
  bottle went quiet for good with nothing in the log to say why. 20 September ran that
  way from noon — a 67 mL drink cancelled, a 260 mL one cut to 169, a 408 mL one read as
  the bottle off its sensor, and 5.7 oz recorded for a day of two bottles. So where the
  scale watched water leave a bottle it had resting above empty, the belief is the
  account out of step: the drink stands, cut down to no more than the scale said was
  there, and the belief restarts from that. Replayed over 18–20 September, that turns
  two logged drinks into five and 426 mL into 747, every one of them a drop the tracker
  had already measured and then thrown away.
* **A drink is a drop between two resting readings, less what the zero could have done
  in between.** Seconds apart in one connection, that is one interval of creep, and the
  drop is logged as it is. Across a gap — the bottle out of range for a workout, asleep
  for an hour, carried around in a hand, the app relaunched — the zero may have
  wandered, so the drop has to clear an allowance that grows with the gap, 20 mL plus
  2.5 mL a minute, and what is logged is the drop less what the zero typically manages,
  half a millilitre a minute. Half an hour away is a 95 mL allowance: a bottle drunk
  empty during a workout is logged when it comes back — on 14 September, with the phone
  out of range from 08:01 to 08:30, it had been 4.9 oz and a manual Empty — while the
  20–75 mL the zero slides during an hour's sleep is not, which is what once logged
  four drinks in a night from a bottle nobody touched. Over a whole night the allowance
  grows past anything the bottle holds and nothing is measured at all. Where the two
  resting readings were seconds apart the drink is exact; across a gap it is marked as
  an estimate, dated to the middle of the gap, and can be corrected. Pouring the bottle
  out reads exactly like drinking it, so a wash logs a drink of what the bottle held;
  that row is there to delete. The level the app carries is still the backstop: it caps
  every drink at what was in the bottle, and it is what Empty offers to log if a drink
  was missed all the same.

The zero also creeps *upward*, so the scale can read more than the bottle holds. The
bottle's page says so and points at the fix: Full, if it is, or Empty once it is.

Calibrating itself is two numbered steps — empty, then full — each with one button, and it
saves the moment both readings are in and make sense. The raw units, the span and the
scale that used to be on that screen are diagnostics rather than instructions, and they
have moved to **Settings → Debug → Calibration**.

## Picking the bottle up

The bottle in a hand, on its side, or with the puck out of it reads about its own weight
under empty — some 500 mL on the 21 oz — whatever it holds, and setting it back down is a
change of nothing. The tracker calls such a reading *handled*: no drink, no refill, the
baseline held where the bottle last rested, and nothing measured until it rests again.
Three tests catch one, and any of them is enough. The reading sits further under empty
than a sunk zero could put a resting bottle (450 mL). It sits further under the baseline
than the bottle's contents and a margin for the zero sinking could account for (what the
app believes is in it, plus 350 mL) — which is what tells a lifted bottle from an emptied
one, since an emptied bottle can only have lost what it held. Or, between readings seconds
apart, it moved more than the bottle holds, which water cannot do in seconds.

A reading off the sensor is never adopted as the baseline, however long the bottle stays
in the hand. It used to be, after a minute, and a bottle carried off and drunk from on the
way then had its drink measured from nowhere; now the baseline holds at the last rest, and
wherever the bottle next comes to rest is measured against it over the whole stretch, with
the gap's allowance for drift. Half an hour of such readings, though, is not a hand: the
zero has moved for good — the puck re-seated after a wash, most likely — and the baseline
is forgotten, so that the next resting reading starts afresh with nothing logged.

Nothing is measured until the bottle has rested: half a minute of readings that each sit
within a few millilitres of the last. A bottle pushed down reads a refill's worth higher
for as long as the hand is on it, and a bottle lifted and set straight back down reads a
drink's worth lower for a moment; neither rests, and neither is anything. On the evening of
15 September a bottle being played with read +579 and then −579 a minute apart, a refill
and a drink of the same water, and a set-down picked straight up again was a drink of 84.
A real refill or drink stays, and is logged half a minute after the bottle is set down.
That is the one thing the scale cannot see through: a bottle set back down while the load
cell is still relaxing from a push can read a couple of hundred millilitres lower and stay
there, and that is logged as the drink it looks like, to be deleted.

What falls between "off the sensor" and "an ordinary sip" is a drop of half a bottle or so
that still looks plausible — and those are held back and only logged once they have stayed
down for a minute. A bottle that was only carried comes back long before that; water that
was drunk never does. Ordinary sips are logged the moment they are seen: it is only drops
past half the bottle that wait, and they are rare.

The one thing that shape cannot separate is drinking half the bottle and refilling it to
the same level inside that minute, which is a lift as far as the scale is concerned; that
drink is dropped and has to be logged by hand. It is the right way round to be wrong. A
missed drink is visible and can be added; an invented one is written to Apple Health
without anyone being asked.

This is worth the machinery because of what one lift did on 4 September. The bottle was
picked up at 13:28 and held for two and a half minutes; every reading came back 1 117 mL
below where it had been resting, which is the weight of the bottle and its water and not a
possible amount of drinking. The old code discarded each of those readings as "lifted" and
then handed the same readings to the automatic re-zero, which found three of them, 45
seconds apart, below empty — and moved the zero onto a bottle that was in the air.

From that moment the scale read about 1 100 mL in a 621 mL bottle. Every reading was wrong
by the weight of the bottle, and nothing said so. Being permanently past the fill line,
each 15 mL of ordinary upward creep counted as topping the bottle off, ratcheting the
baseline from 804 mL to 1 209 mL over the afternoon. And the next two lifts — the bottle
picked up by its lid, at 17:17 and 17:22 — measured drops of 737 mL and 735 mL against
that baseline, which the app logged as drinks and wrote to Apple Health as 24.9 oz each.

Replaying that session log through the rules above produces neither the re-zero nor either
drink, and leaves every real drink of the previous two days standing. Three more phantoms
of the same shape (531 mL, 598 mL, 763 mL) and a second corrupting re-zero go with them.

## The level the app shows

Not the one on the scale. The scale's zero creeps by hundreds of millilitres an hour, so
the app carries a level forward instead: it starts from a known point and moves only when
the tracker reports a drink or a refill. Differences are taken over seconds, where creep
is nothing, so the displayed level holds still while the bottle does.

It comes back into step at three moments: **Empty** or **Full** on the bottle's page, and
adding most of a bottleful in one go, which sets it to full — the water had nowhere else
to go, so that is the one refill whose result is known from a difference alone. A smaller
top-up only adds what went in.

Between those, a missed event leaves it out of step, and the bottle's page shows what the
scale says alongside it once the two differ by more than 20 mL.

Deleting a drink the bottle logged puts its water back, since a deleted drink was usually
never one — unless the level has been set outright since, by one of those moments or a
recalibration, which already counted whatever was in the bottle; the model keeps the time
of the last such reset for exactly this comparison.

## When the level reads below empty

The bottle's scale drifts: over days its zero creeps down, so the raw reading can sit
*below* the calibrated empty point while there is still water in it. The conversion is
deliberately unclamped inside `HidrateKit` — drink detection wants the real number, and
a little negative is ordinary noise — but nothing shown to a person uses it any more.
`clampedLevelML` is what the app displays, and when the reading is genuinely under empty
the bottle's page says by how much and points at Empty.

The level the app shows before the bottle reconnects is stored as the last settled *raw*
reading rather than as millilitres. Recalibrating then reinterprets it instead of
invalidating it, and a bottle whose zero has drifted — which, before every reading was
tracked, meant nothing counted as settled — still leaves something to draw. Both of those
used to end the same way: an empty bottle on the Today tab until the bottle reconnected.

## The bottle's light

The bottle only lights up for three things: a drink the app logged, reaching the day's
goal, and — off by default — its own scheduled glow reminders, which the firmware runs
from the slot table written during the connection handshake.

It used to light up on every connect as well: a blue flash and then its red *error*
preset, some seconds to a minute after the handshake, four times an hour for nothing.
The handshake replays the official app's initialisation, and two of its debug commands,
`40` and `41`, are what start the firmware's after-connect routine: that pair of lights,
plus fifty seconds of weight reports every two seconds instead of every fifteen. They
were found by bisection — relaunching the app with parts of the init left out, one
relaunch per test, and reading back the bottle's light-activity characteristic, which
announces `01` for blue and `03` for red as they play — and they are not replayed any
more. The bottle now reports every fifteen seconds from the moment it connects, which is
what it did for the rest of every session anyway, and the first settled reading arrives
just as soon as before.

The client still writes the off byte (`0x00`) as soon as the handshake finishes, or the
green glow (`0xB4`) with **Settings → Bottle light → Glow when connected** turned on. The
three lights above all happen after that point, so none of them are affected.

Settings offers the three lights and nothing else. The colours are firmware presets and
picking between them is a thing to test rather than a thing to set, so the list of them —
each firing on the connected bottle when tapped — is in **Settings → Debug → Light
patterns**, along with the raw byte for the drink light. The same screen can leave
parts of the init out on the next connect, for the next such hunt.

## When a drink goes missing

Every settled reading now gets a line in the session log when there is anything to say
about it — the first of a session, one taken with no baseline to compare against, one
below empty, one that was handled, a drink cut down to what the bottle held, or one
that caught the believed level saying empty over a scale that was not. A drink that is
silently dropped otherwise leaves no trace at all, which made the first real report of
one take a log dump and a lot of arithmetic to explain.

Two things were dropping them. One was the attempt to reconstruct a drink taken while
the bottle was away, from the level saved before the disconnect: its drift correction
assumed the resting reading falls 15 mL a minute, which over the bottle's usual
quarter-hour disconnect subtracted 225 mL from any observed drop and corrected the
drink out of existence; corrected to 3 mL a minute it then logged the zero's overnight
slide as drinks instead. For a week after that nothing across a gap was measured at all,
which was the other extreme: the bottle is out of the phone's sight for most of the day —
it changes its address every quarter of an hour, the link times out whenever a wall is in
the way, and it sleeps — so most drinking happened in gaps, and a bottle drunk empty
during a workout came back with nothing logged and the app still believing it full. The
rule now is the one under "Calibration" above: a drop across a gap is a drink once it
clears an allowance for what the zero could have done in the time, logged less what the
zero typically does.

The other is worse and quieter. CoreBluetooth relaunches this app when the bottle
reconnects, and that often happens while the phone is locked — where its stored
preferences read back empty. The app then comes up with no calibration, and `trackLevel`
returns at its first guard: the level looks right on screen but every reading is dropped
and nothing is ever logged. `reloadPersistedStateIfNeeded()` re-reads what was missing
when protected data becomes available, when the app comes forward, and on every
background refresh.

## The water

The bottle on the Today tab holds an animated water surface: a one-dimensional
heightfield whose columns are coupled to their neighbours (so ripples travel), pulled
toward an equilibrium that follows the device's real gravity vector, and damped. The
surface stays perpendicular to gravity and preserves volume at any angle, so turning the
phone pools the water against the side or the cap, tapping ripples it, and it drains
smoothly as you drink. It's a stylised model tuned to feel like water, not a fluid solver.

## The opening

The app opens on the drop from its icon, empty, drawn by the launch storyboard while the
process starts; `LaunchSplash` then takes over on the same background with the same drop in
the same place, so nothing jumps. Water wells up inside it, the name arrives, and once the
Today tab underneath has appeared the drop opens like an iris onto the app. The splash keeps
time by the frames it actually draws, each step capped at a thirtieth of a second, so the
main thread's startup work holds the water still rather than making it leap when frames
resume. Reduce Motion gets a flat fill and a plain fade instead of the zoom.

## Quick start (iOS app)

```bash
cd App && xcodegen generate && open HidrateTestApp.xcodeproj
```

This builds the app, the widget, the watch app and the complication. Run on a real iPhone
(CoreBluetooth does not work in the Simulator). Before connecting, force-quit the official
Hidrate app: the bottle only accepts one connection.

1. **Settings → Bottles → Add Bottle**, tap your `h2o…` bottle. Add as many as you own;
   the closest one is the one in use.
2. **Settings → your bottle → Calibration**: take the empty reading (dry, lid on, on a
   table), then the full one. It saves itself and the bottle glows green.
3. **Settings → Allow Health access**, set your goal and units. The reminder window's
   **From** and **Until** times set the day's pace: reminders are only sent when you're
   behind it, and the tick on every ring marks it.
4. Long-press the home screen to add the **Hydration** widget, and add the complication
   from the watch face editor.
5. Drink and set the bottle down. The drop is logged, written to Health, and the bottle
   glows blue. The Today tab's bottle drains to match.

## Releasing to TestFlight

```bash
tools/release/release.sh --notes "What changed since the last build"
```

It generates the project, archives it with the next build number, uploads the app, widget,
watch app and complication together, and sends them to the **TestFlight Internal** group.
`--help` lists the ways to stop partway. Xcode has to be signed in to the team, which is how
the build is signed; the upload uses an App Store Connect API key named in
`tools/release/asc.env` (copy `asc.env.example`; git ignores the real one).

The script can't make the app's record in App Store Connect, because Apple's API doesn't
allow it. The first build goes up by hand, which creates it:

1. `tools/release/release.sh --archive-only`
2. In Xcode, **Window → Organizer → Archives**, choose the archive, then **Distribute App →
   App Store Connect**.
3. `tools/release/asc.py internal-group --bundle-id com.rickybloomfield.HidrateTestApp
   --group "TestFlight Internal" --tester <email>`, with the variables in `asc.env` exported.

## Quick start (Mac CLI)

```bash
swift build && .build/debug/hidrate-cli scan
.build/debug/hidrate-cli monitor
```

The first run prompts for Bluetooth access for your terminal app.

## Using the SDK in another app

```swift
import HidrateKit

let model = HidrateBottleModel()           // @MainActor, @Observable
model.calibration = BottleCalibration(emptyRaw: 35880, fullRaw: 36690, capacityML: 621)
model.onLevelChange = { event in
    if case .drink(let ml, _, _) = event.change {
        Task { try await HealthKitWaterLogger().logWater(milliliters: ml, at: event.date) }
    }
}
model.startScanning()
// when a bottle shows up in model.bottles:
model.connect(model.bottles[0])
```

Lower level: `HidrateBottleClient` exposes `events()` as an `AsyncStream<BottleEvent>`
plus raw `read/write/setNotify` for exploration.

## Tests

```bash
swift test
```

## Troubleshooting a session

The app writes every event to `Documents/hidrate-session.log` inside its container.
Export it from **Explore → ⋯ → Share session log**, or, if Xcode installed the app rather than
TestFlight, pull it over USB:

```bash
xcrun devicectl device copy from --device 00008140-000A7DD422D8801C \
  --domain-type appDataContainer --domain-identifier com.rickybloomfield.HidrateTestApp \
  --source Documents/hidrate-session.log --destination ./hidrate-session.log
```

If the bottle disconnects and stays in "Connecting": the bottle only advertises while no
central is connected, so first make sure the official Hidrate app is force-quit (it
reconnects in the background otherwise). Lifting the bottle or opening the cap usually
wakes it up. **Retry now** cancels the pending connect and issues a fresh one.
