# fac's feature map

Every feature fac has, how to play it in a minute, and the golden cases
that test it. A worker who lands a feature adds or updates its section
here; a lead uses the map to see what a change touches and to play those
features together on main before wrapping up with that worker.

`zig build e2e` checks this file in two ways. Every case in
`tests/e2e/cases.zon` must be listed on exactly one `Cases:` line, so a new
case cannot land without its feature. And every block under `<!-- golden:
<case> -->` must match that case's golden file, so each "Play it" here is
what fac really prints.

## How to play a feature

Build fac (`zig build`), then start each feature in a new, empty folder,
since `fac state` writes `fac.state` in the current folder. Run the `$`
lines in order, with `./zig-out/bin/fac` (or the full path) in place of
`fac`. A `...` stands for output left out here. The commands work the same
in a Linux shell and in PowerShell.

## The gate before wrapping up with a worker

1. List the features the worker's commits touch: the sections whose cases
   or code paths changed (`git diff --stat <base>..main -- tests/e2e src`).
2. On main, after the worker pushed, run `zig build verify`.
3. Play each touched feature here, and then the playthrough at the end,
   reading the output as a player would. Two features that meet, such as
   names and unlock, or a built line and a plan, are played one after the
   other in the same folder.
4. Anything that reads wrong goes back to that worker before it wraps up.

`docs/review.md` says what a reviewer looks for in the same change.

## Help and version

fac describes itself: text help for people, and `help --json` for agents,
both from the same table in `src/cli/cli.zig`.

<!-- golden: help-json -->
```text
$ fac help --json
  "name": "fac",
  "usage": "fac <command> [<name or key>] [flags]",
...
```

`fac help <command>` is one command's help: its usage, what it does, the
flags it takes, and for `map` and `design` how fac-view's window works.
A group, such as `state` or `layout`, lists its commands. fac-view's own
`--help` points here.

<!-- golden: help-map -->
```text
$ fac help map
Usage: fac map [flags]
```

Cases: `help`, `help-no-args`, `help-flag`, `version`, `help-json`, `version-json`, `json-before-command`, `help-map`, `help-design`, `help-group`, `help-topic-json`, `help-unknown-topic`

## Items

Look up an item: its form, sink points, the recipe fac uses by default,
and every recipe that makes or uses it.

<!-- golden: item-iron-plate -->
```text
$ fac item iron plate
Iron Plate (Desc_IronPlate_C)
Form: solid   Unit: items   Sink points: 6
...
By default: made by Iron Plate, in a Constructor.
```

A recipe MAM research unlocks counts as standard, since it needs no hard
drive, though the game marks it alternate: Compacted Coal is made on
purpose only by such a recipe, and fac picks it by default.

<!-- golden: item-default-mam-research -->
```text
$ fac item compacted coal
Compacted Coal (Desc_CompactedCoal_C)
...
By default: made by Alternate: Compacted Coal, in a Assembler.
```

Cases: `items`, `item-iron-plate`, `item-water`, `item-no-sink-points`, `item-json`, `item-default-byproduct`, `item-default-unmade`, `item-default-mam-research`

## Recipes

List recipes by machine, product, input, or alternate, and read one
recipe's rates per cycle and per minute.

<!-- golden: recipe-iron-plate -->
```text
$ fac recipe "iron plate"
Iron Plate (Recipe_IronPlate_C)
Standard production recipe in a Constructor. Cycle: 6 s. Power: 4 MW.
...
  Iron Ingot  items  3          30
...
  Iron Plate  items  2          20
```

Cases: `recipes`, `recipes-machine`, `recipes-produces`, `recipes-consumes-alternate`, `recipes-json`, `recipes-unknown-machine`, `recipe-iron-plate`, `recipe-fluid-alternate`, `recipe-variable-power`, `recipe-no-inputs`, `recipe-json`, `recipe-default-for-two`, `recipe-unpackaging`, `recipe-conversion`, `recipe-byproduct-recovery`, `recipe-event`

## Machines

List manufacturers and extractors, and read one machine's power, its size
(the box it takes, from the official wiki), the milestone that unlocks it,
and the recipes it makes.

<!-- golden: machine-constructor -->
```text
$ fac machine constructor
Constructor (Build_ConstructorMk1_C)
Manufacturer. Power: 4 MW.
Size: 8 x 10 m, 8.5 m tall.
Unlocked by: tier 0, HUB Upgrade 3.
...
Makes 48 recipes:
```

Cases: `machines`, `machines-json`, `machine-constructor`, `machine-extractor`, `machine-json`

## Names, initials, and did-you-mean

Every lookup takes names loosely ("iron plate", "Iron-Plate"), then
players' initials ("hmf", "acu"), and when nothing matches, suggests near
misses. Ambiguity is always reported, never guessed. This is the part of
fac most worth a careful review: see `docs/review.md`.

<!-- golden: item-initials -->
```text
$ fac item acu
Adaptive Control Unit (Desc_SpaceElevatorPart_5_C)
```

<!-- golden: error-initials-ambiguous -->
```text
$ fac item sp
fac: 'sp' matches 3 items:
  Smokeless Powder (Desc_GunpowderMK2_C)
  Smart Plating (Desc_SpaceElevatorPart_1_C)
  Steel Pipe (Desc_SteelPipe_C)
```

<!-- golden: error-unknown-command-near -->
```text
$ fac recipies
fac: unknown command 'recipies'
Did you mean:
  recipes
```

Cases: `item-not-found`, `item-typo`, `plan-initials`, `item-initials`, `error-initials-ambiguous`, `state-unlock-initials`, `error-unknown-command-near`, `error-unknown-flag-near`, `error-json-not-found`, `error-json-ambiguous`

## Resources and the map

Raw resources with their nodes and wells by purity, and the map's nodes
with positions in meters, filtered by resource or by distance from a point.

<!-- golden: nodes-near -->
```text
$ fac nodes --near "-104,000 / -203,000" --within 400
Distance  Resource  Purity  Site  Fastest extractor  Per minute  Position             Height  Id
326.44    Uranium   impure  node  Miner Mk.3         120         -132,772 / -187,579  46,528  BP_ResourceNode632
```

Cases: `resources`, `resources-json`, `resource-iron-ore`, `resource-nodes-and-wells`, `resource-water`, `resource-json`, `resource-not-raw`, `resource-not-found`, `nodes`, `nodes-resource`, `nodes-near`, `nodes-near-a-well`, `nodes-near-json`, `nodes-none-near`, `nodes-not-raw`, `error-within-without-near`, `error-bad-near`, `error-json-not-raw`

## Layouts

Set machines out at their real size: in a row, a grid, or a pair of rows
facing across an aisle, on one floor or several. fac says the floor the
layout takes, the 8 m foundations under it, and whether any machines
overlap (exit 1 when they do).

<!-- golden: layout-overlap -->
```text
$ fac layout row constructor 3 --pitch 6
Constructor (Build_ConstructorMk1_C)
A row of 3, at yaw 0.
Each: 8 x 10 m, 8.5 m tall.
Pitch: 6 m; the least that fits is 8 m.
...
Overlapping: 1 and 2, 2 and 3.
...
fac: 2 pairs of machines overlap; the least pitch that fits is 8 m
```

Cases: `layout-row`, `layout-row-json`, `layout-row-yaw`, `layout-row-pitch`, `layout-overlap`, `layout-overlap-json`, `layout-grid`, `layout-pair`, `layout-floors`, `layout-not-found`, `error-layout-no-subcommand`, `error-layout-no-count`, `error-layout-zero`, `error-layout-too-many`, `error-layout-bad-yaw`, `error-layout-bad-pitch`, `error-layout-bad-aisle`, `error-layout-bad-floors`, `error-layout-aisle-on-row`

## Floor plans

Lay a plan out as a floor plan, like a circuit: each step a block of its
machines in one row, with a manifold for each item down its input side and
its output side, and belts between blocks like traces. What the floor
needs comes in on one side (`--in`, default west) and what it makes leaves
by another (`--out`, default east): the same side, opposite sides, or a
corner. Blocks are ordered to cut crossings and packed into a rectangle.
A byproduct fed back to an earlier step loops back against the flow, so
the floor is not a tree. Rough by design: ports are sides only, one row of
machines a block, and a cell is a 2 m belt lane. It lays out a plan that
does not fit your state too, and says so.

Each floor has a score, in cells, lower is better: the cells belts take,
the open cells inside its rectangle, and a cell for each turn a belt
makes. Once the blocks stand, fac lays each belt again with as few turns
as the other belts leave room for, never crossing more belts than it did:
long belts run on one row, and the one-cell jogs at block ports go. Then rows and columns that only belts cross go, and blocks move up or down their column where that lines their belts up. fac lays the blocks out two ways,
each as near the input side as it goes and each as near what it feeds as it
goes, and keeps the lower score; the ports stay on the sides you picked.

<!-- golden: layout-floor-no-rate-fits -->
```text
$ fac layout floor computer max
...
Takes 112 m west to east by 36 m north to south, on 70 foundations.
Belts: 12, 0 crossings, 0 loops.
Score: 554 cells, lower is better: 96 of belt, 454 empty, and 4 turns at a cell each. Blocks stand as near the input side as they go.
...
```

<!-- golden: layout-floor-loop -->
```text
$ fac layout floor 'aluminum scrap' 1
Floor plan: 1 Aluminum Scrap per minute.
In on the west side, out on the east side (--in and --out to change).
Takes 72 m west to east by 22 m north to south, on 27 foundations.
Belts: 7, 1 crossing, 1 loop.
...
Loops back:
  0.333333 m3 of Water from block B to block A

Map: a character a 2 m cell, north up. Letters are blocks, arrows belts,
+ a crossing or a split, . open floor.

  >>AAAAAAAAAAAAAAA>>>>>>>>>>>>>>>>>>>
  ..AAAAAAAAAAAAAAA...................
  ..AAAAAAAAAAAAAAA...................
  ..AAAAAAAAAAAAAAA...................
  ..AAAAAAAAAAAAAAA..BBBBBBBBBBBBBBB>>
  >+AAAAAAAAAAAAAAA>>BBBBBBBBBBBBBBB..
  >+>>>>>>>>>>>>>>>>>BBBBBBBBBBBBBBB..
  .^.................BBBBBBBBBBBBBBB..
  .^.................BBBBBBBBBBBBBBB..
  .^.................BBBBBBBBBBBBBBBv.
  .^<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<.
```

A small factory stands on a platform at least 2 foundations (16 m) a
side: the floor laid out sits in the middle, and its belts run on out to
the edges.

<!-- golden: layout-floor-min-platform -->
```text
$ fac layout floor 'iron ingot' 30
Takes 22 m west to east by 16 m north to south, on 6 foundations.
```

