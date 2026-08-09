# APM Tracker

Live actions per minute for World of Warcraft, plus a per-fight history with an
APM curve and a spell timeline.

The number on screen answers "what am I doing right now". The history answers
"how was that pull", and the timeline shows where in a fight the rate went up,
went down, and which spell went where.

## What counts as an action

APM means nothing until this is written down, because two addons that count
differently produce two different numbers. This one counts:

- One action is one successfully completed cast by you.
- Instants and hard casts both count, on or off the global cooldown.
- Auto-attacks do not count. A swing is not a keypress.
- Failed and interrupted casts do not count.
- A channel counts once, at its start.

The definition is in the addon as well, under `/apm what` and on the minimap
tooltip.

Some spells fire a completed-cast event without the player pressing anything.
There is no built-in list of those, because guessing at it produces a wrong
list that silently undercounts. Instead, `/apm spells` prints every spell that
produced an action this session, most used first, and anything in there that
you never pressed goes on the denylist with `/apm ignore <id>`.

## Installation

Copy the `APMTracker` folder into
`World of Warcraft/_retail_/Interface/AddOns/` and restart the client.

## The display

A draggable readout with two figures. The big one is either the live rolling
window or the running average of the current fight, whichever you pick; the
other is shown small beside it. Live moves constantly and tells you what you
are doing at this second. The average settles, and is the one worth comparing
between pulls.

The colour of the number is yours: a fixed colour, your class colour, or a
colour that follows how high the APM is, with two thresholds you set.

Right-click the display for lock, background, colour, and the timeline.

## Windows

Three views, one per tab.

| Tab | Shows |
|---|---|
| Fights | Every recorded fight, newest first, with the one in progress on top |
| Timeline | One fight: its APM curve over time, and a row per spell showing every cast |
| Trend | The last 30 fights as bars, click one for its timeline |

The timeline chart and the spell rows share one horizontal range, so a spike in
the curve sits directly above the casts that caused it. Scroll over the chart
to zoom around the cursor, shift and scroll to move along the fight, or drag.
The height scale always comes from the whole fight, never from the visible
slice, so a quiet stretch keeps looking quiet when you zoom into it.

A fight in progress is drawn live and keeps updating while it runs.

The window has a Clear history button that deletes every stored fight for the
current character, after asking. Other characters are left alone.

## Segmentation

APM without a defined window is meaningless, so there are three, and they
answer different questions.

| Window | Answers |
|---|---|
| Rolling | What am I doing right now |
| Combat | How was that pull |
| Encounter | How was that boss |

Combat drops and re-enters constantly on dungeon trash, so segments separated
by less than five seconds are merged into one fight. Casts that happen during
that gap belong to neither fight and are counted in neither. Boss kills and
wipes are stored apart, because a ninety second wipe and a ninety second kill
are not comparable.

## Commands

| Command | Description |
|---|---|
| `/apm` | Toggle the display |
| `/apm mode` | Swap the big number between live and average |
| `/apm timeline` | Open the timeline of the current fight |
| `/apm history` | Open the fight history |
| `/apm lock` | Lock or unlock dragging |
| `/apm bg` | Toggle the background |
| `/apm avg` | Toggle the second figure |
| `/apm color` | Open the colour picker |
| `/apm color 255 128 0` | Set the colour, also accepts `ff8000` |
| `/apm color class` | Follow the class colour |
| `/apm color apm` | Colour by how high the APM is |
| `/apm window 10` | Length of the live window in seconds |
| `/apm scale 1.2` | Size of the display |
| `/apm what` | What this addon counts as an action |
| `/apm config` | Open the settings panel |
| `/apm reset` | Clear the live window and the session |
| `/apm test` | Run the in-game test suite |

Diagnostics: `/apm dbg` prints the raw inputs and the resolved figure,
`/apm spells` lists the spells seen this session, `/apm size` reports what is
stored and roughly what it weighs, `/apm force` feeds synthetic casts in so the
display can be checked without waiting for a fight.

Cleanup: `/apm purge` drops this character's history, `/apm purge others` drops
every other character's, `/apm purge all` drops the lot.

## Settings

Reachable via ESC, Options, AddOns, APM Tracker.

| Setting | Default | Description |
|---|---|---|
| Show the display | on | The live APM readout |
| Big number | Live | Whether the large figure is the rolling window or the fight average |
| Lock the display | off | Stops the display being dragged |
| Background | on | Dark box behind the number |
| Show the label | on | The word APM next to the number |
| Show the second figure | on | The other of the two figures, small, beside the big one |
| Only show in combat | off | Hide the display out of combat |
| Font size | 22 | Size of the number |
| Scale | 1.00 | Overall size of the display |
| Background opacity | 0.45 | How solid the box behind the number is |
| Live window in seconds | 10 | How far back the live number looks |
| Shortest fight to keep | 10 | Fights shorter than this are not recorded |
| Colour of the number | One colour | Fixed, class colour, or by how high the APM is |
| Low / high threshold | 30 / 60 | Where the colour changes, in the third mode |
| Record fight timelines | on | Keep every cast so the timeline can be drawn |
| Fights that keep a timeline | 20 | Older fights keep their summary and drop the detail |

## Stored data

History is saved per character in an account-wide table, and it is capped so it
cannot grow without limit. Five hundred fights per character, of which the
newest twenty keep their full timeline; older ones keep their summary row. A
fight with more than two thousand casts keeps no timeline at all, because half
an hour of merged trash cannot be read off a chart that narrow anyway.

In practice a character levels off at roughly 130 KB and stays there. `/apm
size` shows the actual figures, per character, along with the caps in force.

## Tests

`/apm test` runs the in-game suite: ring buffer, cast capture, segmentation and
the merge gap, history caps, storage bounds, the APM curve, the spell
breakdown, timeline zoom, colours and formatting.