Cases: `layout-floor`, `layout-floor-min-platform`, `layout-floor-json`, `layout-floor-loop`, `layout-floor-sides`, `layout-floor-corner`, `layout-floor-goals`, `layout-floor-state`, `layout-floor-not-found`, `error-layout-floor-no-rate`, `error-layout-floor-bad-side`, `error-layout-floor-twice`, `layout-floor-no-rate-fits`, `error-layout-floor-too-big`, `error-layout-floor-bad-rate`

## Plan as if you stood elsewhere: --origin

`--origin "<x> / <y>"` on `plan` and `layout floor` plans as if your origin
were that map position: its nodes in reach, its radius, and the factory of
those goals there. It logs nothing, so you can ask what a place gives
before you go to it, or move a factory's ghost on the map (the view, below)
and see which nodes it would take. Your log's radius, tier, power, and the
rest still apply.

Play it: the state says the origin you asked, not the one you logged.

<!-- golden: plan-origin -->
```text
$ fac plan rip 1 --origin '-60,000 / -212,000'
Plan: 1 Reinforced Iron Plate per minute.
State: fac.state, 2 events: origin -60,000 / -212,000, radius 1000 m.
  pure  120  -47,085 / -141,055  721.1 m    BP_ResourceNode55_1215
```

Cases: `plan-origin`, `plan-origin-json`, `layout-floor-origin`, `error-plan-origin-bad`

## A transport line: --toward

`--toward "<x> / <y>"` on `plan` and `layout floor` runs the factory's
transport line from your origin toward that map position. Your radius
then reaches from the line, not from the origin alone: every node within
it of the line is in reach, so a factory can stand at its place and
collect what it needs along one line with short spurs. Among nodes alike
(the same purity, claimed or not) the nearest the line go first, and each
node says how far off the line it is: the spur a belt runs to join it.
With no line it plans as before, a circle being a line of one point. It
logs nothing, like `--origin`, which it goes with.

Play it: 100 m around the base reaches no iron, but 100 m along a line
toward the pure nodes 900 m north-east does.

<!-- golden: plan-toward -->
```text
$ fac state origin "-104,000 / -203,000"
$ fac state radius 100
$ fac plan rip 5 --toward '-40,000 / -140,000'
State: fac.state, 2 events: origin -104,000 / -203,000, toward -40,000 / -140,000, radius 100 m.
  pure  120  -37,614 / -142,250  899.87 m  32.79 m off the line    BP_ResourceNode462
```

Too little along the line: fac says the radius of the line that covers
it, or the node to claim.

<!-- golden: plan-toward-radius -->
```text
$ fac plan rip 50 --toward '-40,000 / -140,000'
  Iron Ore: a radius of 469.47 m covers 600 per minute, or claim 1 node:
```

The plan then shows the line: a station where each node's spur meets
it (the factory's own first, where nodes behind the line join), how far
out each stands, and what each stretch carries in, on what belt. When
another line from your origin costs less (line and spurs added up), fac
says so. `--toward best` lets fac pick: it tries a line toward every node
of a resource the plan mines, and keeps the one that covers the supply
with the least line and spurs.

<!-- golden: plan-toward-best -->
```text
$ fac plan rip 5 --toward best
Transport line from -104,000 / -203,000 toward -58,996 / -224,575 (fac chose it): 499.08 m of line and 0 m of spurs, 2 stations.
```

With a line, the floor takes it in at one ingress instead of an input
port an item: everything comes in on the line to a station, `=` on the
map, which sends each item on to the blocks that use it.

<!-- golden: layout-floor-toward -->
```text
$ fac layout floor rip 5 --toward '-40,000 / -140,000'
Everything comes in on the transport line, to the station = in column 1, which sends each item on.
  >>==>>AAAAAAA>+DDDDDDD..CCCCCCC..EEEEEEEEEEE..
```

Play it: `fac layout floor 'heavy modular frame' 1 --toward best` with a
radius of 2000 brings coal, iron ore, and limestone in on one line.

`fac state commit` and `fac state built` take `--toward` too (or `best`)
and keep the line with the factory, after its origin in the log, as they
keep picks and sides. Later plans of the factory run the same line and
say so; a `--toward` flag replaces it for one plan.

<!-- golden: state-places-toward -->
```text
# setup: fac state commit rip 5 --toward '-40,000 / -140,000'
$ fac plan rip 5
Transport line from -104,000 / -203,000 toward -40,000 / -140,000: 898.05 m of line and 32.79 m of spurs, 2 stations.
- Kept with this factory in your log: toward -40,000 / -140,000. Give --byproduct, --export, --pass, --import, --in, --out, or --toward to change them.
```

Cases: `plan-toward`, `plan-toward-json`, `plan-toward-radius`, `plan-toward-origin`, `plan-toward-no-origin`, `plan-toward-best`, `plan-toward-best-json`, `plan-toward-best-none`, `layout-floor-toward`, `layout-floor-toward-json`, `state-commit-toward`, `state-built-toward`, `state-built-toward-none`, `state-places-toward`, `state-places-toward-show-json`, `error-plan-toward-bad`, `error-plan-toward-best-max`

## Scout a place: fac scout

`fac scout <goals>` asks where to stand a factory so one transport line
collects what it needs. Each free node of a resource the plan mines is a
place; at each, fac takes the line `--toward best` would, and keeps the
candidates no other place beats on every count: fitting your state, line
and spurs, stations, the longest spur, and how near your built and
committed factories it stands. It ranks none of these above the others,
so each candidate is best at something; the table lists them cheapest
first, with what binds when a plan does not fit. `--near` and `--within`
keep to an area. The radius is your state's, else 300 m. It logs nothing:
take a candidate with `fac plan <goals> --origin <place> --toward
<toward>`, or `place` and `toward` in a design. `docs/system-one.md` says
how a player, an agent, or a decision model picks among them.

Play it: 1 km around a coal node, five places each win somewhere. The
third, with its 41 m longest spur, is the one found by hand for the demo.

<!-- golden: scout -->
```text
$ fac state radius 350
$ fac scout 'heavy modular frame' 1 --near '-113,216 / -44,145' --within 1000
Tried 20 places; 20 with a line that covers the supply. 5 candidates that no other beats on line and spurs, stations, longest spur:
1  -133,445 / -35,240   -166,731 / -26,566  606.63  343.97  262.66   221.02          3         Coal, Iron Ore, Limestone  yes
3  -113,216 / -44,145   -166,731 / -26,566  623.98  563.28  60.7     41.1            4         Coal, Iron Ore, Limestone  yes
```

Build something nearby and nearness counts too: a place that lost on
line and spurs alone can stand for being near it (`scout-near-factory`).

Watch it search: `--events` prints the search as fac goes, a JSON line
for each place tried (cheapest possible first), its line, and each
candidate that joins the front or is beaten. In a design, `scout` (or
`Shift`-`S` in the window) plays that back on the map: places light up,
lines sweep out, candidates stand in gold and fade when beaten, and the
HUD counts them down to fac's answer. `pick <n>` (or `1` to `9`) takes
one: its place and its line become the design's `place` and `toward`,
with a note in the design file of what was picked.

<!-- golden: design-scout-script -->
```text
$ fac design rip.design rip 5 --script s.txt
> pick 9
the scout has 1 candidate: pick 1 to 1
> toward -52,877 / -201,762
# pick 1 of 1, scouted for rip 5: 0.00 m of line and spurs, 1 station, longest spur 0.00 m
```

Play it: `cd view && zig build`, then `zig-out/bin/fac design
hmf.design 'heavy modular frame' 1 --ui`, `radius 350`, a shift-click
on the map to place it, `save`, then `Shift`-`S`, and pick with `1` to
`9`. `zig build shots` saves `scout-searching.png`, `scout-front.png`,
and `scout-picked.png`.

Cases: `scout`, `scout-json`, `scout-near-factory`, `scout-default-radius`, `scout-empty-area`, `scout-events`, `design-scout-script`, `error-scout-max`, `error-scout-events-max`, `error-scout-no-rate`, `error-scout-within-no-near`


## The world: fac world

Everything you have built and committed, in one answer: each factory at
its place, laid out as it was built, with its floor, its transport line,
and what leaves its output side. A built factory is planned whole, as if
its own lines were not there yet, under the state as it stood when its
latest line was logged, so it shows the floor you built, not one planned
under belts unlocked since.

<!-- golden: world -->
```text
$ fac world
World in fac.state: 2 factories, up to 41.5 MW built of 100 MW.
```

Play it: build something (`fac state commit rip 5`, `fac state built`),
commit another at another place, then `fac world`. `--json` gives each
factory's `floor` as `fac layout floor --json` does, and its `transport`
as `fac plan --json` does.

`--pack <placer>` lays every factory's floor out with that placer, as
`fac layout floor --pack` does: `fac world --pack spine` puts each on a
bus spine, crossing belts lifted a level.

Cases: `world`, `world-json`, `world-empty`, `error-world-args`, `world-pack-spine`, `error-world-pack`

## Each factory keeps its packing

A factory keeps how its floor is laid out, as it keeps its sides and its
line: `--pack` on `fac state commit` or `fac state built` logs it with the
line, and `fac state pack <placer>` changes it for a factory already
committed or built, the one of the goals given at your origin (or
`--origin` its place), or with no goals the one you committed last here,
else built last here. Its next plans keep it, `fac layout floor` of it
lays it out so unless `--pack` says otherwise, and `fac world` lays each
factory out as it keeps it; `fac world --pack` lays out only those that
keep none. It is an event like any other, so `fac state undo` takes it
back, and a log from before packings reads as it did.

<!-- golden: state-pack -->
```text
$ fac state pack anneal
Logged event 8 to fac.state: pack anneal; of Desc_IronIngot_C 30; origin -58,996 / -224,575
```

<!-- golden: world-pack-kept -->
```text
$ fac world --pack spine
...
   Floor 104 x 20 m on 39 foundations, in west, out east, packed by annealing, as the factory keeps it; out: 5 Reinforced Iron Plate.
...
   Floor 22 x 16 m on 6 foundations, in west, out east, pulled together by springs, as the factory keeps it; out: 30 Iron Ingot.
```

In fac-view, `pack <placer>` sets the packing of the planned factory
selected, a decision its commit keeps, else of the factory picked or gone
into, logged as `fac state pack`, so it is there the next time fac-view
opens. The Packing button beside Enter, inside a factory, and on the play
panel for a planned one steps through the placers; the Floors button
lays out the factories that keep none.

<!-- golden: map-pack -->
```text
$ fac map --script p.txt
...
> pack anneal
factory 1 is laid out packed by annealing, as it keeps it: logged pack anneal; of Desc_IronPlateReinforced_C 5; origin -104,000 / -203,000
```

Play it: commit something with `fac state commit rip 5 --pack anneal`
and see `fac world` keep it with `--pack spine`; `fac state pack spring`
and `fac state undo`; then in `cd view && zig build run -- map`, pick a
factory, press its Packing button, close the window, and open it again.

Cases: `state-pack`, `state-pack-goals-json`, `state-pack-unchanged`, `state-pack-not-here`, `state-pack-none`, `error-state-pack-bad`, `error-state-pack-missing`, `state-commit-pack`, `error-state-commit-bad-pack`, `state-commit-design-pack`, `world-pack-kept`, `plan-pack-kept`, `plan-pack-kept-note`, `state-log-pack`, `map-pack`

## The world's balance: what is short, and what is over

`fac world` ends with the world's balance: power against your budget,
and each item once every factory's outputs meet the others' inputs. A
factory offers the world its goals, the byproducts it exports, and what
it passes through; it takes from the world what it imports, what no
recipe makes, and what it takes of other factories' freed output. What
it stores or sinks is counted, never offered. Each item is `short`
(taken in beyond what is made: make it elsewhere), `unprocessed` (over,
some of it a byproduct or a pass-through nothing takes), `unused` (a
goal no other factory takes), `balanced`, or `kept` (only stored or
sunk).

`--import <item>` (on `plan`, `layout floor`, `state commit`, `state
built`, and `design`; `import <item>` in a session) is how a factory
leans on others: its default recipe does not run for the item, so what
the plan uses of it comes in on the input side, and the log keeps the
import with the factory. Build a factory for a high-level output on
imports, and the balance says what to make elsewhere:

<!-- golden: world-balance -->
```text
$ fac world
Balance across the world, per minute:
  Power: up to 29 MW built and 30 MW committed of 200 MW: 141 MW spare.
  short        Screws                 120 taken in by factory 2: 120 short, make it elsewhere
  unprocessed  Iron Ore               30 left over by factory 1: 30 over, nothing takes it
  unused       Reinforced Iron Plate  10 made by factory 2: no other factory takes it
  balanced     Iron Plate             60 made by factory 1, 60 taken in by factory 2
```

Play it: `fac state commit 'iron plate' 60 --pass 'iron ore'`, `fac state
built`, move your origin, `fac state commit rip 10 --import 'iron plate'
--import screws`, then `fac world`: Screws are short. Commit `screws 120`
at a third place, and `fac world` shows them balanced. `--json` gives
`balance.power` (`budget_mw`, `built_mw`, `committed_mw`, `spare_mw`) and
`balance.items`, each with its `status`, its `made`, `left`, `taken`,
`stored`, `sunk`, and `net` per minute, and the factories by number that
make it (`makers`) and take it (`takers`). In `fac map`, the HUD lists
the power, what is short, and what is over, and each factory's label on
the map says what it is short of (`short Screws`) and what nothing takes
from it (`over Iron Ore`); `cd view && zig build shots` saves
`balance.png` and `balance-made.png`.

Cases: `world-balance`, `world-balance-made`, `plan-import`, `plan-import-raw`, `error-plan-import-unknown`

## The world in a window: fac map

`fac map` is the whole playthrough in one place: every factory in your
state stands on the map as `fac world` lays it out, built ones solid and
committed ones outlined, each with its line, and the map redraws when the
state log changes. Zoom in and each factory's box shows its floor as fac
laid it out, its machines, blocks and belts, turned as it stands; from
afar, once a box is under about 96 pixels across, it is a slab again
(`src/view/draw.zig`, `detailed`). Beside them stand planned factories, kept only in the
session: `plan <item> <rate>` starts one at the map's origin, decisions
(`place`, `toward`, `pass`, ...) go to the one selected, and `commit`
logs it to your state, where it joins the world. `select <n>` (or a click
on its box, Tab for the next, Shift-Tab for none) switches between them, `drop`
takes one out, and `save <file>` keeps one in a design file that `fac
design <file>` opens. `fac design <file>` is the same window with that
file's factory planned and selected.

<!-- golden: map-world -->
```text
$ fac map --script w.txt
> plan 'iron ingot' 30
> select next
> commit
world: 2 factories, 1 built in full, up to 41.50 MW built
  factory 2, committed: 30 Iron Ingot at -58,996 / -224,575
```

Play it: with a state that has a factory or two, run `fac map --ui`,
type `plan rip 5`, Ctrl-click the map to move it, `toward best`, then
`commit`. `dump` lists the world (`world.factories`) and the planned
factories not selected (`planned`), with `selected` naming the one that
is.

Cases: `map-world`


## Going into a factory: factory, enter, leave

Every factory in your state can be opened from the map. A click on its
box picks it (with no planned factory selected), and so do its chip along
the bottom of the map, `factory <n>`, and, with no planned factory, Tab
and Shift-Tab: the camera flies to it, close enough that its floor shows,
an accent ring marks it, and its label and HUD line are marked `>`. A
second click on it, a double-click, Enter, `M`, or the Enter button goes
inside (`enter`, `enter <n>`): the floor scene shows the floor fac laid
out for it, as `fac world` laid it, framed. `leave` (Esc, Backspace, `M`,
or the Back button) returns to the map, framed on it. `M` or `scene
floor` with nothing to open leaves the map as it is and says how to pick a
factory. A factory with no floor stands as a post at its place, and one
with no place is named in the HUD with why the map can't draw it. `F`
frames every factory and the origin's reach, clear of the HUD's panel; the
panel wraps long lines, and labels that would overlap move a line or two
apart.

`floors <placer>` lays the world's floors out with `fac world --pack`,
and each planned factory's box on the map and the selected design's floor
with `--pack` too, so a preview looks as it will once committed; the
Floors button steps through columns, spine, anneal, and spring. A factory
that keeps a packing of its own (`pack <placer>`, see Each factory keeps
its packing) is laid out as it keeps it. In the window the
map stands on the ground: a terrain cut from a heightmap of the whole map
into flat plates (`src/view/ground.zig`, `view/terrain/`), each factory's
floor on a block of foundations 1 m over the lowest ground under its box
(see Train-ready lines); `terrain off` (G) shows the flat map. The
terrain lines up with the map when bauxite stands high and a uranium node
stands on the highest ground; `cd view && zig build test` checks that, and
that the nodes on land stand near the ground's height there.

<!-- golden: map-enter -->
```text
$ fac map --script e.txt
> scene floor
no factory picked to go inside: click one on the map, its chip, or Tab to the next, then M or Enter; or start one with 'plan <item> <rate>'
> factory 1
picked factory 1, built: 5 Reinforced Iron Plate at -104,000 / -203,000. Enter, M, or a click on it again (or a double-click) goes inside
> enter
inside factory 1, built: 92 x 28 m, 5 blocks, 7 belts, 0 crossings; fits your state. Esc, M, or the Back button goes back to the map
> factory 9
no factory 9 in the world: it has 1, 2
```

Play it: with a state that has a factory or two, `cd view && zig build run
-- map`, click a factory or its chip along the bottom (or press Tab), then
Enter; Esc comes back. `zig build shots` takes `scripts/scene.txt`'s and
`scripts/enter.txt`'s pictures.

Cases: `map-enter`

## Play by clicking: the play panel

On the map, a session's window shows the play loop down its right side:
move, plan, commit, build, each step a button, the one to take next in the
accent. Its title, `N`, or `next` says where the loop stands and what to
do. **Move**: a click on the map sets where you build (a Ctrl-click moves
it), and the Move button
(or `S`) logs it. **Plan**: the Plan button opens the goal picker (`goals`):
the items your world is short of, then the parts the milestones and the
Space Elevator ask for, up to Heavy Modular Frames, Computers, and Adaptive
Control Units; typing narrows it to any item a recipe makes (`goals
<words>`), Enter or a click plans the goal at 1 a minute, and `/2`, `-1`,
`+1`, `x2` change the rate. **Fit**: a plan too big for your state shows
fac's ways to fit as buttons: the goals that fit (`goal ...`), the radius,
the power budget, or the tier, the last three logged with `state radius`,
`state power`, and `state tier`, so the plan fits once the button is
pressed. **Commit**: logs it, as `C` does. **Build**: once you have built
it in game, marks it built (`built`, `built <n>`, `fac state built` at its
place). **Share**: between plans, the latest built factory whose output
nothing takes yet gets a Share button, which frees that output for other
factories (`state free <item> <rate>`): the next plans take it before they
mine and make their own, so a ladder of built parts climbs to Heavy
Modular Frames instead of every plan starting from ore. **Game**: where
the game stands, the tier and belt the state logs, with buttons a step up
or down (`state tier`, `state belt`); a fresh game is tier 0 with Mk 1
belts, and with nothing logged fac plans as if all were unlocked, as the
row says. A planned factory is a "new factory" on the panel until its
commit gives it the world's next number.

<!-- golden: map-play-loop -->
```text
$ fac map --script p.txt
> next
next: planned factory 1 fits. Commit it (C, or the Commit button) to hold its power and nodes, then build it in game
> built
factory 1 built, 2 Reinforced Iron Plate: Your committed plan is built in full: plan the next one on top of it.
> next
next: pick a goal (the Plan button, or 'plan <item> <rate>'): fac plans it on top of what stands
```

`state` takes only the settings a fix names and unlocks (`tier`, `power`,
`radius`, `belt`, `pipe`, `unlock`), `state free`, and `state undo`; the
origin, commits, and built lines have their own commands. Still typed or
in the terminal: a part built (`fac state built --part`) and byproduct
picks other than `P`'s pass (`byproduct`, `export`, `import`, typed after
`/`). On the map, nodes out of your reach stay in their resource's color,
darker, so you can still see where the iron is before you move.

Play it: `cd view && zig build run -- map`, click the map, then the
panel's buttons from the top: Move, Plan and a goal, Commit, Build, and
the title for what's next. `zig build shots` plays `scripts/play.txt`,
the same loop by its buttons, and `scripts/climb.txt`, a fresh game played
to a Heavy Modular Frame by the mouse and the keys alone, as a player who
read no docs would: Tier +, a click on the map, `S`, the goal picker (by
a click, or typed and Enter), x2, Fit, `C` twice, Build, and Share, eight
times over.

A script plays the window's own input with three lines besides the
commands: `key <name>` presses a key (`C`, `Shift-S`, `Esc`, `Enter`,
`?`), `type <text>` types signs, as into the picker or the bar, and
`press <label>` clicks the button whose label starts so, any case, a
button that acts before a quiet row; a label that is not there fails the
line and lists the buttons that are. So a script names what a player
reads, and a moved button does not break it.

Cases: `map-play-loop`

## A build sheet for each factory: fac sheet

What to take into the game for a factory, and the order to build it in,
as a checklist: `fac sheet <n>` prints factory n of `fac world` (with no
number, the latest factory not built in full, else the last) in Markdown,
a box to tick on each line. **What to bring**: its 8 m foundations, its
extractors and machines, the meters of each belt and pipe Mk, the
splitters, mergers, junctions, and lifts that join them, and the power
poles and lines that wire it up. **What it costs to build**: all of that
in the parts the build gun takes, from the game's build gun recipes (belts
and pipes a part every 2 m, power lines a Cable every 25 m). **Build
it, in this order**: lay the floor (with fac's map of it), mine (each
extractor's clock and node, with its place and how far it is), the
transport line's stations and spurs, the machines block by block from the
input side (where each block stands, in meters and on which foundation,
what it takes and makes, its manifolds), the belts in flow order, what
leaves, then power (a chain of Mk.1 poles on the floor, two machines a
pole, and a line of poles out to each node, none over 100 m), and mark it
built. Belts are measured down each block's manifolds and across to each
machine's ports, which take everything in at one end of the machine and
give it out at the other, then along the floor's cells between blocks.
**What fac does not know yet** says what is left to you: where along its
end each port sits (fac takes the middle), how long each power line on
the floor is, and how the belts from the nodes run.

In fac-view's window, a picked factory has a Build sheet button beside
Enter, its floor has one under Back, and the play panel lists it under
Build; each runs `sheet <n>`, which writes `fac-sheet-<n>.md` beside your
state and says where.

<!-- golden: sheet -->
```text
$ fac sheet
# Build sheet: factory 2, 30 Iron Ingot per minute
- [ ] 6 x Foundation, 8 x 8 m (3 west to east by 2 north to south)
- [ ] 1 x Miner Mk.1 at 50% for 30 Iron Ore per minute, one on each node:
- [ ] 16 m of Conveyor Belt Mk.1
- [ ] 1 x Power Pole Mk.1
- [ ] 41 x Concrete
- [ ] A: 1 x Smelter at 100%, Iron Ingot. Block 14 x 8 m at 4 m east, 4 m south (on foundation 1 east, 1 south). Takes 30 Iron Ore on belt Mk 1; makes 30 Iron Ingot on belt Mk 1.
```

Play it: commit a factory (`fac state commit rip 5`), then `fac sheet >
rip.md` and open `rip.md`; or in fac-view, pick the factory and press
Build sheet. `--json` gives every part: `bring`, `mine`, `transport`,
`blocks`, `belts`, `unknown`, and the floor's `map`. `zig build shots` in
`view/` plays `scripts/sheet.txt`, the buttons on the map and on the
floor.

Cases: `sheet`, `sheet-built-line`, `sheet-json`, `sheet-spine`, `error-sheet-empty`, `error-sheet-number`, `error-sheet-missing`, `map-sheet`


## A guided first run: guide

For someone who knows neither fac nor its keys: `guide` (F1, or the play
panel's last button, "New here? Guide me") puts one question at a time in
the play panel's place, in plain words, with the button to press next in
the accent. A window opened with nothing in the state and nothing planned
(`fac-view` alone, on a first run) opens on it by itself. **What to make**:
the parts the picker offers, typing narrows them, and a click plans 1 a
minute. **Where**: with no place yet it asks where the base is; a click
on the map, and fac scouts within 1 km of it (`scout`), or of the base's
origin once there is one, and takes the first candidate that fits and
whose box stands on land, as far as the window's ground says; `guide
spot` (Show me another spot) tries the next, a Shift-click looks near
another place, and a Ctrl-click keeps a spot moved by hand. A spot that
still stands over water on fac's map says so. **The plan**: `guide here`
(Build it here) shows its machines, floor, and belts, with a button to
look inside (and a Back button on the floor) and fac's Fit buttons when
it does not fit; Keep this plan commits it. **Build**: with its floor a
click away, I built it marks it built (`built`), and Make something next
starts over on top of it. `guide off` (F1) closes it, back to the play
panel.

<!-- golden: map-guide -->
```text
$ fac map --script g.txt
> place -104,000 / -203,000
logged place -104,000 / -203,000: 0 nodes in reach within 300 m
guide: 1 rip a minute, at -110,588 / -135,153, right by its Iron Ore; 'Build it here' takes it
> guide here
guide: the plan for 1 rip a minute fits: 5 machines in 5 groups on a floor of 92 x 20 m, with 7 belts. 'Keep this plan' (C) logs it to your state
```

Play it: `cd view && zig build`, then run `zig-out/bin/fac-view` from a
folder with no `fac.state` (or `zig build run -- map --new-state
first.state`, then F1), and follow the panel. `zig build shots` plays
`scripts/guide.txt`, the whole run from a fresh state by F1, typing, a
click on the map, and the guide's buttons (`press`).

Cases: `map-guide`

## Train-ready lines between factories

On the map, fac-view lays out the lines you draw over the ground so they
can become rails without moving (`src/view/rail.zig`,
`src/view/network.zig`), and it runs them to show what fails
(`src/view/traffic.zig`). `docs/lines.md` has the principles. Each
factory's floor stands on a block of foundations 1 m over the lowest
ground under it, with a station beside its input side: a platform row of
6 foundations (the station, a freight platform in, one out) and a bypass
track one row out.

Factories are an unordered set, so no line is laid until you draw one.
`line 1 3 2` runs a train through those stations in that order and back
to the first. The track keeps to the 8 m foundation grid: 90 degree turns
only, each a 28 m curve on 4 x 4 foundations, with straights in segments
of 16 m to 96 m. It climbs on 12.5% ramps (yellow), and on 25% ramps only
where the ground leaves no room. Turns and stations are level, and the
track never cuts into the ground. It goes round a lake or a bay over land
where it can: a foundation over open water costs as much as six on land,
so a line bridges water only where the way round is far longer. A floor
or a turn that reaches out over the water stands on the land under it,
not down at the sea. The ground's grid misses ledges narrower than its
14.6 m cells, so wherever a node stands more than 15 m over the sea, the
ground within 48 m of it is land at the node's height. A new line starts
with one item a car.
`car <line> <car> at <n> load|unload <item>` changes what a car does at a
stop. `simulate` runs every line for 12 round trips with each factory at
its planned rate, and reports cars that fill, crowd, or come in empty,
makers that back up, takers that run dry, and unloading split with no
rate. `dump` lists each leg (`world.lines`), each train and its problems
(`world.trains`), and each floor's `floor_top_m`.

Play it: commit a factory that makes an item and one that imports it,
then `line 1 2` and `simulate`. In `view/`, `zig build shots` takes the
pictures in `scripts/rails.txt`.

`zig build test` checks every leg it lays against the track rules
(`rail.check`) and checks each problem the simulation names.

## Train lines by mouse, kept in your state, with several trains

The Draw lines button on the map (`lines on`) turns a left drag into
drawing lines: from a factory (or its station) to another, a new line;
on from the last stop of the line just drawn to a third, the next stop;
from a line's track to a spot on open ground, that leg runs through the
spot (`via <line> <leg> <x> / <y>`), still laid by the track's rules. With
a line drawn, buttons add a train, take one off, take the line off, and
run every line. Trains on a line run the same cars, evenly spaced round
it, so each carries its share (`trains <line> <n>`); one train finds what
it always did.

Each change to a line is logged to the state as `fac state rail`, so the
lines are there when fac-view opens again and `state undo` takes back the
last change. The log names each stop by its factory's goals and place,
and `fac world` lists the lines by factory number (`rails` in its JSON).

<!-- golden: state-rail -->
```text
$ fac state rail '1; stop 1; stop 2; trains 2; via 1 -40,000 / -140,000; car 1 at 1 load Desc_IronPlate_C; car 1 at 2 unload Desc_IronPlate_C'
Logged event 6 to fac.state: rail 1; trains 2; stop Desc_IronPlate_C 30 at -47,000 / -128,000; stop Desc_IronPlateReinforced_C 5 at -28,000 / -146,000; via 1 -40,000 / -140,000; car 1 at 1 load Desc_IronPlate_C; car 1 at 2 unload Desc_IronPlate_C
```

<!-- golden: world-rails -->
```text
$ fac world
...
Train lines:
  Line 1: factories 1 and 2, round and back; 2 trains, 2 car jobs, 1 leg dragged.
```

<!-- golden: map-lines -->
```text
$ fac map --script l.txt
...
> trains 1 2
line 1 runs 2 trains, one every 40 s of its 80 s round trip; 'simulate' runs them
> via 1 1 -40,000 / -140,000
leg 1 of line 1 runs through -40,000 / -140,000, 248 m
```

`simulate` counts cargo as the game does: a freight car holds 32 stacks
and a platform 48, each item at its own stack size from the game's data;
a platform's two belts stop while a train docks; and one train docks at a
station at a time, so four trains 20 s apart on an 80 s line queue at
its first stop where two do not:

<!-- golden: map-lines-busy -->
```text
$ fac map --script b.txt
...
> simulate
ran 1 line 12 round trips with every factory at its planned rate: 1 problem; first, line 1 at factory 1: a train waits here for another to leave the platform; 'dump' lists them all
> trains 1 2
line 1 runs 2 trains, one every 40 s of its 80 s round trip; 'simulate' runs them
> simulate
ran 1 line 12 round trips with every factory at its planned rate: 0 problems
```

Play it: in `cd view && zig build run -- map` with two factories
committed, press Draw lines, drag from one factory to the other, press
the Line button for a second train and Run, then close the window and
open it again: the line is there. `zig build shots` plays it by the mouse
alone in `scripts/lines.txt` (its `mouse <a> to <b>` drags through the
window's own input).

Cases: `state-rail`, `state-rail-json`, `state-rail-off`, `state-rail-unchanged`, `error-state-rail-stop`, `error-state-rail-one-stop`, `error-state-rail-car`, `world-rails`, `world-rails-json`, `map-lines`, `map-lines-busy`

## The view: the map and a floor in 3D

fac-view is a window on fac: the map's nodes as columns (color by resource,
height by purity), where a click sets your factory's origin, a radius ring
lights the nodes in reach, and saving logs both to your state; and a plan's
floor from `fac layout floor`, its machines as boxes where fac placed them,
belts as ribbons, inputs and outputs as posts on their sides. It draws what
fac answers and lays nothing out itself. A script of commands drives it the
same way the mouse does, and it writes PNGs, so an agent with no screen can
play it under a virtual display.

While fac works, the window keeps drawing: a person's lines and clicks run
on a thread of their own, and the window shows the last answer until the
new one is in, so a floor or a world that takes fac a while to lay out
does not stop the camera. To play it, open a world with many factories,
or `scene floor hmf 1 --pack spring` (about 60 ms in fac), and orbit
while it lays out.

It is its own package, `view/`, so building fac needs nothing new. It
opens a session (see Sessions, below): `fac map --ui` and `fac design
<file> --ui` run it. Play it from `view/`; it runs from the repository
root, so it reads and saves the `fac.state` there, the one `fac` uses:

```text
$ zig build run -- map
```

Left drag orbits (right looks right, down looks down, as a game's mouse
does), right drag pans, the wheel zooms, a click picks what is under it
and sets the origin only where there is none yet; `Ctrl`-click (`Cmd` on
a Mac) moves the origin. A plain click never moves what stands on the map:
on open ground it lets go of the picked factory and says which click
would move it. `H` opens the HUD panel's every line; folded, it keeps its
title and what is picked or planned, so the scene stays clear, and a
factory's label on the map is short (its number and goals, the picked
one's in full) and steps aside once its floor is up close. `[` and `]` change the radius, `S` logs the origin and radius to
your state, `F` frames the scene, `T` looks straight down, `F12` writes a
PNG, `Esc` quits. By the mouse a hint says what a left click there will
do (set the origin, pick or select a factory, or nothing; with `Ctrl`
held, move the origin or a planned factory's box; with `Shift` held, its
place; on a floor, select a block, an input, or an output). A move is a
decision `U` takes back. Keys that would lose work ask to be pressed again, with the
question across the window: `C` before it commits, `Del` before it drops a
planned factory only the session keeps, and `Esc` before it quits with
such a factory; any other key, a click, or six seconds leaves everything as
it was. `/` opens a command bar along the bottom, where any line the terminal
takes can be typed in the window itself: Enter runs it, Up and Down
bring back the lines run before, and Tab fills in the example the
window's message gives. Play it: press `/`, type `scene floor`, press
Enter, then `/`, Tab, and Enter again. `?` lists every key, grouped,
over the scene: what each does now, or, dim, why it does nothing yet
(no planned factory, no scout, on the floor rather than the map), and
the keys go on working while it shows; `?` or `Esc` closes it. Every key
answers: the session's answer, a key's reason for doing nothing, or where
`F12` saved its shot shows as a note at the bottom left, after the key,
click, or bar line it answers, edged green when it went through, red when
it did not, and in the accent when the plan does not fit; bright and
whole for six seconds, then dim, as its first line. A plan too big for
your state says why, and fac's ways to make it fit (`fac plan`'s To fit:
goals that fit together, as a `goal` line to type, a radius, a power
budget, a tier), in the answer to the decision, in the HUD, and on the
floor. Play it: `fac state power 50`, then `fac map --ui`, press `/` and
type `plan rip 5 rotor 4`; the note says it does not fit and gives the
`goal` that does; press `P` on the map, `R` on the floor, or `Z`, and
each says why it does nothing. In a design
(below), the map also shows the factory as a ghost: a black box at its
place, the size of fac's floor, with its input side in green and its
output side in orange, a post at each input and output, and one trunk
running out of the middle of the input side: a lane per resource the plan
mines, 4 m apart and each only as long as its farthest node's junction,
with a straight spur from every node the plan picked to its lane, the
lanes in the order whose spurs cross the fewest others. `R` turns the ghost so its input face points at
the mouse, `Shift`-`R` turns it on to the next multiple of 15 degrees
clockwise, a Ctrl-click moves it, and the lines follow, so you can set it where the nodes line up
along the trunk: the HUD gives each lane's nodes and the length of all
its spurs, and a node behind the input is drawn dimmer, running to the
lane's start. The box and the origin are apart: the origin (the pin and its
radius ring, the `place` of the design) fixes which nodes fac picks, as
if you stood there (`--origin`, above), and a Ctrl-click moves only the box
(`stand`), so you can slide the factory back until its nodes all lie away
from it without the picks changing. A shift-click moves the origin, and
with no origin yet the first click sets it. Then the
checks, as scripts, with their PNGs in `view/zig-out/shots` (and the
design session's, `design-*.png`):

```text
$ zig build shots
fac-view: wrote shots/map-whole.png
fac-view: wrote shots/map-origin.png
{"scene":"map",...,"origin":"-60,000 / -212,000","radius_m":400,"in_reach":[...],...,"message":"logged origin -60,000 / -212,000; logged radius 400"}
fac-view: wrote shots/floor.png
fac-view: wrote shots/floor-top.png
{"scene":"floor",...,"floor":{"command":"layout floor rip 5 --pass iron ore",...,"outputs":[{"item":"Reinforced Iron Plate","per_minute":5,...},{"item":"Iron Ore","per_minute":60,"surplus":true,"passed_per_minute":60}],...}}
```

Read `view/scripts/map.txt` and `floor.txt` for the commands, and
`docs/agents.md` (fac-view) for each one and the dump. Tested without a
window by the view tests in `src/dataset_test.zig` and the unit tests in
`src/view/`.

## Sessions: fac map and fac design

A session is a REPL over one model: one command a line, from you at the
terminal, from a `--script` file, or from fac-view's window with `--ui`.
Each line gets one answer, text or (`--json`) a JSON line. A click or key
in the window is the same command line, and the terminal shows it, so the
terminal reads as a transcript of the session. `--record` writes that
transcript, camera moves folded into where they ended, as a script that
replays the session.

`fac map` sets your origin and radius on the map and saves them to your
state. `fac design <file>` makes a factory's decisions (goal, pass, export,
byproduct, in, out, place, undo), each a line in the design file, an event
log like your state's. After each decision fac lays the floor out again,
and logs the line only when fac takes it and it changes the design.
`commit` logs the design to your state: its place as your origin, your
radius, then `fac state commit` with its goals and choices. `fac state
commit --design <file>` does the same from the shell, once your origin is
the design's place.

There is no daemon: the state log and the design file are the project. A
session watches both, and shows a change made in another shell or by an
agent.

Play it:

<!-- golden: design-script -->
```text
$ fac design rip.design rip 5 --pass 'iron ore' --script s.txt
new design rip.design: each decision is a line in it
logged goal rip 5: 84 x 28 m, 5 blocks, 7 belts, 0 crossings; fits your state
logged pass iron ore: 84 x 30 m, 5 blocks, 8 belts, 0 crossings; fits your state
> in north
logged in north: 30 x 82 m, 5 blocks, 8 belts, 0 crossings; fits your state
> undo
undid in north: 84 x 30 m, 5 blocks, 8 belts, 0 crossings; fits your state
```

Then type the lines yourself (`fac design rip.design`, then `help`), or
open the window: build `view/` (`cd view`, `zig build`), and run
`view/zig-out/bin/fac design rip.design --ui`. Click an input and press
`P` to pass it, `I` and `O` to turn the sides (clockwise; the HUD names
the side each turns to next), `U` to undo, `M` for the map (click to place
it the first time, Ctrl-click to move it,
`R` to turn the factory there), `C` twice to commit; each
shows in the terminal as its line. A turn is a decision, `turn 90` (any
whole degree below 360, clockwise from the floor as laid out; `turn toward
<x> / <y>` turns the input to face a point, and is kept as the turn that
does), and
so is where the box stands, `stand <x> / <y>`; both are kept in the design
file, and the state does not know either (a commit logs the place as the
origin):

<!-- golden: design-turn-script -->
```text
$ fac design rip.design rip 5 --script s.txt
> turn 90
logged turn 90: 84 x 28 m, 5 blocks, 7 belts, 0 crossings; fits your state
> turn 90
unchanged: the design already says so
> turn 45
logged turn 45: 84 x 28 m, 5 blocks, 7 belts, 0 crossings; fits your state
planned factory 1 (in rip.design): rip 5; place -60,000 / -212,000; turn 45
```
 `zig build shots` in `view/` runs `view/scripts/design.txt`.

A design runs a transport line with `toward <x> / <y>` (`L` in the
window, at the mouse), or lets fac pick it with `toward best`
(`Shift`-`L`). fac then picks the nodes along the line, lays the floor
out with one ingress, and the box stands with that ingress at the place,
its input facing along the line, so `stand` and `turn` are refused until
`toward none`. A commit keeps the line with the factory, as fac picked it.

<!-- golden: design-toward-script -->
```text
> toward -40,000 / -140,000
logged toward -40,000 / -140,000: 92 x 28 m, 5 blocks, 7 belts, 0 crossings; fits your state
> turn 90
not logged: the transport line stands and turns the box, its ingress at the place and its input along the line; move the place or the line, or 'toward none' to place the box by hand
```

Play it: in the window, place the factory, save a radius, then point `L`
at a far node and watch the box turn onto the line and the HUD give its
length, spurs, and stations; `Shift`-`L` for fac's own.

Cases: `map-script`, `map-script-json`, `map-script-bad-line`, `map-script-bad-line-json`, `map-state-origin`, `map-no-input`, `design-script`, `design-script-json`, `design-replay`, `design-bad-goal`, `design-script-missing`, `design-undo-session`, `design-undo-place`, `design-bad-undo-file`, `design-bad-file`, `design-flags`, `design-bad-side`, `design-record`, `design-ui-missing`, `design-turn-script`, `design-turn-toward`, `design-toward-script`, `design-stand-script`, `state-commit-design`, `state-commit-design-elsewhere`, `state-commit-design-bad-undo`, `state-commit-design-and-goals`

Also tested by the session tests in `src/dataset_test.zig` (the watch, and
a recording that replays to the same design, place, and camera) and
`src/session/design.zig` (replay, undo, and a fuzz test of the file), and
the ghost's geometry and the factory on the map by `src/view/ghost.zig`
(turns, the trunk's lanes and their order, and each spur at a right angle) and the session test of a
design's factory in `src/dataset_test.zig`.
## Byproducts: recycle, export, or sink

Each factory decides what to do with each byproduct. By default fac
recycles it: a byproduct feeds the steps that use its item before that
item's own recipe runs, and what is left is surplus. `--export <item>`
(repeat it for more) lets that item's byproducts leave instead, on `plan`
and `layout floor`: the factory makes or takes in all it uses of the item
fresh, and the byproduct goes out as surplus.

Every surplus says how it sinks. The AWESOME Sink takes only what a belt
carries, so a fluid, whatever points the data gives it, is packaged or
refined first; fac names the recipe that turns it into items that sink.
An item with no points and no such recipe, like Uranium Waste, cannot be
sunk: export it or use it. The recipe named may be one you have not unlocked,
and may need more than the item, like the canisters Packaged Water takes.
`fac state commit` and `fac state built` keep the picks with the factory
(see Plan, adjust, commit, below).

A recycled byproduct can lock a factory. When the block it feeds takes
less than comes, the byproduct backs up and its maker stops, and with it
all the maker makes; when fresh input of the same item feeds the same
block, the fresh input can fill the belt first. A floor plan lists each
block input a recycled byproduct feeds, how much is recycled and how much
fresh, and whether it loops back. Give the recycled belt priority and
overflow the rest out, or export the item.

<!-- golden: layout-floor-export -->
```text
$ fac layout floor 'aluminum scrap' 120 --export water
Floor plan: 120 Aluminum Scrap per minute.
...
Belts: 7, 0 crossings, 0 loops.
...
Comes in: 40 Coal, 80 Bauxite, 120 m3 of Water.
Goes out: 120 Aluminum Scrap, 33.333333 Silica (surplus), 40 m3 of Water (surplus, exported).
  to sink Silica: as is, 20 points each
  to sink Water: not as is; run Packaged Water in a Packager first
Byproducts (--byproduct <item>=<picks> to change):
  Silica 33.333333: recycle; 33.333333 more than is used, out the output side, unpicked
  Water 40 m3: export; 40 m3 exported
```

Without `--export water`, the same floor recycles the water:

<!-- golden: layout-floor-loop-json -->
```text
$ fac layout floor 'aluminum scrap' 120 --json
...
  "risks": [
    {
      "block": {
        "kind": "block",
        "index": 0,
        "label": "A"
      },
      "item": {
        "key": "Desc_Water_C",
        "name": "Water"
      },
      "unit": "m3",
      "recycled": 40,
      "fresh": 80,
      "loop": true
    }
  ],
...
```

Play it: `fac layout floor 'aluminum scrap' 120`, then again with
`--export water`, and compare the water in, the loops, and the risks;
`fac plan plastic 20 rubber 20` for residue that needs a Refinery to sink.

Cases: `plan-sinks`, `plan-export`, `plan-export-json`, `plan-export-fed`, `plan-export-two`, `layout-floor-loop-json`, `layout-floor-export`, `layout-floor-sinks`, `layout-floor-export-not-found`

## Plan, adjust, commit: picks per byproduct, pass-through lines

A floor is a black box with lines through it, like a train line with
through lines and stops: what comes in, what goes out, and what each
block taps. Plan it, adjust it, then commit it.

`--byproduct <item>=<picks>` picks what each byproduct does, several at
once joined by `+`: `recycle` (the default) feeds the steps that use it,
`export` lets it leave on the output side, `store` sends it to storage, and
`sink` to the AWESOME Sink. With `recycle` and one of the others, the rest
overflows there: the floor gets an output port that takes up to all of
the byproduct, so the line never backs up. `--export <item>` is the same
as `--byproduct <item>=export`. A pick to sink an item the sink cannot
take, or an item picked twice, is refused.

<!-- golden: layout-floor-overflow -->
```text
$ fac layout floor 'aluminum scrap' 120 --byproduct water=recycle+sink --byproduct silica=store
...
Comes in: 40 Coal, 80 Bauxite, 80 m3 of Water.
Goes out: 120 Aluminum Scrap, 33.333333 Silica (surplus, to storage), up to 40 m3 of Water (overflow to the sink).
...
Byproducts (--byproduct <item>=<picks> to change):
  Silica 33.333333: store; 33.333333 to storage, no overflow: when storage fills, its maker stops
  Water 40 m3: recycle+sink; 40 m3 used again, overflow to the sink, to sink it, run Packaged Water in a Packager first
...
```

`--pass <raw item>` runs that item's extractors at full clock, so a miner
is never clocked down, and passes what the plan does not use straight
through the floor: a through line from the input side to the output side.
An intermediate is tapped off the line as a goal of its own, such as
`rip 5` beside `hmf 1`.

<!-- golden: layout-floor-pass -->
```text
$ fac layout floor hmf 1 rip 5 --pass "iron ore"
...
Comes in: 90 Coal, 360 Iron Ore (60 items passed through), 90 Limestone.
Goes out: 5 Reinforced Iron Plate, 1 Heavy Modular Frame, 60 Iron Ore (passed through).
...
```

`fac state commit` and `fac state built` keep the picks, passes, and
sides with the factory's line in the log. A later `plan` or `layout floor`
of the same goals at the same origin uses them and says so; flags change
them for that plan, and the log keeps its own.

<!-- golden: state-commit-choices-plan -->
```text
# setup: fac state origin '-104,000 / -203,000'
# setup: fac state radius 3000
# setup: fac state commit 'aluminum scrap' 120 --byproduct water=recycle+sink --byproduct silica=store+sink --in south --out north
$ fac plan "aluminum scrap" 120
...
- Kept with this factory in your log: Silica store+sink, Water recycle+sink; in south; out north. Give --byproduct, --export, --pass, --import, --in, --out, or --toward to change them.
...
```

Play it: `fac layout floor 'aluminum scrap' 120 --byproduct
water=recycle+sink`, then `--byproduct water=store`, and compare the ports
and the risk; `fac plan hmf 1 rip 5 --pass "iron ore"` and look at the
miners' clock; commit one with picks and sides and plan it again.

Cases: `plan-byproduct`, `plan-byproduct-json`, `plan-byproduct-sulfuric`, `plan-byproduct-unused`, `plan-byproduct-bad`, `plan-byproduct-twice`, `plan-byproduct-cannot-sink`, `plan-pass`, `plan-pass-json`, `plan-pass-full`, `plan-pass-not-raw`, `layout-floor-pass`, `layout-floor-overflow`, `layout-floor-overflow-json`, `state-commit-choices`, `state-commit-choices-plan`, `state-commit-choices-floor`, `state-commit-choices-show`, `state-commit-choices-show-json`, `state-commit-choices-built`, `state-commit-choices-built-side`, `state-commit-choices-change`

## Packing a floor to a target fill

Factories are shaped like a DAG, so columns by depth leave a lot of open
floor: 17 to 35% of a floor is blocks on most goals. Chip designers meet
the same problem placing blocks on a die, and `--pack` borrows two of
their placers. `anneal` packs blocks as a sequence pair (two orders of
the blocks that say which is left of and above which) and anneals the
pair toward the least area plus belt length. `spring` pulls blocks
together along their belts, spreads them back out by area, and slides
them north and west into the gaps. Each pads every block so blocks cover
about the `--fill` asked, then routes the belts with a maze router that
keeps every floor rule, and crops the floor. Without `--fill`, it tries
80% down to 30% and keeps the lowest score, then the fewest crossings,
and straightens the belts of the floor it keeps, then takes out rows and columns only belts cross and nudges blocks so belts run level. When no packed floor routes, blocks stand in columns and the floor says
so.

<!-- golden: layout-floor-pack-anneal -->
```text
$ fac layout floor rip 5 --pack anneal
...
Score: 221 cells, lower is better: 50 of belt, 161 empty, and 10 turns at a cell each. Blocks packed by annealing, as chip floorplanners pack.
Fill: 54% of the floor is blocks, aiming at 80%.
...
  ..........>>>>>>>>v.........>>>>>>>>v..............
  ..AAAAAAA.^DDDDDDD>>BBBBBBB.^CCCCCCC>>EEEEEEEEEEE..
  ..AAAAAAA.^DDDDDDD..BBBBBBB.^CCCCCCC>>EEEEEEEEEEE..
  ..AAAAAAA>+DDDDDDD..BBBBBBB.^CCCCCCC..EEEEEEEEEEE>>
  >>AAAAAAA..DDDDDDD..BBBBBBBv^CCCCCCC..EEEEEEEEEEE..
  ..AAAAAAA..DDDDDDD>>>>>>>>>+^CCCCCCC..EEEEEEEEEEE..
  ..AAAAAAA..DDDDDDD.........>>CCCCCCC..EEEEEEEEEEE..
  ...........DDDDDDD...........CCCCCCC...............
  ...........DDDDDDD...........CCCCCCC...............
```

`--use <alternate recipe>` makes what that alternate makes with it, in
this plan only, so a floor can try a recipe that fills its gaps. Nothing
is logged, and your unlocked alternates (`fac state unlock`) stay as they are.

<!-- golden: layout-floor-use-pack -->
```text
$ fac layout floor rip 5 --use 'steel screws' --pack anneal
...
Score: 158 cells, lower is better: 46 of belt, 106 empty, and 6 turns at a cell each. Blocks packed by annealing, as chip floorplanners pack.
Fill: 63% of the floor is blocks, aiming at 80%.
...
```

Play it: `fac layout floor hmf 1` and `fac layout floor hmf 1 --pack
anneal`, and compare the score, the fill, and the map; add `--fill 40`
and `--fill 60`; try `--pack spring`; then a few `--use` alternates from
`fac recipes --produces screws --alternate` and watch the score.

Cases: `layout-floor-pack-anneal`, `layout-floor-pack-spring`, `layout-floor-pack-json`, `layout-floor-pack-fill`, `layout-floor-pack-too-full`, `layout-floor-use`, `layout-floor-use-pack`, `layout-floor-toward-pack`, `error-layout-floor-bad-pack`, `error-layout-floor-bad-fill`, `error-layout-floor-fill-needs-pack`, `error-layout-floor-use-not-alternate`

## A bus spine in 3D

`--pack spine` lays the floor along a bus spine, like a train line
through a yard: lanes down the middle, blocks either side tapping off it.
Blocks stand on one grid, each column as wide as its own widest block
and each slot as tall as the tallest block in it, so they line up both
ways: a column's blocks share their west side, a slot's their top. A belt
to the next column crosses straight over; the rest drop to the spine, run
along a lane, and rise to what they feed. Where two belts cross, the one
across the flow ramps a level up over the other and back down: 1 m up
over 8 m, a 12.5% slope like a 1 m foundation ramp, just clearing the 1 m belt under it and well
inside the game's 35, every ramp
straight and every turn level, since a belt in the game cannot climb and
turn at once, and every ramp 4 m clear of a corner. Blocks stand as near
what feeds them as they go, so a chain stays together: Steel Pipe beside
its Steel Ingot. Where a ramp has no room, the floor gets rows or columns
added beside the crossing. `fac-view` draws belts as solids with grey
tops and the item's color down their sides, the ramps as slopes and the
raised runs on poles.

<!-- golden: layout-floor-pack-spine -->
```text
$ fac layout floor rip 5 --pack spine
...
Takes 124 m west to east by 48 m north to south, on 96 foundations.
Belts: 7, 2 crossings, 0 loops.
Every crossing goes a level up over the other belt: 4 ramps, each 1 m up over 8 m.
Score: 1256 cells, lower is better: 103 of belt, 1137 empty, and 16 turns at a cell each. Blocks stand on one grid either side of a bus spine, each as near the input side as it goes.
...
  ..............................................................
  ....AAAAAAA.........BBBBBBB....CCCCCCC.........EEEEEEEEEEE....
  ....AAAAAAA.........BBBBBBB....CCCCCCC.........EEEEEEEEEEE....
  ....AAAAAAA>+>>>>>v.BBBBBBB>v..CCCCCCC.........EEEEEEEEEEE>v..
  ..>>AAAAAAA.>>>>>>+>BBBBBBB.v..CCCCCCC..>>>>>>>EEEEEEEEEEE.v..
  ..^.AAAAAAA.......v.........v..CCCCCCC>v^......EEEEEEEEEEE.v..
  ..^.AAAAAAA.......v.........>>>CCCCCCC.>+>>>>>>EEEEEEEEEEE.v..
  ..^...............v............CCCCCCC..^..................v..
  ..^...............v............CCCCCCC..^..................v..
  ..^...............v.....................^..................v..
  ..^...............v.....................^..................v..
  >>^...............v.....................^..................>>>
  ..................v..........>>>>>>>>>>>^.....................
  ..................v.DDDDDDD..^................................
  ..................v.DDDDDDD..^................................
  ..................v.DDDDDDD..^................................
  ..................v.DDDDDDD..^................................
  ..................v.DDDDDDD>>^................................
  ..................>>DDDDDDD...................................
  ....................DDDDDDD...................................
  ....................DDDDDDD...................................
  ..............................................................
  ..............................................................
  ..............................................................
```

Play it: `fac layout floor hmf 1 --pack spine` beside `fac layout floor
hmf 1`; then `cd view && zig build run -- map` and `scene floor hmf 1
--pack spine`, `camera iso`.

Cases: `layout-floor-pack-spine`, `layout-floor-pack-spine-json`, `layout-floor-pack-spine-sides`, `error-layout-floor-spine-fill`

## Folded rows and split floors

Two of the player's ideas for long lines, each behind a flag so a floor
without them stays as it was.

`--fold <machines|auto>` folds each block's machines into rows side by
side, west to east, each row with its own manifolds at its share of the
rate, fed from the block's input side and collected to its output side
along a lane across its north end. A number is the most machines a row;
`auto` gives each block the rows that make it squarest, up to 8. A long
thin block leaves open floor beside it, so folding it cuts the score.

<!-- golden: layout-floor-fold -->
```text
$ fac layout floor hmf 1 --fold auto
...
Takes 172 m west to east by 88 m north to south, on 242 foundations.
...
Score: 2552 cells, lower is better: 272 of belt, 2266 empty, and 14 turns at a cell each. Blocks stand as near what they feed as they go.
...
  D  6 x Constructor at 87.5%, Screws: 28 x 28 m, column 3, in 2 rows
...
```

`--split` compresses early and decompresses late. A step that makes more
items than it takes, counting what belts carry, is decompressing (Screws:
4 out for 1 Iron Rod in). It stands on a local floor by each step that
uses its output, at that step's share in whole machines, so only the
compact item travels between floors; the rest of the plan is the main
floor. fac measures what travels against the same floors with every
decompressing step on the main floor, and the score against one floor.
Floors are laid out apart, each as its own floor: where they stand on the
map and the line between them are not fac's yet.

<!-- golden: layout-floor-split -->
```text
$ fac layout floor rip 5 --split
Split floors: 5 Reinforced Iron Plate per minute.
Decompressing, items out to items in: Screws 4 to 1.
2 floors: the main floor, and a local floor by each step that uses what one makes.
Between floors: 45 items a minute; with decompressing steps on the main floor, 90 items a minute.
Score: 248 cells over every floor; with decompressing steps on the main floor, 278; as one floor, 340.
Machines: 8; as one floor, 8.
  30 Iron Plate from floor 1 to floor 2
  15 Iron Rod from floor 1 to floor 2
...
Floor 2, local, by Reinforced Iron Plate:
...
  >>AAAAAAA...............
  ..AAAAAAA...............
  ..AAAAAAA...............
  ..AAAAAAA>>BBBBBBBBBBB>>
  ..AAAAAAA..BBBBBBBBBBB..
  ..AAAAAAA..BBBBBBBBBBB..
  ..AAAAAAA..BBBBBBBBBBB..
  ..AAAAAAA..BBBBBBBBBBB..
  >>>>>>>>>>>BBBBBBBBBBB..
```

Play it: `fac layout floor hmf 1` against `--fold auto`, then `--fold 2`
(a fixed row length is often worse than auto), then add `--pack anneal`.
`fac layout floor hmf 1 --split` sends 135 items a minute between floors
where keeping screws on the main floor would send 292.5; try `computer 1
--split` (Wire, 2 to 1, stands by Cable) and `plastic 20 --split` (no
step decompresses).

Cases: `layout-floor-fold`, `layout-floor-fold-rows`, `layout-floor-fold-json`, `error-layout-floor-bad-fold`, `layout-floor-split`, `layout-floor-split-two`, `layout-floor-split-json`, `layout-floor-split-none`

## Your state as an event log

`fac state` logs your limits one line at a time in `fac.state`: tier,
power, belt, pipe, where you build, how far you reach, and the nodes you
claim. `state show` replays the log; `state undo` is itself an event. The
log is plain text you may edit by hand; on Windows it may be saved as
UTF-16 or with a byte order mark (unit tests in `src/state/`).

<!-- golden: state-show -->
```text
$ fac state tier 3
$ fac state power 300
$ fac state belt 3
$ fac state origin "-249,899 / -190,381"
$ fac state radius 150
$ fac state show
...
Tier    3
Power   300 MW
Belt    Mk 3
```

Cases: `state-show-empty`, `state-show-json-among-words`, `state-tier`, `state-power`, `state-belt`, `state-pipe`, `state-origin`, `state-radius`, `state-claim`, `state-tier-json`, `state-undo-json`, `state-no-change-json`, `state-undo`, `state-no-change`, `state-file-flag`, `state-show`, `state-show-json`, `state-show-at`, `state-log`, `state-log-json`, `state-log-empty`, `state-hand-edited`, `state-append-no-newline`, `state-claim-unknown`, `state-claim-unknown-json`, `state-undo-nothing`, `state-at-past-end`, `state-bad-log`, `state-bad-log-refuses-append`, `state-cannot-open`, `error-state-no-subcommand`, `error-state-unknown-subcommand`, `error-state-missing-value`, `error-state-bad-tier`, `error-state-bad-origin`, `error-state-undo-argument`, `error-state-flag-not-allowed`, `error-state-bad-at`

## Unlocking alternate recipes

`state unlock` logs an alternate you have unlocked, by name, initials, or
the words of its key. A standard recipe is refused, even where an
alternate's key holds its name: "rotor" is the standard Rotor, not
Alternate: Steel Rotor, whose key is `Recipe_Alternate_Rotor_C`.

<!-- golden: state-unlock-standard-alternate-key -->
```text
$ fac state unlock rotor
fac: Rotor (Recipe_Rotor_C) is a standard recipe; only alternate recipes are unlocked one by one
```

Cases: `state-unlock`, `state-unlock-standard`, `state-unlock-not-found`, `state-unlock-standard-alternate-key`, `state-unlock-standard-json`, `state-unlock-alternate-key-words`

## Plan an item under your limits

`fac plan <item> <rate>` plans whole machines at one shared clock, power
as an upper bound, and mining on the nodes in your reach, and says
whether it fits your state. It exits 1 when it does not fit, and still
prints the plan.

<!-- golden: plan-hmf-power -->
```text
$ fac state power 30
$ fac plan "heavy modular frame" 2
Does not fit.
  binds  power: needs up to 475 MW, budget 30 MW
```

Cases: `plan-hmf`, `plan-hmf-power`, `plan-hmf-reach`, `plan-computer`, `plan-computer-power`, `plan-acu`, `plan-acu-state`, `plan-acu-state-json`, `plan-acu-fits-json`, `plan-acu-claims`, `plan-fluid`, `plan-fluid-json`, `plan-well`, `plan-water`, `plan-alternates`, `plan-state-file`, `error-plan-bad-rate`, `error-plan-missing-rate`, `error-plan-missing-rate-long`, `error-plan-unknown-item`, `error-plan-json-bad-rate`

## What would make it fit, and max

A plan that does not fit says the most that fits, and the radius, claims,
and power budget that would let the rate you asked for fit, as commands to
run. `fac plan <item> max` plans the most that fits.

<!-- golden: plan-suggest -->
```text
$ fac state power 300
$ fac state belt 2
$ fac state origin "-104,000 / -203,000"
$ fac state radius 800
$ fac plan "heavy modular frame" 2
To fit:
  Plan at most 2/3 Heavy Modular Frame per minute: fac plan Heavy Modular Frame max
  Or keep 2 per minute with a radius of 867.83 m and a power budget of 492.5 MW:
    fac state radius 867.83
    fac state power 492.5
```

Cases: `plan-suggest`, `plan-suggest-json`, `plan-suggest-map`, `plan-max`, `plan-max-json`, `plan-max-none`, `plan-max-none-json`, `error-plan-max-only`, `plan-binds-one-tick-over`, `plan-suggest-claim-far`, `plan-suggest-power-past-max`, `plan-suggest-ambiguous-name`

## Machines above your tier

Log your milestone tier and a plan checks every machine it builds against
it: one above your tier binds at any rate, names the milestone that
unlocks it, and the tier to unlock is the suggestion. A tier counts as
every milestone in it. The table is fac's own, from the official wiki
for 1.0, until step 4 reads unlocks from docs.json; recipes are not
checked yet.

The tier meets what you built: a line is logged built only if it fits,
so a machine above your tier stops it; a line already built stands and
is not checked again; and what a freed line feeds a plan is not made
there, so only the machines the plan builds are checked.

<!-- golden: plan-tier-binds -->
```text
$ fac state tier 0
$ fac plan 'reinforced iron plate' 5
...
Does not fit.
  fits   Iron Ore: needs 60 items per minute, 9210 on the whole map with Miner Mk.1
  binds  Assembler: needs tier 2 (Part Assembly), you have tier 0
  fits   Constructor: needs tier 0 (HUB Upgrade 3), you have tier 0
  fits   Miner Mk.1: needs tier 0 (HUB Upgrade 5), you have tier 0
  fits   Smelter: needs tier 0 (HUB Upgrade 2), you have tier 0

To fit:
  No rate of Reinforced Iron Plate fits below tier 2; at tier 2, at most 767.5 Reinforced Iron Plate per minute.
  Unlock tier 2, then log it:
    fac state tier 2
```

<!-- golden: plan-tier-fed -->
```text
$ fac state tier 2
...
$ fac state built rip 5 rotor 4
$ fac state free rip 5 rotor 4
$ fac state origin "-103,000 / -203,000"
$ fac plan 'smart plating' 2
...
Fits.
  fits  power: needs up to 15 MW, 23.625 MW left of the 110 MW budget after 86.375 MW built
  fits  Assembler: needs tier 2 (Part Assembly), you have tier 2
```

Cases: `plan-tier-binds`, `plan-tier-binds-json`, `plan-tier-max-none`, `plan-tier-and-reach`, `plan-tier-water`, `plan-tier-fits`, `plan-goals-tier-binds`, `plan-goals-tier-binds-json`, `plan-goals-tier-and-power`, `state-built-below-tier`, `plan-tier-built-stands`, `plan-tier-fed`, `plan-tier-fed-json`

## Several goals at once

A milestone asks for several parts: one plan makes them all, with what
they share made once and one set of limits. The most that fits scales
every goal together.

<!-- golden: plan-goals-two -->
```text
$ fac plan rip 5 rotor 4
Plan: 5 Reinforced Iron Plate and 4 Rotor per minute.
```

Cases: `plan-goals-two`, `plan-goals-two-json`, `plan-goals-three`, `plan-goals-shared`, `plan-goals-same-item`, `plan-goals-infeasible`, `plan-goals-infeasible-json`, `plan-goals-none-fit`, `error-plan-goals-max`, `error-plan-goals-max-json`, `error-plan-goals-missing-rate`, `error-plan-goals-bad-rate`, `error-plan-goals-unknown-item`, `error-plan-goals-sum-past-max`

## Lines you built

`state built` logs a line you built, as fac plans it now, or one part of
it by id with `--part`. Later plans count its power and nodes as spent;
an undo gives them back.

<!-- golden: state-built-plan-power -->
```text
$ fac state power 60
$ fac state origin "-104,000 / -203,000"
$ fac state radius 1000
$ fac state built rip 5
$ fac plan "smart plating" 2
  binds  power: needs up to 54.0375 MW, 18.5 MW left of the 60 MW budget after 41.5 MW built
```

A line records its power exactly (`power 80/3` where it is no short
decimal), so a plan built part by part adds up to the plan's power:

<!-- golden: state-built-parts-add-up -->
```text
$ fac state power 90
$ fac state origin "-104,000 / -203,000"
$ fac state radius 1000
$ fac state built rip 5 rotor 4 --part iron-ingot
$ fac state built rip 5 rotor 4 --part screws
$ fac state built rip 5 rotor 4 --part iron-plate
$ fac state built rip 5 rotor 4 --part rotor --part reinforced-iron-plate
$ fac state show
Power   90 MW, up to 86.375 MW built, 3.625 MW left
```

Cases: `state-built`, `state-built-json`, `state-built-plan-power`, `state-built-plan-node`, `state-built-show`, `state-built-show-json`, `state-built-undo`, `state-built-undone-plan`, `state-built-not-fit`, `state-built-not-fit-json`, `state-built-no-reach`, `state-built-not-found`, `state-built-bad-log`, `error-state-built-max`, `state-built-part`, `state-built-part-json`, `state-built-part-nested`, `state-built-part-plan`, `state-built-part-plan-json`, `state-built-part-rest`, `state-built-part-show`, `state-built-part-show-json`, `state-built-part-all-built`, `state-built-part-already`, `state-built-part-not-found`, `state-built-part-not-found-json`, `state-built-part-near`, `state-built-part-undo`, `state-built-old-line-show`, `state-built-old-line-plan`, `state-built-parts-add-up`, `state-built-parts-add-up-log`, `state-built-rounded-power-show`, `state-built-power-rounded-when-too-fine`

## Commit, build, and plan on top

The play loop: move (`state origin`), plan, commit, build (`state built`),
then explore the next plan on top. `state commit` logs the plan you will
build next, recorded as a built line is (goals, steps, power, nodes), and
it must fit. Until it is built, it holds its power and nodes from every
other plan; its own plan shows its parts `committed`, and `state show`
lists them. `state built` with no goals marks the latest committed plan
at your origin (else the latest anywhere) built, all of it, as committed
(on its nodes, wherever you moved since),
or with `--part <id>` that part and every part that feeds it; built on an
output, its inputs are built too.

<!-- golden: state-commit-built-rest -->
```text
$ fac state power 300
$ fac state origin "-104,000 / -203,000"
$ fac state radius 1000
$ fac state commit hmf 1
$ fac state built --part modular-frame
$ fac state built
Your committed plan is built in full: plan the next one on top of it.
```

A committed plan holds what it has left from the next plan you explore:

<!-- golden: state-commit-plan-other -->
```text
$ fac state power 90
$ fac state origin "-104,000 / -203,000"
$ fac state radius 1000
$ fac state commit rip 5
$ fac plan rotor 4
  fits  power: needs up to 44.875 MW, 48.5 MW left of the 90 MW budget after 41.5 MW committed
```

Cases: `state-commit`, `state-commit-json`, `state-commit-built`, `state-commit-built-after-move`, `state-commit-built-json`, `state-commit-built-part`, `state-commit-built-rest`, `state-commit-show`, `state-commit-show-json`, `state-commit-plan`, `state-commit-plan-other`, `state-commit-plan-other-json`, `state-commit-not-fit`, `state-commit-not-fit-json`, `state-commit-twice`, `state-commit-undo`, `state-built-nothing-committed`, `state-built-nothing-committed-json`, `state-commit-bad-log`, `error-state-commit-max`

## Factories at places

A factory is a place and its goals. Every commit and built line records
the origin it was planned at, so `fac state origin` to a new place and the
same goals plan a new factory there, with its own parts and nodes near it,
while what the first factory spends stays spent. Back at a place, a plan of
its goals builds on its parts; `--part <id>` names a part of the factory at
your origin, and `state built` alone logs the latest committed plan here,
at its own place. `state show` lists parts by factory, place then goals. A
line logged before places has no place and is of its goals' factory
anywhere, as before.

<!-- golden: state-places-built-two -->
```text
$ fac state power 120
$ fac state origin "-104,000 / -203,000"
$ fac state radius 1000
$ fac state built rip 1
$ fac state origin "-103,000 / -203,000"
$ fac state built rip 1
Logged event 6 to fac.state: built Desc_IronPlateReinforced_C 1; steps Recipe_IronPlateReinforced_C 1 at 20%, Recipe_IronPlate_C 1 at 30%, Recipe_Screw_C 1 at 30%, Recipe_IronRod_C 1 at 20%, Recipe_IngotIron_C 1 at 40%; takes Desc_OreIron_C 12 from Desc_IronPlateReinforced_C 1 at -104,000 / -203,000; power 8.3; origin -103,000 / -203,000
```

Cases: `state-places-built-two`, `state-places-built-two-json`, `state-places-plan`, `state-places-plan-json`, `state-places-plan-back`, `state-places-built-again`, `state-places-part-at-b`, `state-places-part-of-a`, `state-places-commit-two`, `state-places-commit-plan`, `state-places-show`, `state-places-show-json`, `state-places-undo`, `state-places-old-line-elsewhere`, `state-places-old-line-built-elsewhere`, `state-places-bad-log`

## A factory feeds the next

What a factory makes is spoken for, until you free it for other factories
with `state free`: all it makes (its goals at their rates), or a rate of
one item. fac records which factory, by goals and place. A plan of any
other factory, other goals or the same goals at another place, then takes
what it needs of that first, never more than is freed or than the factory
makes, shows it in the flow as "from another factory" with that factory's
place and how far it is, and plans only the rest. A line built or
committed on it records what it `takes` (and from where), so no later plan
takes it again; an undo frees it back or takes the free back. `max` plans
again until it finds the most that fits, since what is freed does not grow
with the rate.

Built at one place, freed, and planned at another: 2 Smart Plating 10 m
away take 2 Reinforced Iron Plate and 2 Rotor from the first factory, one
Assembler, 15 MW, where from ore they need 54.0375 MW and do not fit:

<!-- golden: state-free-elsewhere-plan -->
```text
$ fac state power 110
$ fac state origin "-104,000 / -203,000"
$ fac state radius 1000
$ fac state built rip 5 rotor 4
$ fac state free rip 5 rotor 4
$ fac state origin "-103,000 / -203,000"
$ fac plan "smart plating" 2
  fits  power: needs up to 15 MW, 23.625 MW left of the 110 MW budget after 86.375 MW built
2             Reinforced Iron Plate  from another factory         belt Mk 1
  2  Reinforced Iron Plate  from the factory for 5 Reinforced Iron Plate and 4 Rotor/reinforced-iron-plate  at -104,000 / -203,000  10 m away
```

Cases: `state-free`, `state-free-json`, `state-free-plan`, `state-free-plan-json`, `state-free-plan-more`, `state-free-plan-some`, `state-free-plan-own`, `state-free-more-than-made`, `state-free-nothing-built`, `state-free-undo`, `state-free-undone-plan`, `state-free-built-on`, `state-free-show`, `state-free-show-json`, `state-free-taken-plan`, `state-free-plan-max`, `state-free-plan-rip-max`, `state-free-all-fed`, `state-free-bad-log`, `error-state-free-max`, `state-free-elsewhere-plan`, `state-free-elsewhere-plan-json`, `state-free-elsewhere-built`, `state-free-elsewhere-show`, `state-free-elsewhere-log`, `state-free-same-goals-elsewhere`, `state-free-from-elsewhere`, `state-free-two-factories-here`, `state-free-two-factories-away`, `state-free-commit-holds`, `state-free-commit-built`

## A built-on node feeds the next

A node holds one extractor, so no plan stands on a node a built line
stands on. But a line's extractors below 100% leave the rest of each of
their nodes unmined, and a plan of another factory takes that first, from
nodes in its reach, before it reaches further for a new node: run that
factory's extractors faster and belt the rest over. The plan counts what
they draw more; a line built or committed on it records what it `takes`,
so no later plan takes it again.

Iron Plate built on a pure node, then Screws in reach of it, with no new
node:

<!-- golden: mined-plan -->
```text
$ fac state origin "-1,291 / -68,497"
$ fac state radius 605
$ fac state built "iron plate" 16
$ fac plan screws 32
8                 Iron Ore  from another factory              belt Mk 1
  8  Iron Ore  mined on the nodes of the factory for 16 Iron Plate: run its extractors faster  at -1,291 / -68,497  0 m away
  Power                 up to 6.733333 MW
```

Cases: `mined-plan`, `mined-plan-json`, `mined-built`, `mined-taken-plan`

## Usage errors and the JSON contract

Usage errors exit 2 and print nothing on stdout. With `--json`, every
failure is one JSON object on stderr, and every number in JSON output has
an exact `_fraction` beside it. `docs/agents.md` is the contract.

<!-- golden: error-json-not-found -->
```text
$ fac item computr --json
  "error": "not_found",
  "message": "no item matches 'computr'",
```

Cases: `error-unknown-command`, `error-unknown-flag`, `error-flag-not-allowed`, `error-missing-value`, `error-repeated-flag`, `error-missing-query`, `error-unexpected-argument`, `error-flag-before-command`, `error-json-usage`

## The playthrough

The quick start in `README.md` and the play skill
(`.claude/skills/play/SKILL.md`): set up a state, plan Heavy Modular
Frames, Computers, and Adaptive Control Units. Play it last, as the check
of everything together.

<!-- golden: play-quick-start -->
```text
$ fac state power 300
$ fac state belt 2
$ fac state origin "-104,000 / -203,000"
$ fac state radius 1000
$ fac plan heavy modular frame 1
Fits, up to 1.243523 Heavy Modular Frame per minute.
```

Then `fac plan acu 1`, `fac plan acu max`, and `fac plan computer 1` in
the same folder.

Cases: `play-quick-start`, `play-state`, `play-acu-json`, `play-acu-max`, `play-computer`
