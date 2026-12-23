# Driving fac from an agent

fac is built to be called by an AI agent that talks a factory through with
a player (ROADMAP.md, Vision). This page is for that agent: how to call fac,
what comes back, and how to explore a supply chain with the commands that
exist today. Every command below runs on the current build.

To play along with a player through a playthrough (their words to state
events, plans, what to change next, and a build list for the game), use
the `play` skill, `.claude/skills/play/SKILL.md`. This page is its
reference.

## The contract

- Add `--json` to every call. JSON is the API: a field is only ever added,
  never renamed or removed (ROADMAP.md Q2.2). Text output is for people and
  may change.
- `--json` may go anywhere, also before the command: `fac --json item water`.
- Exit codes: 0 success, 1 the query failed (not found, ambiguous, not a raw
  resource, not an alternate recipe, a plan that does not fit the state,
  or `fac state undo` with nothing left to undo), 2 usage error. Results go to stdout; diagnostics to stderr.
- With `--json`, a failure prints nothing on stdout and one JSON object on
  stderr (below). Read stderr whenever the exit code is not 0.
- `fac help --json` describes every command, flag, exit code, and the
  failure shape, with one working example per command. Read it once at the
  start of a session instead of relying on this page.

## Names and keys

Every item, recipe, and machine has a display name and a key:
`Heavy Modular Frame` is `Desc_ModularFrameHeavy_C`; its recipe is
`Recipe_ModularFrameHeavy_C`; the Manufacturer is `Build_ManufacturerMk1_C`.

- Names match loosely: case, spaces, and punctuation are ignored, so
  `heavy modular frame`, `Heavy-Modular-Frame`, and `ModularFrameHeavy` (the
  short key) all work.
- When no name or short key matches loosely, initials do, as players
  shorten names: `hmf` is Heavy Modular Frame, `acu` Adaptive Control
  Unit, `rip` Reinforced Iron Plate, `eib` Encased Industrial Beam, `al` AI
  Limiter. Each word gives its first letter, and a run of digits gives
  every digit (`mm1` is Miner Mk.1); punctuation and hyphens split words
  (`Heat-Fused Frame` is `hff`). A name of one word has no initials. A
  recipe named `Alternate: Pure Iron Ingot` answers to `apii` and to the
  initials after the colon, `pii`, so `fac state unlock pii` works. A loose
  match always wins over initials, so no name means anything new. Initials
  that several names share fail as `ambiguous` with every match: `fac item
  sp` lists Smokeless Powder, Smart Plating, and Steel Pipe.
- Positional words are joined with spaces, so `fac item heavy modular frame`
  needs no quotes. A flag value with spaces does: `--produces "iron plate"`.
- An item and its recipe often share a name. That is fine: `fac item` looks
  only at items and `fac recipe` only at recipes.
- Some names are shared within one kind (two recipes are named
  `Turbo Rifle Ammo`). Then the lookup fails as `ambiguous` and lists every
  match with its key. Once you have a key, use it: keys never collide.

## Failures

```
$ fac item computr --json          # exit 1, stdout empty, stderr:
{
  "error": "not_found",
  "message": "no item matches 'computr'",
  "exit_code": 1,
  "query": "computr",
  "candidates": [
    {
      "key": "Desc_Computer_C",
      "name": "Computer"
    },
    {
      "key": "Desc_ComputerSuper_C",
      "name": "Supercomputer"
    }
  ]
}
```

`error` is one of `usage`, `not_found`, `ambiguous`, `not_raw`,
`not_alternate`, `infeasible`, `overlap`, `failed`. `candidates` are the nearest names
(typos allowed) for `not_found`, every match for `ambiguous`, the nearest
commands or flags for `usage` (`fac recipies` suggests `recipes`), and the
thing that was found for `not_raw` and `not_alternate` (`fac state unlock`
given a standard recipe). `failed` is anything else: a log fac cannot read
or write, nothing left to undo, `--at` past the end, or a number past what
fac computes exactly. Retry with a candidate's `key` rather than guessing a new
spelling. `infeasible` from `fac plan` adds three fields: `limits`, the
binding ones; `suggestions`, what makes the plan fit; and `plan`, the whole
plan (see Planning a goal). From `fac state built` and `fac state commit`
it adds `limits` only: the line does not fit, so nothing was logged (see
Built lines). `overlap` from `fac layout` adds `layout`, the whole layout
with the overlapping pairs (see Layouts).

## Commands and their JSON

Top-level fields of each command's JSON. Nested `{key, name}` objects name
an item, recipe, or machine.

| Command | Fields |
|---|---|
| `items` | `items: [{key, name, form, raw, sink_points}]` |
| `item <name>` | `key, name, form, unit, raw, sink_points, description, default_source, default_recipe, extracted_by, produced_by, consumed_by` |
| `recipes [--machine m] [--produces i] [--consumes i] [--alternate]` | `recipes: [{key, name, machine, alternate, outputs}]` |
| `recipe <name>` | `key, name, machine, alternate, role, default_for, cycle_seconds, power_mw, power_range_mw, inputs, outputs` |
| `machines` | `machines: [{key, name, kind, power_mw, variable_power, size_cm, unlock}]` |
| `machine <name>` | `key, name, kind, description, power_mw, variable_power, recipes, extractor, size_cm, unlock` |
| `resources` | `map_version, resources: [{key, name, form, unit, extracted_by, nodes, well_satellites, wells, map_max_per_minute}]` |
| `resource <name>` | `key, name, form, unit, map_version, nodes, well_satellites, wells, extraction, map_max_per_minute` |
| `plan <item> <rate\|max> [<item> <rate> ...] [--byproduct item=picks ...] [--export item ...] [--pass item ...] [--import item ...]` | `item, unit, per_minute, goals, state, fits, limits, suggestions, flow, steps, extraction, parts, taken_in, surplus, sinks, exported, byproducts, choices_from_log, fed, totals, notes` |
| `help` | `name, version, usage, commands, flags, exit_codes, notes, numbers, errors` |
| `help <command or group>` | `commands, flags, notes`: the entries of `help --json` for that command, or each command of a group such as `state`, and the flags they take; `notes` says how fac-view's window works for `map` and `design`, else null |
| `version` | `name, version` |
| `layout row\|pair <machine> <n>`, `layout grid <machine> <n> <rows>`, with `[--pitch m] [--yaw deg] [--floors n]`, pair `[--aisle m]` | `arrangement, machine, per_row, rows, floors, count, yaw_degrees, pitch_cm, pitch_least_cm, pitch_given, row_pitch_cm, aisle_cm, floor_height_cm, size_cm, bounds_cm: {min, max}, foundations_per_floor, overlaps: [{a, b}], overlap_count, placements: [{number, at_cm: {x, y, z}, yaw_degrees}]` |
| `layout floor <item> <rate\|max> [<item> <rate> ...] [--in side] [--out side] [--byproduct item=picks ...] [--export item ...] [--pass item ...] [--import item ...] [--pack columns\|anneal\|spring\|spine] [--fill percent] [--fold machines\|auto] [--use alternate ...]` | `goals, fits, no_rate_fits, limits, in, out, cell_m, width, height, foundations, blocks: [{label, column, recipe, machine, machines, rows, clock_percent, at: {x, y, width, height}, inputs, outputs: [{item, unit, per_minute, line, manifold_m}]}], inputs, outputs: [{item, unit, per_minute, at: {x, y}, surplus, sink, to, overflow, passed_per_minute}], ingress: {at, station: {x, y, width, height}, column, path, items: [{item, unit, per_minute}]}, belts: [{item, unit, per_minute, line, from, to, loop, byproduct, overflow, path: [{x, y}]}], risks: [{block, item, unit, recycled, fresh, loop, overflow}], exported, byproducts, crossings, ramps, lifts, level_crossings, ramp_rise_m, ramp_run_m, routes: [{belt, points: [{x, y, level}]}], loops, fitness, belt_cells, empty_cells, bends, columns_by, placed_by, fill_target, pack_asked, block_cells, choices_from_log, map` |
| `layout floor <item> <rate> ... --split` | `goals, decompressing: [{recipe, ratio}], links: [{item, unit, per_minute, from, to}], items_per_minute, fluid_per_minute, score, machines, kept: {items_per_minute, fluid_per_minute, score, machines}, one_floor: {score, machines}, floors: [{number, kind: main\|local, by, floor}]`, each `floor` as `layout floor` gives one |
| `scout <item> <rate> [<item> <rate> ...] [--near "x / y"] [--within m] [--events]` | `goals, radius_m, radius_set, near, within_m, places, covered, counts, candidates: [{rank, place_node, place, toward, fits, binds, cost_m, length_m, spur_m, longest_spur_m, stations, most_per_station, resources, power_mw, nearest_factory_m, transport}]` |
| `nodes [--resource r] [--near "x / y"] [--within m]` | `map_version, near, within_m, nodes: [{id, resource, unit, purity, site, well, position, distance_m, fastest, per_minute}], totals` |
| `state tier\|power\|belt\|pipe\|origin\|radius\|claim\|unlock <value>`, `state commit <item> <rate> ... [--pack placer]`, `state built [<item> <rate> ...] [--part id ...] [--pack placer]`, `state free <item> <rate> ...`, `state pack <placer> [<item> <rate> ...] [--origin "x / y"]`, `state rail "<line>; stop <n>; stop <n>; ..."`, `state undo` | `path, logged, number, event, undoes, undone_event, note` |
| `state show [--at n]` | `path, exists, events, replayed, tier, power_mw, belt, pipe, origin, radius_m, claimed: [{id, resource, purity, site, position, distance_m}], unlocked, built: [{goals, power_mw, nodes, share, parts, makes, steps, origin, takes, choices}], built_power_mw, power_left_mw, built_nodes, committed: [{goals, power_mw, held_power_mw, nodes, steps, origin, takes, choices}], factories: [{origin, goals, built, committed}], freed: [{items, from, origin}]` |
| `state log` | `path, exists, events: [{number, event, undoes, undone_by}]` |
| `world` | `path, exists, power_mw, built_power_mw, factories: [{number, place, goals, status, built_lines, committed_plans, built_power_mw, nodes, committed_power_mw, committed_nodes, choices, transport, floor}], balance: {power: {budget_mw, built_mw, committed_mw, spare_mw}, items: [{item, unit, status, made_per_minute, left_per_minute, taken_per_minute, stored_per_minute, sunk_per_minute, net_per_minute, makers, takers}]}, rails: [{number, stops, trains, via: [{leg, at}], cars: [{car, stop, job, item}]}]` |
| `sheet [<n>] [--pack placer]` | `path, number, factories, place, goals, status, floor: {width_m, height_m, foundation_m, foundations, foundations_across, foundations_down, in, out, placed_by, crossings, ramps, lifts}, bring: [{kind, key, name, count, unit: buildings\|m, cost_units}], power_mw, power: {pole, machines_a_pole, floor_poles, floor_lines, floor_poles_mk2, floor_poles_mk3, nodes: [{id, purity, position, distance_m, poles, lines, cables}], unplaced}, costs: [{item, amount}], mine` (as `plan`'s `extraction`), `transport` (as `plan`'s), `inputs, outputs` (as `layout floor`'s), `blocks: [{label, column, recipe, machine, machines, rows, clock_percent, x_m, y_m, width_m, height_m, foundation_x, foundation_y, yaw_degrees, inputs, outputs, splitters, mergers}], belts: [{item, unit, per_minute, line, from, to, length_m, lifted, loop}], unknown, map`; text is a Markdown checklist |

Numbers:

- Rates are per minute, per machine, at 100% clock speed. Inputs and
  outputs carry both `per_cycle` and `per_minute`; `cycle_seconds` is the
  recipe's cycle.
- Solids count in items; fluids in cubic meters. Every flow carries its
  `unit` (`items` or `m3`).
- Every number is exact in fac. JSON prints it as a decimal rounded to 6
  places, and a field `x` that holds one is always followed by
  `x_fraction`, the same value exactly as a string in lowest terms:
  `"10/3"`, `"-3/2"`, or `"20"`; `null` when `x` is `null`. The tables
  here list only `x`. Compute with the fractions, never with the rounded
  decimals: `"per_minute": 3.333333, "per_minute_fraction": "10/3"`. A
  fraction reads as `[-]digits[/digits]`; parse it with your language's
  exact rationals (Python's `fractions.Fraction("10/3")`). Counts that
  are whole by nature (`machines`, `count`, `events`) are plain integers
  with no fraction, and so are map positions and machine sizes in
  centimeters.
- `power_mw` is the machine's draw; for a recipe whose power varies over a
  cycle it is the average, and `power_range_mw` holds `{min, max}`.
- `size_cm: {width, length, height}` is the box a machine takes, in whole
  centimeters: the official wiki's size, used as its clearance box
  (satisfactory-calculator.com's for Converter, Packager, and Quantum
  Encoder, which the wiki gives none for). Width and length lie across the
  floor in the order the wiki gives them, so either may be the longer
  (Blender is 18 x 16 m); height is up. `fac machine
  constructor` reads `Size: 8 x 10 m, 8.5 m tall.`; JSON gives
  `"size_cm": {"width": 800, "length": 1000, "height": 850}`. docs.json
  holds no sizes, so fac owns them (`machine_sizes` in
  `src/catalog/catalog.zig`). The wiki does not say which side holds the
  inputs, so a layout (`fac layout`) places boxes, not ports. `null` if a
  game update adds a machine fac has no size for.

## Defaults: the recipe fac picks

`fac item` says where an item comes from by default: `default_source` is
`raw` (extracted), `unmade` (no recipe fac knows makes it: gathered, from
power plants), or `recipe`, and then `default_recipe` names the recipe and
machine. `fac recipe` says the recipe's `role` (production, packaging,
unpackaging, conversion, byproduct_recovery, event) and which items it is
the default for (`default_for`). The rule is written once, in
`src/resolve/resolve.zig`: a standard recipe before an alternate, a main
output before a byproduct, and a short list of named preferences where the
game offers a real choice. A recipe that MAM research unlocks counts as
standard, though the data marks it alternate, since it needs no hard drive:
Turbofuel defaults to the Turbofuel recipe that way.

## Map positions

Positions are the game's units (centimeters), written as the map shows
them: `"-104,000 / -203,000"` is x / y. Thousands separators are optional
(`--near=-104000/-203000` also works). `--within` is a radius in meters,
default 300; distances are horizontal. In JSON a node's `position` is
`{x, y, z}` in centimeters and `distance_m` is in meters.

```
$ fac nodes --near "-104,000 / -203,000" --within 500 --resource "iron ore" --json
```

returns the two iron nodes in reach, nearest first: an impure one at
390.79 m and a normal one at 499.08 m, each with the `fastest` extractor
that stands on it (Miner Mk.3) and its `per_minute` (120 and 240), and
`totals` summing them (360 items per minute).

## The player's state

fac keeps what the player has told it as an event log: a text file,
`fac.state` in the current directory unless `--state <path>` names another.
Each `state` command that changes something appends one line; `state show`
replays the lines in order. Run fac in the player's save folder, or pass
the same `--state` on every call.

```
$ fac state origin "-104,000 / -203,000" --json   # where they build
$ fac state radius 500 --json                     # how far nodes may be, m
$ fac state claim BP_ResourceNode632 --json       # a node id from fac nodes
$ fac state unlock pure iron ingot --json         # alternates only
$ fac state tier 3 --json                         # also power <MW>, belt <Mk>, pipe <Mk>
$ fac state commit rip 5 --json                   # the plan they will build next
$ fac state built --json                          # they built it: the latest commit
$ fac state built --part screws --json            # or only a part of it, by its id
$ fac state built rip 5 --json                    # a line they built, as planned
$ fac state free screws 60 --json                 # what a factory you built makes now feeds other factories
$ fac state undo --json                           # cancels the latest event
$ fac state show --json
```

- A value already in effect is not logged: `logged` is false, exit 0.
- `note` is null, but for a commit (what it holds) and for a line built of
  a committed plan (whether any of that plan is left).
- `undo` is an event too. It cancels the latest event still in effect, so
  undos step back one at a time; there is no redo (log the value again).
  With nothing left to undo it fails, exit 1. `undoes` is the number of the
  event an undo cancels, as `state log` numbers them.
- `claim` takes a node's exact `id` from `fac nodes`; `unlock` takes an
  alternate recipe's name or key (`pure iron ingot` finds Alternate: Pure
  Iron Ingot), or the words of its key when no recipe answers to the name
  (`coal 1` is `Recipe_Alternate_Coal_1_C`, Alternate: Charcoal). It
  refuses a standard recipe as `not_alternate`, with that recipe as the
  candidate (`rotor` is the standard Rotor, not Alternate: Steel Rotor,
  whose key holds `Rotor`), and names every alternate that shares a name
  as `ambiguous`.
- `state show --at n` replays only the first n events: what the state was
  then.
- A log line fac cannot read (hand edited, or naming a node or recipe the
  data no longer has) fails every state command with its line number, so
  nothing is appended to a log fac misreads. The log is plain text; the
  player may fix it by hand.
- fac writes the log as UTF-8. It also reads one saved as UTF-8 with a byte
  order mark or as UTF-16 with one, LE or BE (PowerShell 5's `>` writes
  UTF-16 LE), and appends to such a log in its own encoding.
- A machine's `unlock` is `{tier, milestone}`: the milestone tier and the
  milestone that unlocks it in Satisfactory 1.0 (`fac machine assembler`:
  tier 2, Part Assembly). fac owns this table, read from the official
  wiki, until step 4 reads unlocks from docs.json; `null` for a machine it
  does not know. A plan checks its machines against `fac state tier`
  (below); recipes are not checked against the tier yet, and claims are
  not checked against the radius.

### Built lines

A playthrough goes plan, build, then "what's next?" on top of what stands.
`fac state built <item> <rate> ...` records a line the player built and
keeps: fac plans its goals under the state as it is now, exactly as `fac
plan` would, and logs what that plan spends. Every later plan counts it as
spent:

- **Power.** The power limit's `available` is the budget less what built
  lines draw, never below 0, and its `message` says so ("power: needs up
  to 54.0375 MW, 18.5 MW left of the 60 MW budget after 41.5 MW built").
  `suggestions.power_mw` is the budget to set: the plan's power plus the
  built lines'.
- **Nodes.** No extractor goes on a node a built line stands on, in reach
  or on the map, and no suggestion counts or names one. A supply limit's
  `message` ends "not counting 1 built-on node".
- **Outputs are spoken for.** What a built line makes feeds what the player
  built it for, so a plan of other goals never uses it as supply: it makes
  everything it needs anew. A plan note says so. The exceptions are a
  plan of the line's own goals (see Parts), and output the player freed
  for other factories (see Freed output).

The plan's `state` adds `built` (how many lines), `built_power_mw`, and
`built_nodes` (how many nodes they stand on). Goals work as in `fac plan`:
several in one event (`fac state built rip 5 rotor 4`), or one line per
event; an item named twice is one goal. `max` is not a rate here (exit 2):
plan with `max` first, then log the rate it gave.

The event records facts, not a recipe to plan again: the goals, each step
the plan runs (its recipe key, whole machines, and clock), the power it
draws at most, and the node ids the plan picked, so the state keeps its
meaning when the map or game data changes. Every number is exact: a
decimal where it has at most 6 places, else a fraction (`power 80/3`,
`at 800/9%`), so the parts of a plan built one by one add up to the
plan's power. Only when a line's exact power and the log's other built
lines would add past what fac computes exactly is its power rounded up
to 6 decimals instead; a hand-edited line that does so is refused with
its line number. A line logged when power was rounded to 6 decimals
reads as the decimal it says.

```
built Desc_IronPlateReinforced_C 5; steps Recipe_IronPlateReinforced_C 1 at 100%, Recipe_IronPlate_C 2 at 75%, Recipe_Screw_C 2 at 75%, Recipe_IronRod_C 1 at 100%, Recipe_IngotIron_C 2 at 100%; power 41.5; nodes BP_ResourceNode123_5084; origin -104,000 / -203,000
```

`origin` is where the line was planned: the state's origin when it was
logged, left out when the state sets none (see Factories at places).
A line logged before fac recorded steps (`built <goals>; power <MW>;
nodes <ids>`) still replays as it did: its power and nodes are spent and
what it makes is spoken for, but no plan builds on it.

#### Parts

Every step of a plan is a part, with a short id that stays the same from
run to run: the name of the first item the step makes, in lowercase with
hyphens (`iron-plate`, `screws`), or the item's key when another item's
name gives the same id. `fac plan` lists them as `parts: [{id, state,
item, recipe, machine, machines, clock_percent, machines_exact}]`, the
planned steps first, then the steps of lines already built of this plan;
each `steps` row adds `part` (its id) and `state` (`planned` or
`committed`). A part's `state` is
`planned`, `committed` (the plan is committed, see Committed plans), or
`built`; a later step will add `placed`.

`fac state built <goals> --part <id>` logs one part built: the step, and
every step that feeds it, at exactly the share of the plan they make. It
records the ids and what the part makes:

```
built Desc_IronPlateReinforced_C 5; part screws; makes Desc_IronScrew_C 60; steps Recipe_Screw_C 2 at 75%, Recipe_IronRod_C 1 at 100%, Recipe_IngotIron_C 1 at 50%; power 12.625; nodes BP_ResourceNode123_5084; origin -104,000 / -203,000
```

Repeat `--part` for more: each named step runs whole, so `--part
iron-ingot --part screws` logs all the ingots, those the screws use and the
rest (`makes Desc_IronScrew_C 60 Desc_IronIngot_C 45`); a part the others
use up in full adds no id. `--part` matches an id exactly, then loosely as names do (`iron
plate`, `ir`). An id the plan does not have fails, exit 1, `not_found`,
with the plan's parts as `candidates` (`key` is the id); one already built
fails with `failed`.

A later plan of the same goals at the same rates (any order), from the
same origin, builds on the lines logged with steps there: what they make counts as made, so it plans
only the rest. Its `flow` shows a built item with `source` `built`, its
`parts` list the built steps with `state` `built`, and a plan note says
how many lines it builds on. Such a plan offers no lower rate
(`suggestions.max_per_minute` and `max_rate` are `null`): the same goals
at another rate are another factory. `fac state built <goals>` without
`--part` then logs the rest; when nothing is left it logs nothing, exit
1. Lines of other goals stay spoken for. A node a built part stands on is
taken whole, so the rest may mine another node even when that one has
room.

Nothing is logged, exit 1, when:

- the line does not fit the state (`infeasible`, with the binding
  `limits`): log what changed first, such as more power, or a higher
  tier when a machine is above yours, then the line;
- the plan picks no nodes for a resource because the state sets no origin
  and radius (`failed`): set them, or claim the nodes the line stands on;
- `--part` names no part of the plan (`not_found`), or every part named,
  or the whole plan, is already built (`failed`).

`state show` lists `built: [{goals: [{item, unit, per_minute}], power_mw,
nodes: [id], share, parts: [id], makes, steps}]` in log order: `share` is
`whole`, `parts` (logged with `--part`; `parts` holds the ids and `makes`
what they make, else `[]` and `null`), or `rest` (logged without `--part`
after parts of the plan were built); `steps: [{part, recipe, machine,
machines, clock_percent}]` is `null` for a line logged before fac recorded
steps; `origin` is `{x, y}` in centimeters, or `null` for a line logged
without one. The text lists the parts by factory (see Factories at
places). It also lists `built_power_mw` (0 with none),
`power_left_mw` (the budget less it, below 0 when the lines draw more;
`null` without a budget), and `built_nodes`, the nodes they stand on, as
`claimed` rows. `undo` gives a line's power and nodes back, as for any
event. Belts are not spent: a belt's Mk is a tier the player has, not a
capacity a line uses up.

### Committed plans: move, plan, commit, build

The play loop is move (`state origin`), plan, commit, build: the player
checks in the plan they chose, builds it, marks that checkpoint built, and
explores the next plan on top. `fac state commit <item> <rate> ...` logs
the plan they will build next, planned and recorded exactly as `fac state
built` records a line (goals, steps, power, nodes), and like a built line
it must fit, or nothing is logged (`infeasible`, with `limits`):

```
commit Desc_IronPlateReinforced_C 5; steps Recipe_IronPlateReinforced_C 1 at 100%, Recipe_IronPlate_C 2 at 75%, Recipe_Screw_C 2 at 75%, Recipe_IronRod_C 1 at 100%, Recipe_IngotIron_C 2 at 100%; power 41.5; nodes BP_ResourceNode123_5084; origin -104,000 / -203,000
```

With `--toward "<x> / <y>"` (or `best`, as on `plan`), the plan is made
along that transport line and the line is kept with the factory: `;
toward <x> / <y>` after its `origin`, a choice like its sides. With no
origin there is no line to keep. `--toward best` that finds no line logs
nothing, exit 1 (`failed`). `state show`'s `choices` gain `toward` (a
map point, or `null`). `fac state built` with no goals and a `--toward`
replans the committed goals along the new line rather than logging the
commit as it stands.

Until lines built of its factory, its place and goals, cover it, a committed plan holds its power,
less what those lines draw, and its nodes no built line stands on, from
every plan of another factory: their power limit's `message` says "after 41.5
MW committed" (or "built and committed"), a supply limit's ends "not
counting 1 built-on or committed node", and a plan note says what the
committed plans hold. A plan's `state` adds `committed` (how many committed
plans are in effect), `held_power_mw`, and `held_nodes` (what those of
other factories hold from this plan). A plan of the committed goals
themselves, from the same origin, holds nothing from itself: its planned
parts show `state` `committed` (steps too), and a note says to log it
built. Committing goals already committed at the origin logs nothing,
exit 1 (`failed`).

`fac state built` with no goals logs the latest committed plan at the
state's origin, or when none is there the latest of all, planned at its
own origin wherever the player stands: as
committed, its steps, power, and nodes unchanged, when nothing of it was
built since (whatever the state says now, as the player built what they
committed); else what is left of it, planned now. With `--part <id>`, it
logs only that part and every step that feeds it, planned now. With goals, it works as before. With nothing committed it logs
nothing, exit 1 (`failed`): commit first, or name what was built. A
committed plan is built in full when a line of its goals logged since is
the rest of its plan, or the lines logged since run each of its steps'
recipes on as many machines at 100% clock, or more; `note` says which.

`state show` lists `committed: [{goals, power_mw, held_power_mw, nodes:
[id], steps: [{part, state, recipe, machine, machines, clock_percent}],
origin}]` in log order, the last the latest: `power_mw` as committed,
`held_power_mw` what it still holds, and each step `committed`, or
`built` once lines of its factory built since run it in full. `undo`
cancels a commit as any event. A log without commits replays as it did.

### Factories at places

A factory is a place and its goals: the lines planned at one origin for
the same goals at the same rates. Every commit and built line records
the origin it was planned at (`; origin -104,000 / -203,000`), so the
player can build "1 Reinforced Iron Plate here" and "1 over there" as two
factories, each with its own parts:

```
$ fac state origin "-104,000 / -203,000" --json
$ fac state built rip 1 --json          # factory A, on BP_ResourceNode123_5084
$ fac state origin "-103,000 / -203,000" --json
$ fac plan rip 1 --json                 # factory B: planned in full, A's power and node spent
$ fac state built rip 1 --json          # logged, on BP_ResourceNode55_1215
```

- **The origin names the factory.** A plan, `commit`, `built <goals>`,
  and `--part <id>` all mean the factory of their goals at the state's
  origin. To work on a factory elsewhere, log its origin first (`fac
  state origin`): the plan needs that origin anyway to pick nodes near
  the factory, so a factory's place and the plan's origin never
  disagree, and no other name is needed. `fac state show` gives each
  factory's place to copy, and `undo` takes a move back.
- **Another place is another factory.** A plan of the same goals from
  another origin builds on nothing of the first: it plans everything,
  on nodes near its origin, with the first's power and nodes spent, and
  a committed plan of the same goals elsewhere holds from it as any
  other factory's does. Logging the same goals again where they are
  already built in full logs nothing, exit 1 (`failed`): move first.
- **Lines with no origin.** A line logged without one, because the state
  set none or because it was logged before fac recorded places, is of
  its goals' factory at any place, as every line was before: old logs
  replay unchanged. So where such lines already build the goals in full,
  `state built` and `state commit` of those goals log nothing at any
  origin (`failed`, and the message says why): to place them, add `;
  origin <x> / <y>` to those lines by hand, where they were built.
- **What a factory makes is its net output**: its goals. It is spoken
  for until the player frees it (`fac state free`, below): then other
  factories' plans take it, and `factories` in `state show` names each
  one by `origin` and `goals`, as a free and a take do.

`state show` lists `factories: [{origin, goals: [{item, unit,
per_minute}], built: [index], committed: [index]}]`, by place, then by
goals, each in the order first listed in `built`, then in `committed`:
`built` and `committed` index those arrays. The text lists each
factory's parts under `At <x> / <y>: <goals> per minute`: its built
lines' steps `built`, then its committed plans' steps `committed`, or
`committed, built` once built in full.

### The world: every factory at once

`fac world` lists every factory in the state (the ones `state show`
groups under `factories`), each laid out as `fac layout floor` lays it
at its place, in one answer:

```
$ fac world --json
```

- `--pack <columns|anneal|spring|spine>` lays every floor out with that
  placer, as `fac layout floor --pack` does, except a factory that keeps
  a packing of its own (`choices.pack`, below): it is laid out as it
  keeps it. A placer it does not know is a usage error (exit 2).
- `choices.pack`: how the factory's floor is laid out, as it keeps it:
  `columns`, `spine`, `anneal`, or `spring`, or `null` for none, as on
  every line logged before packings. `fac state commit --pack` and `fac
  state built --pack` keep one with the line, and its later lines keep
  it as they keep its other choices. `fac state pack <placer>` changes
  it for a factory already committed or built: of the goals given at
  your origin, or `--origin` the factory's place, or with no goals the
  factory committed last at your origin, else built last there. It logs
  `pack <placer>; of <goals>; origin <x> / <y>`, which every line of the
  factory takes on replay, so `state undo` takes it back. No such
  factory fails (exit 1, nothing logged); a packing fac does not know
  is a usage error (exit 2). `floor.placed_by` says how it was laid out:
  another placer when its packing found no floor that routes.
- `rails`: the train lines drawn between factories, by `number`
  (docs/lines.md). `stops` lists the factories each stops at, in order,
  by their `number` here, or null for one no longer in the state;
  `trains` how many run on it, evenly spaced; `via` the points its legs
  are dragged through (leg 1 runs from the first stop to the second, and
  with three stops or more the last runs back to the first); `cars` what
  car `car` does at stop `stop` of the line (from 1): `job` `load` or
  `unload` of `item`. `fac state rail "<line>; stop <n>; stop <n>"` logs
  one, its stops by factory number, and parts `trains <n>`, `via <leg>
  <x> / <y>`, and `car <car> at <stop> load|unload <item key>` after,
  split by `;`. The log names each stop by its goals and place (`rail 1;
  stop Desc_IronPlate_C 30 at -47,000 / -128,000; ...`), so a line keeps
  its factories when a later one is numbered before them. A rail takes
  the place of the line of its number; `fac state rail 1`, with no
  stops, takes it off; `state undo` takes back the last change. A stop
  that is not a factory's number, one stop, or a car at a stop the line
  does not have fails and says why (exit 1, nothing logged). fac-view
  logs one with each change to a line.
- `status` is `built` (built in full), `part_built` (some lines built,
  the rest committed), or `committed` (planned, nothing built yet).
- A factory is planned as it was built: whole, as if its own lines were
  not in the log, under the state as it stood when its latest line was
  logged (its tier, belts, and the power and nodes other factories held
  then), with that line's choices and `toward`. So `floor` is the floor
  the player built, even after faster belts are unlocked, and the same
  as `fac layout floor <goals> --json` gave before it was committed.
- `floor` is `layout floor`'s JSON and `transport` is `plan`'s, or null
  for a factory logged with no place (which cannot be laid on the map).
- `built_power_mw` and `nodes` add up its built lines; `committed_power_mw`
  and `committed_nodes` are its latest committed plan's, null and empty
  when none is in effect.
- `power_mw` is the state's budget and `built_power_mw` the world's
  built draw. With no factories the text says so and exits 0; with no
  log `exists` is false.
- `balance` is the world's balance. `power.spare_mw` is `budget_mw`
  less `built_mw` (built lines) and `committed_mw` (each factory's
  latest committed plan): negative when they draw more, null with no
  budget. `items` lists, in key order, every item a factory makes,
  leaves, or takes in. A factory offers its goals (`made`), and the
  byproducts and surplus that leave it and what it passes through
  (`left`); it takes in (`taken`) what it imports (`--import`), what
  no recipe makes, and what it is fed (see Freed output). What it
  stores or sinks is `stored` and `sunk`, never offered. `net` is `made`
  plus `left` less `taken`. `status`: `short` (net below 0: make it
  elsewhere), `unprocessed` (over, some of it left as a byproduct or
  pass-through), `unused` (over, all of it goals no other factory
  takes), `balanced`, or `kept` (only stored or sunk). `makers` and
  `takers` are factory `number`s.

### A factory's build sheet

`fac sheet <n>` turns factory n of `fac world` into what to place in the
game, in build order; with no number, the latest factory not built in
full, else the last. Its text is a Markdown checklist for the player.
Its JSON holds the same floor and plan `fac world` lays out for that
factory, regrouped: `bring` counts buildings (foundations, extractors,
machines, splitters, mergers, pipeline junctions, lifts, power poles and
lines) and meters of each belt and pipe Mk, each with its `key` and the
`cost_units` of its build cost it takes; `costs` adds them up into the
parts the build gun takes (`catalog.build`: the game's build gun recipes,
belts and pipes a part every 2 m, rounded up a run, lifts every 2 m of
height, power lines a Cable every 25 m). A belt's meters run down each
block's manifolds and across to each machine's port (a block port's
`manifold_m`), then along the floor's cells between blocks. `power` is a
chain of Mk.1 poles on the floor, each wired to `machines_a_pole`
machines and the poles either side, then a line of poles out to each
node, no line over 100 m (`floor_poles_mk2` and `_mk3` give the chain in
Mk.2 and Mk.3 poles). `blocks` lists blocks from the input side with
their place in meters from the floor's north-west corner and the 8 m
foundation they start on; `belts` in flow order with `length_m`;
`unknown` says what fac cannot tell yet (where along a machine's end its
ports sit, power line lengths on the floor, node belts). Read it to tell
the player what to build next; answer from `bring` for "what do I need"
and `costs` for "what do I craft first".

```
$ fac sheet 9
fac: no factory 9 in your world: it has 1 and 2; 'fac world' lists them
```

### Freed output: one factory feeds the next

When the player says what a factory they built makes now feeds other
factories ("the Reinforced Iron Plate and Rotor factory feeds Smart
Plating now"), log it with `fac state free <item> <rate> ...`: all it
makes (its goals at their rates, `fac state free rip 5 rotor 4`) or a
rate of one item (`fac state free rip 2`). fac frees it from the factory
whose built lines make every item named, beyond what earlier frees took,
and logs which, by goals and place (`free <items>; from <goals>; origin
<x> / <y>`). When more than one factory could give it, the one at the
state's origin does; when none of them is there, nothing is logged, exit 1
(`failed`), and the `message` lists them by place: `fac state origin` to
the one it comes from, then free it again.

Nothing is logged, exit 1 (`failed`), when no factory makes all of it and
has it left to free; the `message` lists what each has left. `max` is not
a rate here (exit 2). The factory keeps its power and nodes; only its
output changes purpose:

- A plan of **another factory**, other goals or the same goals at
  another place, takes what it needs of what is freed first, never more
  than is freed or than the factory's built steps make, and plans only
  the rest. Its `fed: [{item, unit, per_minute, from: [{item, unit,
  per_minute}], part, origin, distance_m}]` lists what it takes, by item
  and the goals of the factory it comes from (`part` is the id of that
  factory's built part that makes it, `null` when none of its built steps
  does), with that factory's place and how far it is from the plan's
  origin (`null` when either has no place): the belt the player runs.
  `mined` is `true` for a raw item another factory's extractors leave
  unmined on nodes in this plan's reach (see Built-on nodes), `false` for
  freed output. A
  `flow` row whose item it takes all of has `source` `fed`; every row has
  `fed_per_minute`, what it takes of that item. The text shows "from
  another factory" in the flow, or ", + 5 from another factory" beside a
  step that makes the rest, and lists each item "from the factory for
  <goals>/<part>", its place, and the distance. What it takes does not
  scale with the rate, so such a plan offers no lower rate
  (`suggestions.max_per_minute` and `max_rate` are `null`); `fac plan
  <item> max` plans again until it finds the most that fits, to 6
  decimals.
- A plan of the **freed factory itself**, its goals at its place, no
  longer counts what is freed as made, so it plans that much again.
- `fac state built` or `fac state commit` of a plan that takes freed
  output records it, by the factory it comes from: `takes <item> <amount>
  ... from <goals> at <x> / <y>` on the line, `takes: [{items, from,
  origin}]` in `state show` (empty when none). No later plan takes that
  again; the rest stays free. A committed plan's takes are held from
  every other plan until lines of its factory take them over. A plan
  that takes all it needs and builds nothing logs nothing, exit 1.

`state show` lists `freed: [{items, from, origin}]` in log order, each a
list of `{item, unit, per_minute}`. `undo` takes a free back, or a line
built on it, as for any event. A free logged before fac recorded places
has no origin and is from its goals' factory at any place.

### Built-on nodes: what a factory's extractors leave unmined

A node holds one extractor, so no plan stands on a node a built line
stands on. But a built line's extractors of an item share one clock, and
below 100% each of its nodes leaves the same share of its rate unmined:
what its steps use of the item, less what it takes of other factories,
against what its nodes give at 100%. A plan of another factory takes
that rest first, from the nodes of that line within its reach (or
claimed; anywhere with no reach), before it reaches further for a new
node: the player runs that factory's extractors faster and belts the
rest over. It is a `fed` row with `mined` `true`, "mined on the nodes of
the factory for <goals>: run its extractors faster" in the text, and the
plan's `power` counts what those extractors draw more (linear in their
clock, as fac counts every machine). `fac state built` and `fac state
commit` record it as `takes` from that factory, as for freed output, so
no later plan takes it again. A line that passes the item (`--pass`) or
imports it leaves none, and neither does a factory that frees the item.
In `fac world`'s balance it is mined, not taken from the world's belts.
What is left unmined does not grow with the rate, but unlike freed output
a plan of one goal that takes only this still offers the most that fits
(`max_rate`, "Fits, up to"), found by planning again as `max` does.

## Worked example: Heavy Modular Frame, Computer, Adaptive Control Unit

To find what a goal needs, walk default recipes from the goal down:

1. `fac item heavy modular frame --json`: `default_source` is `recipe`,
   `default_recipe.recipe.key` is `Recipe_ModularFrameHeavy_C`, made in a
   Manufacturer.
2. `fac recipe Recipe_ModularFrameHeavy_C --json`: per machine per minute,
   inputs are Modular Frame 10, Steel Pipe 40, Encased Industrial Beam 10,
   and Screws 240; output is Heavy Modular Frame 2.
3. Repeat step 1 for each input's `item.key` until `default_source` is
   `raw` or `unmade`.

Walking the defaults this way, each item once (`above` marks a repeat), gives:

```
Heavy Modular Frame <- Heavy Modular Frame in Manufacturer
  Modular Frame <- Modular Frame in Assembler
    Reinforced Iron Plate <- Reinforced Iron Plate in Assembler
      Iron Plate <- Iron Plate in Constructor
        Iron Ingot <- Iron Ingot in Smelter
          Iron Ore (raw)
      Screws <- Screws in Constructor
        Iron Rod <- Iron Rod in Constructor
          Iron Ingot (above)
    Iron Rod (above)
  Steel Pipe <- Steel Pipe in Constructor
    Steel Ingot <- Steel Ingot in Foundry
      Iron Ore (above)
      Coal (raw)
  Encased Industrial Beam <- Encased Industrial Beam in Assembler
    Steel Beam <- Steel Beam in Constructor
      Steel Ingot (above)
    Concrete <- Concrete in Constructor
      Limestone (raw)
  Screws (above)
```

The same walk from `computer` reaches Copper Ore and Crude Oil: Plastic
comes from a Refinery (`fac recipe Recipe_Plastic_C --json`), which also
outputs Heavy Oil Residue, 10 m3 per minute per Refinery. A byproduct is in
a recipe's `outputs` after its main product; plan for it.

Other questions, and the call that answers each:

| Question | Call |
|---|---|
| Every way to make Computer, alternates included | `fac recipes --produces computer --json` |
| What uses Computer | `fac recipes --consumes computer --json` (Adaptive Control Unit, Supercomputer, Radio Control Unit, and an alternate) |
| What Adaptive Control Unit needs | `fac recipe adaptive control unit --json` |
| Where Crude Oil is, and the most the map gives | `fac resource crude oil --json` (`map_max_per_minute` is 5040 m3) |
| Which nodes are near the player's base | `fac nodes --near "<x> / <y>" --within 400 --json` |
| Where to stand a factory so one line collects what it needs | `fac scout heavy modular frame 1 --near "<x> / <y>" --within 1000 --json` (see Scouting a place) |
| What a Manufacturer makes, and its power | `fac machine manufacturer --json` |

To size a chain for a rate, do not scale recipes yourself: `fac plan` does
it, exactly (next section).

## Planning a goal

`fac plan <item> <rate> --json` plans making an item at a rate per minute
under the player's state: default recipes, whole machines, the nodes it
extracts from, belts and pipes, power, and every limit the state sets. The
rate comes last, after the item's name: `1`, `2.5`, or `10/3`, above 0 and
at most 1000000, or `max`, the most that fits the state (below). Without a
`fac.state` it plans on the whole map.

```
$ fac plan heavy modular frame 1 --json
```

Fields, from real runs:

- `item`, `unit`, `per_minute`: the goal; with several goals, the first.
  `goals: [{item, unit, per_minute}]`: every goal, in the order asked (one
  entry for a plan of one). `state`: what the plan read
  (`path, exists, events, tier, power_mw, belt, pipe, origin, radius_m,
  claimed, unlocked, built, built_power_mw, built_nodes, committed,
  held_power_mw, held_nodes`). `tier`, `power_mw`, `belt`, `pipe`,
  `origin`, and `radius_m` are `null` when the player has not set them;
  `claimed`, `unlocked`, `built`, and `built_nodes` are counts (see Built
  lines).
- `fits`: true when no limit binds. `limits: [{kind, resource, unit, scope,
  machine, milestone, needed, available, binding, message}]`, every limit
  the state sets, fitting or not: power, then supply, then tier. `kind` is
  `power` (`needed` is the plan's power, `available` the budget less what
  built lines draw, both MW), `supply` (a raw resource per minute; `scope`
  is `reach`, the nodes within the radius of the origin plus claimed ones,
  or `map`, the whole map, when no origin and radius are set), or `tier`,
  one per machine the plan builds when the state sets a tier (`machine`
  and the `milestone` that unlocks it; `needed` is that milestone's tier,
  `available` the state's, `unit` is `tier`). A tier limit binds at any
  rate: the plan cannot be built until the player reaches that tier. A
  tier counts as every milestone in it. Machines in lines already built
  are not checked: they stand. `machine` and `milestone` are `null` on the
  other kinds. Water is never a supply limit, though the Water Extractor,
  like every machine, is checked against the tier.
  A binding limit's `message` rounds `needed` up to 6 places, so it never
  reads as equal to `available`; `needed` itself is exact.
- `suggestions: {max_per_minute, max_rate, radius_m, power_mw, supply,
  goals, tier, max_per_minute_at_tier, max_rate_at_tier}`: what makes
  the plan fit, exactly, or how far a plan that fits goes. With several
  goals, `max_per_minute`, `max_rate`, and the `_at_tier` pair are the
  first goal's, and `goals: [{item, unit, max_per_minute, max_rate,
  max_per_minute_at_tier, max_rate_at_tier}]` gives every goal's (see
  Several goals at once).
  - `max_per_minute` is the most of the item per minute that fits the
    state, at most 1000000; `null` when no rate `fac plan` takes does (a
    resource with nothing in reach, a machine above the state's tier, or
    a most below 0.000001, the least rate it takes). `max_rate` is the same rate as a string `fac plan`
    takes exactly: `"2/3"`, or `"432000/497309"`. Pass `max_rate`, or the
    word `max`, never the printed number: a number printed to 6 places can
    round up past the most that fits. (`max_per_minute_fraction` is the
    same value, always as a fraction; `max_rate` writes it as a decimal
    when it ends within 6 places, `"1.25"`.) When the exact most has a
    denominator over 1000000, both are rounded down to 6 places: the most
    of 6 decimals, though a fraction `fac plan` takes, such as `7/9`, can
    lie above it and still fit. Every
    limit grows with the rate, so a plan at this rate fits and one tick
    more binds; without a reach the rates that fit need not be one range
    (a rich node joining a poor claimed one lowers power), and this is
    still the largest.
  - `radius_m` is the smallest radius, in meters, that puts enough nodes
    in reach for every supply limit that binds: `null` when none binds in
    reach, or when no radius up to 20000 m covers one (a resource the map
    falls short of, or nodes farther than that: `supply` then still names
    the nodes to claim), or when the plan at that radius passes what fac
    computes exactly (then every `supply` row has its own `radius_m`, and
    setting the widest of them makes `fac plan` fail). `power_mw` is the budget the plan needs with that
    radius set, rounded up to 6 places: more nodes in reach changes the
    extractors, so it can differ from the power limit's `needed`. Without
    `radius_m` it is the budget as the plan stands, and claims change it.
    `null` when there is no budget or it fits. Above 10000000, the most
    `fac state power` takes, no budget fits this rate. Setting both (`fac state radius`, `fac state power`) makes the plan fit
    at the same rate.
  - `supply: [{resource, unit, machine, needed, available,
    map_per_minute, radius_m, claim}]`: each supply limit that binds.
    `map_per_minute` is what every node on the map gives with `machine`.
    `radius_m` is the smallest radius that covers this one (rounded up to
    the centimeter, so the farthest node's `distance_m`, rounded down, can
    read a centimeter less), `null` when that is past 20000 m; `claim` is
    the other way: the fewest nodes outside reach to claim, and of those
    the nearest set, as node rows (`{id, purity, claimed, position,
    distance_m, per_minute}`). Both are `null` and empty when the scope is
    the whole map or the whole map falls short. Every `claim` is empty
    when the plan with all of them claimed passes what fac computes
    exactly, so no suggested claim makes `fac plan` fail.
  - `tier` is the lowest tier that unlocks every machine the plan
    builds, when a tier limit binds; `null` otherwise. Once the player
    has it, `fac state tier <tier>`. `max_per_minute_at_tier` is the most
    that fits at that tier, read as `max_per_minute` is (the plan builds
    the same machines at any tier), and `max_rate_at_tier` the same rate
    as `fac plan` takes it, as `max_rate` is; both `null` when no rate
    fits even there, because another limit binds at any rate (nothing in
    reach), or without `tier`. With several goals, a machine any goal
    needs binds the whole set, and `goals[i].max_rate_at_tier` is each
    goal's rate at the largest scale that fits there, together. `radius_m` and `power_mw` are what the plan needs
    beside the tier, not instead of it. Other unlocks are not suggested: what
    a tier unlocks beyond machines (a recipe, an alternate) is step 4
    data that fac does not have yet.
- `steps: [{recipe, machine, makes, machines, clock_percent, machines_exact,
  power_mw, inputs, outputs, unlocked_alternates, part, state}]`: each
  default recipe the plan runs; `part` is its id (see Parts). `machines` whole machines all run at `clock_percent`;
  `machines_exact` is the work in machines at 100%, so `machines *
  clock_percent / 100 == machines_exact`. `inputs` and `outputs` are
  `{item, unit, per_minute}` for the whole step. `unlocked_alternates` are
  alternates the player unlocked that make the same item; the plan lists
  them and does not use them.
- `extraction: [{resource, unit, per_minute, machine, site, machines,
  clock_percent, machines_exact, power_mw, scope, available_per_minute,
  nodes, assumed_nodes}]`: each raw resource, with the slowest
  extractor that works it, whatever the tier. `site` is `water`,
  `node`, or `well`. `nodes: [{id, purity, claimed, position, distance_m,
  line_m, per_minute}]` are the real nodes the plan stands on, richest
  first, then claimed, then nearest (the line, with `--toward`; then the
  origin). `line_m` is the spur from the factory's line, rounded down to
  the centimeter, or `null` without a line. With no reach to pick from (no origin and radius),
  `assumed_nodes: {impure, normal, pure}` counts the extractors placed on
  the map's other nodes, richest first and never more than the map has,
  for the player to pick.
  When the supply is short, every extractor runs at 100% and the shortfall
  is in `limits`.
- `flow: [{depth, item, unit, per_minute, total_per_minute, first, source,
  step, shows_step, extraction, byproduct_per_minute, fed_per_minute, line}]`: the tree,
  depth first from the goal. `source` is `recipe`, `extracted`, `taken_in`,
  `byproduct`, `built` (made by parts of this plan already built), or
  `fed` (taken from what another factory frees; see Freed output); `step` and `extraction` index the arrays above. An item
  that appears twice has `first: true` once; `total_per_minute` is its sum.
  `line` is `{carrier, mk, count}`: the slowest belt or pipe that carries the
  edge in one line, up to the player's `belt` or `pipe`, else `count` lines
  of it.
- `taken_in` and `surplus`: `{item, unit, per_minute}` that no recipe makes
  (gathered) and byproducts left over.
- `sinks`: for each `surplus`, in its order, how the AWESOME Sink takes it:
  `{item, sink: as_is|process|cannot, points, recipe, machine, makes}`.
  `as_is` gives `points` an item; `process` names the `recipe` (in
  `machine`) that turns it into `makes`, all of which sink as is, as a
  fluid needs, since the sink takes only what a belt carries; `cannot`
  means no ordinary recipe does: export it or use it.
- `exported`: `{key, name}` of each item `--export` let leave that the plan
  makes as a byproduct. Repeat `--export <item>` for more; by default
  byproducts are recycled into the steps that use them.
- `byproducts`: each item a step makes that is not its default recipe, in
  item order: `{item, unit, made_per_minute, recycled_per_minute,
  leaving_per_minute, extra_per_minute, handling, to, overflow, sink}`.
  `handling` is the picks joined by `+` (`recycle`, `export`, `store`,
  `sink`), set with `--byproduct <item>=<picks>`; `--export <item>` is
  `<item>=export`. `recycled` is what the plan uses again, `leaving` what
  leaves to `to` (`export|store|sink`, `null` while recycled), and
  `extra` what is left over and goes out the output side unpicked. With
  `recycle` and a destination, `overflow` names where the rest goes when
  the user takes less (`null` with none: it backs up). `sink` is as in
  `sinks` when the item goes to the sink.
- `--pass <raw item>`: the item's extractors run at full clock;
  `extraction[].passed_per_minute` is what they make beyond the plan's use,
  `extraction[].through_line` the line that carries both in (`null`
  without a pass; `totals.belt_mk` and `pipe_mk` count it), and
  `totals.passed` lists `{item, unit, per_minute}` that passes through.
- `--import <item>`: the factory takes the item in, made elsewhere: its
  default recipe does not run for it (a byproduct of another step still
  feeds it), and a raw item is not extracted. What the plan uses of it
  is in `taken_in`, a note says it is imported, and `fac world`'s
  `balance` shows it `short` until another factory makes it. A name fac
  does not know fails as an unknown item does, exit 1. `state commit`
  and `state built` keep the imports with the factory (`; import <keys>`
  in the log, `choices.imported` in `state show --json`); `--import`
  replaces them all, as `--pass` does the passes.
- `--origin "<x> / <y>"` (on `plan` and `layout floor`): plan as if the
  state's origin were this map position, for this call only: nothing is
  logged, and the state's radius, tier, and the rest still apply. The
  plan's `state.origin` and its extraction nodes are those of that place.
  A value that is not a map position is a usage error, exit 2. fac-view
  asks this of every factory it draws on the map.
- `--toward "<x> / <y>"` (on `plan` and `layout floor`): run the factory's
  transport line from the origin toward this map position, for this call
  only. The reach is then every node within the state's radius of the
  line (the segment from origin to toward), not of the origin alone: a
  capsule, of which a circle is the line of one point. Among nodes of the
  same purity and claim, the nearest the line go first. `state.toward`
  echoes it, each node gains `line_m`, and the radius suggestion
  (`suggestions.radius_m`) is the least radius of the line that covers the
  demand. With no origin (none logged and no `--origin`) there is no line,
  and a note says so; a value that is not a map position is a usage
  error, exit 2.
- `--toward best`: fac picks the line. It plans a line toward every node
  of a resource the plan mines (not one a built line stands on), and keeps
  the one whose supply fits with the least `cost_m`, then the fewest
  stations, then the nearest `toward` (a line of length 0, every node at
  the factory's station, points at the nearest node), then the first in
  the map's order; a note names it and how
  many it tried. With no origin or radius, or no line that covers the
  supply, the plan has no line and a note says so. With `max` it is a
  usage error, exit 2: the line depends on the rate.
- `transport` (with a line; else `null`): `{from, toward, chosen, length_m,
  spur_m, cost_m, stations, segments, better}`. `stations: [{along_m, at,
  joins: [{id, resource, unit, per_minute, spur_m}]}]` go out from the
  factory, whose own station is first, at the origin: nodes behind the
  line join there, and nodes past its end at its end. A join's
  `per_minute` is what its extractor puts on the line, at the shared clock.
  `segments: [{from_m, to_m, load: [{item, unit, per_minute, line}]}]`,
  one between each station and the next out, carry what joined beyond
  them, each item on the slowest belt or pipe that carries it (`line`, as
  in `flow`). `length_m` runs to the farthest station; lengths and spurs
  are rounded down to the centimeter, and a station's `at` to the nearest.
  `cost_m` is `length_m` plus `spur_m`. `better` (`fac plan` with a given
  toward only): a line toward a node the plan mines that costs less,
  `{toward, length_m, spur_m, cost_m, tried}`, the one `--toward best`
  would take; `null` when none does. `chosen` is true when `--toward best`
  picked it.
- `choices_from_log`: whether picks, passes, sides, or the transport line
  came from the factory's line in the log (`fac state commit` or `fac
  state built` with the same goals at the same origin keep them); a note
  names them. A `--byproduct` or `--export` flag replaces its item's
  picks, `--pass` all the passes, `--import` all the imports, `--in` or `--out` its side,
  `--toward` the line, and `--pack` (layout floor) its packing, for this
  plan only; a second note names what they replace.
- `fed`: what the plan takes from built lines' freed output (see Freed
  output); `[]` when none.
- `totals: {power_mw, raw, machines: [{machine, count}], belt_mk, pipe_mk}`.
  `power_mw` is an upper bound: each machine's draw at 100% clock times its
  exact work. Underclocked machines draw less in the game.
- `notes`: what the plan assumed, in words, for the player.

A plan that does not fit exits 1. As text it still prints the plan on
stdout, with the reason on stderr. With `--json`, stdout is empty and
stderr holds the failure object, with `error: "infeasible"`, `message`
naming every binding limit, `limits` holding the binding ones,
`suggestions` the same object as the plan's, and `plan` the same object a
fitting plan prints. So read `plan` from stderr when the exit code is 1 and
`error` is `infeasible`.

The text's `To fit:` block names the command to type; for an item whose
name also finds another item, such as Fuel, it names the key
(`fac plan Desc_LiquidFuel_C max`).

`fac plan <item> max` plans the most that fits: `max_rate` of the plan at
1 a minute. When no rate fits, it plans 1 a minute, fails as `infeasible`
like any plan that does not fit, and its `message` starts `no rate fits`.

A machine above the player's tier binds at any rate. In a new game at
tier 0, Reinforced Iron Plate needs an Assembler:

```
$ fac state tier 0 --json
$ fac plan reinforced iron plate 5 --json      # exit 1, stderr:
{
  "error": "infeasible",
  "message": "the plan does not fit: Assembler: needs tier 2 (Part Assembly), you have tier 0",
  ...
  "suggestions": {
    "max_per_minute": null,
    ...
    "goals": [ { ..., "max_rate_at_tier": "767.5" } ],
    "tier": 2,
    "max_per_minute_at_tier": 767.5,
    "max_per_minute_at_tier_fraction": "1535/2",
    "max_rate_at_tier": "767.5"
  },
```

`plan.limits` also lists the Constructor, Miner Mk.1, and Smelter, each
tier 0 and fitting. Tell the player what to unlock next (the Part
Assembly milestone, tier 2); once they have it, `fac state tier 2` and
the plan fits, up to 767.5 a minute.

## Scouting a place

`fac scout <goals>` finds places to stand a factory. Each free node of a
resource the plan mines is a place (not one a built or committed line
stands on); at each, fac plans the line `--toward best` would from there
(`--origin <place> --toward best`), and keeps the candidates no other
beats on every one of `counts`: `fits` (fitting beats not), then less
`cost_m`, fewer `stations`, a shorter `longest_spur_m`, and a nearer
`nearest_factory_m`. No count outranks another, so fac does not pick:
`candidates` holds the front, cheapest first (then fewest stations, then
the map's order), `rank` from 1, for you, the player, or a decision model
to choose by what the player wants. `docs/system-one.md` says how.

- `place` and `place_node`: where the factory stands, a node's position.
  Pass it as `--origin` to `plan`, `layout floor`, or the commit, or as
  `place` in a design.
- `toward`: its line, as `--toward` or a design's `toward`. A line of
  length 0 (every node at the factory's station) still names the node it
  was tried toward.
- `binds`: what stops a plan fitting, as `limits` names it: `"power"`, a
  resource (supply), or a machine (tier); `[]` when `fits`.
- `most_per_station`: per minute, what joins at the busiest station.
  `resources`: what the line collects, by name in order.
  `nearest_factory_m`: to the origin of the nearest factory you built or
  committed; `null` with none. `transport`: the line in full, as `fac
  plan` gives it.
- `places`: places tried; `covered`: those with a line that covers the
  supply. `--near` and `--within` (default 300 m) keep places to an area;
  `near` and `within_m` echo them, `null` without.
- `--events` prints the search as it goes instead, one JSON object a
  line (a failure is JSON too), each with `event` first: `start` (`goals`,
  `radius_m`, `radius_set`, `near`, `within_m`, and `places`, how many it
  will try), then for each place `place` (`place_node`, `place`,
  `bound_m`: the least any line from there can cost, the farthest of the
  nearest free nodes of each mined resource; places go in this order, so
  cheap ones come first), then `line` (`candidate`, its number from 0 in
  the order found, and every field of a `candidates` row but `rank`) or
  `none` (no line covers the supply), then `beaten` (`candidate`, `by`:
  it never joins, or leaves the front) and `joins` (`candidate`). Last,
  `done` (`places`, `covered`, and `candidates`: the front as numbers, by
  rank). What joined and was not beaten since is the front, exactly the
  `candidates` the command without `--events` gives.
- The radius is the state's (`radius_set` true), else 300 m. It logs
  nothing. A rate of `max` is a usage error, exit 2: plan with max first,
  then scout the rate it gave. The whole map is a few hundred places and
  about 2 s; an area of 1 km about 0.15 s.

```sh
fac state radius 350
fac scout heavy modular frame 1 --near "-113,216 / -44,145" --within 1000 --json
```

```json
  "places": 20,
  "covered": 20,
      "place_node": "BP_ResourceNode118_4340",
      "binds": [],
      "cost_m": 606.63,
```

## Several goals at once

A milestone or Space Elevator phase asks for several parts together.
`fac plan <item> <rate> <item> <rate> ...` plans them as one factory:
one resolution, so an item two goals need (Iron Rod and Screws for both
Reinforced Iron Plate and Rotor) is made by one step; one extraction;
one set of limits; one `totals`. Planning the parts one by one counts
their shared ore and power twice and cannot say whether the set fits.

```
$ fac plan rip 5 rotor 4 --json
```

- Names are as for one goal, many words each: `fac plan heavy modular
  frame 1 computer 2 smart plating 2`. A word that starts with a digit, a
  point, or a sign (`5`, `2.5`, `10/3`), or `max`, ends a goal; a number
  right before another (`day 1 5`) is part of the name. Quote a name only
  when it is one argument with spaces anyway.
- An item named twice is one goal at the sum of its rates: `rip 5 rip 3`
  plans 8.
- A goal that is also another's input (`fac plan iron plate 30 rip 5`) is
  made once: its flow row reads `30 of 60`, and the plan's own row for it
  refers back.
- `flow` has one row at depth 0 per goal, in the order asked; an item two
  goals share is shown under the first that reaches it.
- **The most that fits scales every goal together**, so their ratio
  holds, as a milestone's does. `suggestions.goals[i].max_rate` is each
  goal's rate at the largest scale that fits, each rounded down to 6
  places only when its fraction is too fine to type; together they fit.
  The text's `To fit:` gives the command:

  ```text
  Plan at most 0.594662 Heavy Modular Frame, 1.189325 Computer, and 1.189325 Smart Plating per minute, together: fac plan Heavy Modular Frame 8000/13453 Computer 16000/13453 Smart Plating 16000/13453
  Or keep 1 Heavy Modular Frame, 2 Computer, and 2 Smart Plating per minute with a power budget of 504.4875 MW:
  ```

- `max` plans one goal only. Beside other goals it is a usage error (exit
  2): pass the goals' `max_rate` strings instead. fac does not plan "as
  many of this as fits beside 4 of that": scaling one goal while the
  others stay fixed is not what a milestone asks.
- The radius, claims, and power in `suggestions` are for the whole set:
  they read the plan's one extraction and power total.
- A machine above the player's tier that any goal needs binds the whole
  set, though the other goals alone would fit: at tier 0, `fac plan iron
  plate 30 rip 5` fails on the Assembler that Reinforced Iron Plate
  needs. `suggestions.tier` is `2`, and `goals[i].max_rate_at_tier` is
  each goal's rate at the largest scale that fits there, together
  (`"18420/7"` and `"3070/7"`). Plan a goal on its own to see whether
  the tier allows it now.
- When the set does not fit, the failure's `query` is every word typed
  (`"rip 5 rotor 4"`); a name that does not match fails as `not_found`
  with that name alone as `query`.

## Worked example: an Adaptive Control Unit from the player's base

The player builds at `-104,000 / -203,000`, will walk 1 km for ore, and
has 600 MW:

```
$ fac state power 600 --json
$ fac state origin "-104,000 / -203,000" --json
$ fac state radius 1000 --json
$ fac plan adaptive control unit 1 --json      # exit 1, stdout empty, stderr:
{
  "error": "infeasible",
  "message": "the plan does not fit: power: needs up to 706.0125 MW, budget 600 MW",
  "exit_code": 1,
  "query": "adaptive control unit",
  "candidates": [],
  "limits": [
    {
      "kind": "power",
      "resource": null,
      "unit": "MW",
      "scope": null,
      "machine": null,
      "milestone": null,
      "needed": 706.0125,
      "needed_fraction": "56481/80",
      "available": 600,
      "available_fraction": "600",
      "binding": true,
      "message": "power: needs up to 706.0125 MW, budget 600 MW"
    }
  ],
  "suggestions": {
    "max_per_minute": 0.868675,
    "max_per_minute_fraction": "432000/497309",
    "max_rate": "432000/497309",
    "radius_m": null,
    "radius_m_fraction": null,
    "power_mw": 706.0125,
    "power_mw_fraction": "56481/80",
    "supply": [],
    "goals": [ ... ],
    "tier": null,
    "max_per_minute_at_tier": null,
    "max_per_minute_at_tier_fraction": null,
    "max_rate_at_tier": null
  },
  "plan": { ... }
}
```

Only power binds. `plan.limits` also lists the five resources, each fitting
in reach: Coal needs 112.5 a minute and the 1 km circle gives 240 on Miner
Mk.1s; Iron Ore needs 262.5 of 720. `plan.extraction` puts the Coal on two
normal nodes, `BP_ResourceNode122` at 563.48 m and `BP_ResourceNode7_380`
at 626.94 m, with 2 Miner Mk.1 at 93.75%. `plan.totals.machines` is 82
machines (37 Constructors, 12 Smelters, 11 Assemblers, 9 Miner Mk.1, ...),
`belt_mk` 3 and `pipe_mk` 1.

`suggestions` gives the two ways out: plan at most 0.868675 a minute
(`fac plan adaptive control unit max`, or the exact `432000/497309`), or
keep 1 a minute with 706.0125 MW. Tell the player the plan needs up to 706
MW and that the figure is an upper bound. If they add power:

```
$ fac state power 800 --json
$ fac plan adaptive control unit 1 --json      # exit 0, the plan on stdout
```

`fits` is true and every limit has `binding: false`. Had the radius been
500 m, every resource would bind too: within 500 m there is no Coal,
Limestone, Copper Ore, or Crude Oil, and only 90 Iron Ore a minute. Claiming two coal nodes (`fac state claim BP_ResourceNode122`,
`fac state claim BP_ResourceNode7_380`) puts them in reach wherever they
are, and Coal then fits with 120 a minute. At 500 m `suggestions` says so
itself: `max_per_minute` is `null`, since no Coal is in reach at any rate;
each resource's `supply` row gives the radius that covers it (Coal 626.95
m, Copper Ore 962.01 m) and the nodes to claim instead (one pure Coal node
at 1506.67 m); and `radius_m` 962.01 with `power_mw` 706.0125 fits all of
it.

## Layouts

`fac layout` sets machines out at their real size and checks the floor:

```
$ fac layout row constructor 8          # 8 in a row along x
$ fac layout grid smelter 4 3           # 3 such rows side by side along y
$ fac layout pair assembler 6 --aisle 4 # 2 rows facing across a 4 m aisle
$ fac layout row constructor 8 --floors 2 --json
```

Positions are whole centimeters from the layout's middle: x along a row,
y across it, z up, the floor at z 0. `at_cm` is the middle of a machine's
box at floor level. `yaw_degrees` is a quarter turn, each one taking +x
to +y; at 0 a machine's width lies along x, at 90 along y. Machines stand
`pitch_cm` apart along a row: `--pitch`, or by default the least whole
meter at or above `pitch_least_cm`, a machine's extent along the row,
the least that keeps neighbours apart (`pitch_given` says which). A grid's rows stand
`row_pitch_cm` apart, the least that fits; a pair's are a machine's depth
plus `aisle_cm` (default 4 m) apart, the second row turned 180 degrees.
`--floors n` stacks the layout `floor_height_cm` apart, the least whole
meter that clears every machine and a 1 m foundation above them.
`bounds_cm` is the box that holds it all, and `foundations_per_floor`
counts the 8 m foundations under one floor, set from its corner.

When machines overlap (a `--pitch` below the least), `overlaps` names
each pair by number (up to 100; `overlap_count` has them all), text
prints the layout and then the failure, and `--json` gives exit 1 with
`error: "overlap"` and the layout in `layout`. Ports, belts between
machines, and manifolds come later (ROADMAP.md step 9).

`fac layout floor` lays a plan out as a floor plan, like a circuit board:

```
$ fac layout floor heavy modular frame 1
$ fac layout floor rotor 4 --in south --out east --json
```

It plans the goals as `fac plan` does, then makes each step a block: its
machines in one row, with a manifold down its input side for each input
item and down the far side for each output item, one tap a machine (west
and east with the default `--in west`; the whole floor turns with
`--in`). Belts join blocks like traces, one belt a flow:
each item goes from the steps that make it to the steps that use it,
byproducts first. What the floor needs and does not make comes in on
`in` (`--in`, default west); what it makes and nothing uses leaves by
`out` (`--out`, default east), `surplus` when it is not a goal. `in` and
`out` may be the same side, opposite, or a corner. Blocks stand in
columns from the input side (`column`, from 0), ordered to cut
crossings; a byproduct fed back to an earlier step is a `loop` belt that
runs back against the flow.

Byproducts: `byproduct` marks a belt that carries one. Each block input a
recycled byproduct feeds is a `risks` row: `recycled` and `fresh` per
minute on that input, and `loop` when the recycled belt runs back. When
the block takes less than comes, the byproduct backs up and its maker
stops; fresh input can fill the belt first. `--export <item>` lets the
item's byproducts leave as surplus instead, so the floor takes all it uses
fresh and has no risk for it. A surplus output carries `sink` (as in
`fac plan`'s `sinks`), `null` on a goal, and `to` (`export|store|sink`,
`null` when unpicked). With `--byproduct <item>=recycle+<to>`, the item
gets an output with `overflow: true` that takes up to all of the recycled
byproduct when its user takes less, fed by belts with `overflow: true`,
and its risks carry `overflow` (`export|store|sink`, else `null`).
`--pass <raw item>` adds `passed_per_minute` to the item's input (the part
that passes) and an output with the same `passed_per_minute`, joined by a
belt straight through: a through line blocks tap.

Ingress: with a transport line (`--toward`, as on `plan`), everything in
`inputs` comes in on the line at one edge cell, `ingress.at` (every
input's `at` too), and runs along `ingress.path` to a station,
`ingress.station`, in `column` 0, `=` on the map. Belts whose `from` is
`input` start at the station's port for their item, not at the side.
`items` is what the line brings, in `inputs` order. The station is a
block of ports, not a building: fac has no size for a real one. Without a
line `ingress` is `null` and the floor is as before.

Score: `fitness` is `belt_cells` (cells belts take) plus `empty_cells`
(open cells inside the rectangle) plus `bends` (turns belts make, a cell
each), lower is better. fac lays the blocks out by two column rules,
`columns_by`: `early` (each block as near the input side as it goes) and
`late` (as near what it feeds as it goes), and keeps the lower score,
then fewer crossings; the ports stay on the sides `in` and `out` say.

Straightening: once the blocks stand, fac lays each belt again by the
fewest turns, then the fewest cells, under the same floor rules, and
keeps a new way only when it crosses no more belts and turns no more than
the old one. A belt alone at its end may move along it: an input anywhere
down its block's input side, an output anywhere down the output side,
and the floor's own `inputs` and `outputs` along their side (an output on
the input side stays). So long belts run on one row, one-cell jogs at
block ports go, and `crossings` does not grow.

Compacting: then fac takes out every row and column that holds no block,
no belt's turn or end, and no belt running along it, one at a time, so
belts only crossing it get a cell shorter. A line stays when taking it
out would leave two blocks side by side with no cell between them, and
the floor keeps at least one cell each way. Blocks keep their order and
sides; `width`, `height`, `empty_cells` and `belt_cells` shrink.

Nudging: then fac tries moving each block up or down its column (across
the flow) by each amount that would put one of its belts' ends level with
the other end, lays that block's belts again, straightens the belts near
them, and keeps the move when the floor has no more crossings and no more
turns, and fewer of one of those or fewer cells of belt. Blocks keep a
cell apart and stay inside the floor, which is compacted again after.

Packing: `--pack anneal` or `--pack spring` places blocks as chip
floorplanners do instead (`placed_by`): `anneal` anneals a sequence pair
toward the least area plus belt length, `spring` pulls blocks together
along belts, spreads them by area, and slides them into gaps. Blocks are
padded so they cover about `fill_target` percent of the floor
(`--fill 10..90`; without it, 80 down to 30 are tried and the lowest
score kept), belts are maze-routed under the same floor rules, and the
floor is cropped; only the floor kept is straightened, compacted and nudged. `block_cells` over `width` times `height` is the fill
reached. When no packed floor routes, `placed_by` is `columns` while
`pack_asked` keeps the placer asked for, and the text says so.

Spine: `--pack spine` (`placed_by: "spine"`) stands blocks on one grid
either side of a bus spine: columns by depth, each block as near what
feeds it as it goes (`columns_by: "early"` always), each
column as wide as its widest block and each slot as tall as the tallest
block in it across every column, so blocks align both ways (a column's
share their west side, a slot's their top); each channel is as wide as
its own tracks, ordered so stubs cross none. A belt to the next column
crosses its channel on a track of its own; any other drops to the spine,
runs along a lane (lanes grouped by the side their belts' ends stand on,
and shared where spans do not overlap), and rises to the block it feeds.
What comes in enters the spine's lanes on the input side. Where belts
cross, the one across the flow goes a level up over the other, on a
straight ramp of `ramp_run_m` climbing `ramp_rise_m` (1 m over 8 m,
a 12.5% slope: a belt is 1 m tall, so that just clears one; the game allows 35 and no climbing while turning, so
every turn is level), and 4 m clear of any turn, so no belt climbs out
of a corner. Where a ramp has no room, rows or columns no block
stands on are added (`width` and `height` grow), or the crossing turns
round; `lifts` counts any belt that still had to rise on a lift (at a
turn where there is one, a lift that turns with the belt), and
`level_crossings` any crossing left on one level. `routes` gives each
belt that leaves the floor as its cells in order, each turn and each
ramp's foot and top, at `level` 0 or 1; `ramps` counts ramps up and
down. `crossings` still counts where belts cross in plan. `--fill` does
not apply. Not straightened or compacted, which would break the grid.

Folding: `--fold <machines>` stands each block's machines in rows of at
most that many, side by side west to east (before the floor turns), each
row with its own manifolds at its share of the rate; `--fold auto` gives
each block the rows, up to 8, whose longer side is shortest. `rows` is 1
without it. A folded block has a lane across its north end where the
rows' feeds and collects turn, so its `placements` start one cell south;
the last row may hold fewer machines.

Splitting: `--split` answers a different shape. A step is decompressing
when it makes more items than it takes by belt (`decompressing`, with
`ratio` out over in; fluids are not counted). Each step that uses a
decompressing step's output anchors a local floor (`kind: local`, `by` its
recipe), and the decompressing step stands there at that floor's share of
its work, in whole machines; everything else is the main floor, number 1.
Each `floor` is laid out on its own and reads as `layout floor` gives
one, except that what it sends another floor is not `surplus`. `links`
is what travels between floors (only items some step makes, so raw
resources come in where they are used), and `items_per_minute` and
`fluid_per_minute` total it; `kept` is the same floors with every
decompressing step on the main floor, and `one_floor` the plan as one
floor, to compare `score` (belt plus empty cells, every floor) and
`machines`. Floors have no place on the map yet, and `--toward`'s station
is not laid out on a split floor.

Everything is in cells of `cell_m` (2 m, one belt lane): `x` east and `y`
south from the northwest corner. `path` lists the cells where a belt
turns, in the order it flows; `from` and `to` are `{kind: input|block|output,
index, label}`. `crossings` counts cells where two belts cross; `map` draws
it all, a string a row: letters are blocks, `> < v ^` belts, `+` a crossing
or a split, `.` open floor. `foundations` counts 8 m foundations from the
corner. A floor is at least 2 foundations (16 m, 8 cells) a side: a
smaller one is grown, what was laid out in the middle (the odd cell east
or south), its terminals' belts run on to the new edges. `fits` is false, with `limits` saying why, when the plan does not
fit your state; the floor is laid out anyway, exit 0. With `max` and no
rate that fits, `no_rate_fits` is true and the floor is the plan at 1 a
minute. A block past the 52nd is `#` on the map and `#53` and on in
`label`. A floor of more than 2000 machines fails (exit 1): try a lower
rate. Rough by design:
ports are sides only, not each machine's real port positions.

Each block's `placements` says where its machines stand, in row order:
`x_m` and `y_m`, each with its `_fraction`, the machine's middle in meters
from the floor's northwest corner (x east, y south, as the cells), and
`yaw_degrees`, which way it faces in quarter turns, a quarter taking east
to south. Every machine's box from its size (`fac machine`) lies inside
its block's cells, and no two overlap, for every item in the game and
every pair of sides. From `fac layout floor 'iron plate' 30 --json`:

```
"placements": [
  { "x_m": 13, "x_m_fraction": "13", "y_m": 2.5, "y_m_fraction": "5/2", "yaw_degrees": 270 },
  { "x_m": 13, "x_m_fraction": "13", "y_m": 7.5, "y_m_fraction": "15/2", "yaw_degrees": 270 }
]
```

## Sessions: fac map and fac design

A session takes one command a line and answers each: from stdin, from
`--script <file>`, or from fac-view's window with `--ui`. With `--json`,
each answer is one JSON line, `{"command","ok","message"}`, and what a
session notices on its own is `{"event","message"}`: `opened` first, then
`state_changed` or `design_changed` when the state log or the design file
changes outside it (it checks each time it reads a line, and every half
second in the window).

In fac-view's window, a person's lines and clicks run one at a time on a
thread of their own, so the window keeps drawing, and its camera keeps
moving, while fac lays a floor out or reads the world: it shows the last
answer until the new one is in. Answers keep the order of the lines. A
script runs on the window's own thread, a line a frame, as before.

```
fac map [--state <log>] [--script <file>] [--record <file>] [--json] [--ui]
fac design <file> [<item> <rate> ...] [--pass <item>] [--import <item>] [--export <item>] [--byproduct <item>=<picks>] [--in <side>] [--out <side>] [same flags]
fac state commit --design <file> [--state <log>] [--json]
```

A session shows the world: every factory in the state, as `fac world`
lays it out, read again whenever the state log changes. `factory <n>`
picks one and flies to it, `enter [<n>]` shows its floor in the floor
scene, `leave` comes back to the map, and `floors <placer>` lays the
world's floors out with `fac world --pack <placer>`; `terrain on|off`
draws the map's ground in the window. Beside it are
planned factories, each a design; decisions go to the one selected. `fac
design <file>` opens with that file's factory planned and selected; `plan
<goals>` starts one kept only in the session, at the map's origin, and
selects it (a `goal` with none selected does the same). A planned factory
kept only in the session leaves it when committed (it is in the world
then), dropped, or when the session ends unless saved to a file.

| Command | Does |
|---|---|
| `plan <item> <rate> ...` | Starts a planned factory with these goals, placed at the map's origin, and selects it; goals fac does not lay out start nothing (`not logged: ...`) |
| `select <n>`, `select next`, `select none` | Selects planned factory n (from 1), the next, or none; the one before stays where it stands. A click on a planned factory's box selects it; Tab is `select next`, Shift-Tab `select none` |
| `factory <n>` | Picks factory n of the world and flies to it, close enough that its floor shows, ringed in the accent (`picked factory 2, committed: 30 Iron Ingot at ...`). A click on its box or its chip along the bottom does too, with no planned factory selected; with no planned factory at all, Tab picks the next factory and Shift-Tab the one before. A factory with no floor or no place is picked too, and its answer says why the map draws a post or nothing for it. A number not in the world fails, naming those that are (`no factory 9 in the world: it has 1, 2`) |
| `enter [<n>]` | Goes inside the picked factory, or factory n: the floor scene shows the floor `fac world` laid out for it, framed (`inside factory 1, built: 92 x 28 m, ...`). Enter, `M`, or a second click on the picked factory sends it. With none picked it fails and says how to pick one; so does `scene floor` alone, outside a design, which goes inside the picked factory and otherwise leaves the map as it is |
| `leave` | Back to the map from a floor; from inside a factory, framed on it, still picked. `Esc`, `Backspace`, or `M` on a floor |
| `pack columns\|spine\|anneal\|spring` | One factory's packing, kept with it. With a planned factory selected, a decision: its floor and box are laid out so, and `commit` passes `--pack` to `fac state commit`. Else the factory of the world gone into, or picked: logs `fac state pack <placer> <goals> --origin <place>` and reads the world again (`factory 1 is laid out packed by annealing, as it keeps it: logged pack anneal; of ...`), so it lasts past the session. With neither, it fails and says how to pick one. The Packing button beside Enter, inside a factory, and on the play panel for a planned one steps through them |
| `floors columns\|spine\|anneal\|spring` | Lays the world's floors out with `fac world --pack <placer>` and reads the world again (`the world's floors laid out on a bus spine, crossing belts lifted`); each planned factory's box on the map, and the selected design's floor, are laid out with `--pack <placer>` too, so a preview looks as it will once committed; the window's Floors button steps columns, spine, anneal, spring |
| `lines on\|off`, `line <n> <n> ...`, `line extend <line> <n>`, `line drop <line>`, `line clear`, `via <line> <leg> <x> / <y>\|clear`, `trains <line> <n>`, `car <line> <car> at <n> load\|unload <item>\|clear`, `simulate` | Train lines between the world's factories, the operator's to draw (docs/lines.md). With `lines on` (the Draw lines button), a left drag on the map sends `line drag <x0> <y0> <x1> <y1>`: from a factory or its station to another, a new line, or the next stop of the line just drawn when it starts at its last stop; from a line's track to open ground, that leg through the spot (`via`). `trains` runs n trains evenly spaced; the Line buttons add and take one. Each change is logged as `fac state rail`, and the lines are read back from the state with the world, so they are there when the session opens again and `state undo` takes back the last change. `dump`'s `world.trains` gives each line's `line, stops, trains, via, round_trip_s, cars, problems`; each problem is `kind, says, factory, car, item, item_name, first_trip, trips, fills_in_trips, waited_s`, its kinds those docs/lines.md lists (car 0 and item `""` for a station's `queued`, car 0 for a platform's) |
| `terrain on\|off` | The map's ground under the factories, or the flat map (`G`); with no window there is no terrain (`this window has no terrain to draw`) |
| `drop` | Takes the selected planned factory out of the session (Delete); a design file it was kept in stays as it is. The numbers after it move down one |
| `save <file>` | Keeps the selected planned factory in a new design file, its decisions so far written there: later decisions are appended to it, and `fac design <file>` opens it. An existing file is not overwritten (`not saved: ... is there already`) |

With none selected, a map click on a factory of the world picks it
(`factory <n>`), and a click on the picked one goes inside (`enter <n>`);
the recording keeps which. Elsewhere a click sets the origin when there
is none yet; with one, a plain click moves nothing (`nothing moves;
ctrl-click moves the origin here`) and the pick goes, and `click <px>
<py> move` (a Ctrl-click) moves the origin. `dump` adds `picked` and `inside` (factory
numbers, or null), `selected` (the number of the planned
factory `factory` shows, or null), `planned` (the others: `[{number,
goals, box, placed_by}]`), and `world` (`{note, factories: [{number, status, goals,
box, short, over, pack, placed_by}], balance}`: `balance` as `fac world --json` gives it,
`pack` the packing the factory keeps or null, `placed_by` how fac laid its
floor out,
`short` the names of what the factory takes in that the world is short
of and `over` what it makes or leaves that nothing takes, joined by
commas, empty when none), where a `box` is `{center_m: [x, y], width_m, height_m, degrees,
line_m, stations}` in meters in the game's frame, or null for a factory
fac laid no floor out for.

A design file is an event log of decisions, one a line, `#` comments
kept; replay is pure, and `undo` is an event too, as in the state log.
Opening a file replays it; the goals and flags on the command line are
decisions made after it. You may write or edit the file yourself.

| Decision | Means |
|---|---|
| `goal <item> <rate> ...` | What the factory makes, as `fac plan` takes goals |
| `pass <raw item>` | `--pass` |
| `import <item>` | `--import` |
| `export <item>` | `--export` |
| `byproduct <item>=<picks>` | `--byproduct` |
| `in <side>` / `out <side>` | `--in` / `--out`: north, east, south, or west |
| `pack <placer>` | `--pack`: columns, spine, anneal, or spring; `commit` keeps it with the factory |
| `place <x> / <y>` | Where the factory stands: the first click on the map in a design, or a shift-click after |
| `stand <x> / <y>` | Where the factory's box stands on the map, apart from `place`; the place when none. The nodes fac picks, the radius, and what a commit logs stay those of `place`. A Ctrl-click on the map in a design (`click <px> <py> move`) sends this once the design has an origin, and a shift-click sends `place` (`click <px> <py> place`); a plain click there moves nothing and answers `nothing moves; ctrl-click moves planned factory 1's box here, shift-click its place` |
| `toward <x> / <y>`, `toward best`, `toward none` | The factory's transport line from its place, as `--toward` on `plan`, `layout floor`, and the commit: fac picks nodes along it and lays the floor out with one ingress, and the box stands with that ingress at the place, its input side facing along the line. `stand` and `turn` are refused while a line is set; a Ctrl-click or shift-click on the map moves the place. `best` lets fac pick the line each time the design is laid out (a commit logs the point it picked); `none` takes the line away. `L` in the window runs it toward the mouse, `Shift`-`L` sends `toward best` |
| `turn <degrees>` | How the factory faces on the map: whole degrees clockwise from the floor as laid out, 0 to 359 (360 or more is a usage error). The floor fac lays out does not change, and the state does not know it. `turn toward <x> / <y>` is not a decision: it turns the input side to face that point and logs the `turn` that does (`R` in the window faces the mouse, `Shift`-`R` turns to the next multiple of 15) |
| `undo` | In the file, cancel the latest decision still in effect; in a session, take back that session's latest decision |
| `scout`, `scout <m>`, `scout map`, `scout off` | Not a decision: runs `fac scout <goals> --events` for the design's goals within m (default 1000) of its place (or the state's origin; the whole map with neither, or with `map`), and the window plays the search back as fac went, a place at a time. The answer lists the ranked candidates as `fac scout` does, so a script reads them at once. `off` takes it off the map. `Shift`-`S` in the window |
| `pick <n>` | Takes the last scout's candidate of rank n: logs its place as `place` and its line as `toward`, two decisions, after a `# pick n of m` comment in the design file saying what it was. A rank past the front is refused; no scout yet, refused. `1` to `9` in the window |

A decision is logged only when `fac layout floor` takes the design with
it (else `ok` is false and the message is fac's, after `not logged:`) and
it changes the design (else `unchanged: ...`). A session's `undo` takes
back its own latest decision only, an unchanged one too (then it logs
nothing, answering `it had changed nothing`), so a recording replays to
the same design on the file it changed. A decision from before the
session comes out of the file when you remove its line; with none of its
own left, the session answers `nothing of this session's to undo`. An edit
to the file made outside the session is read in before the next decision,
and the session's earlier decisions are then no longer its to undo; a file
that no longer reads gets no decision (`not logged: ... fix it first`).
The answer names the line and the floor after it: `logged pass iron ore:
110 x 36 m, 5 blocks, 8 belts, 1 crossing; fits your state`.

A session also takes every fac-view command (below) and these:

| Command | Does |
|---|---|
| `origin <x> / <y>` | The origin to save (`fac map`); in a design, a `place` |
| `radius <m>`, `save` | As in fac-view: `save` logs the origin and radius |
| `commit` | Logs the selected planned factory: `fac state origin <place>`, `fac state radius`, then `fac state commit` with its goals and choices; fac logs only what changes. One kept only in the session then leaves the planned ones: it is in the world |
| `built`, `built <n>` | Logs factory n built (with none, the picked factory when committed, else the latest committed): `fac state origin <its place>` when your origin is elsewhere, then `fac state built`. Answers `factory <n> built, <goals>: <fac's note>` |
| `sheet`, `sheet <n>` | Writes factory n's build sheet (with none, the picked factory, else the one `fac sheet` picks) to `fac-sheet-<n>.md` beside the state, as `fac sheet <n>` prints it with the window's Floors packing. Answers `wrote factory <n>'s build sheet to <path>: ...` |
| `state tier\|power\|radius\|belt\|pipe\|unlock <value>`, `state undo` | `fac state` with those words; the map and the selected planned factory take it at once, and the answer says whether that factory fits now. Other `state` words (origin, commit, built) do not read |
| `next` | Where the play loop stands and the step to take: a fit, a commit, marking built, logging a moved origin, or the next goal (`next: ...`) |
| `goals`, `goals <words>`, `goals off` | The window's goal picker: the items it offers (the world's short items, then the milestone parts; or every item a recipe makes whose name holds the words), as `pick a goal: ...`. A picked item runs `plan <item> 1`, or `goal <item> 1` with a planned factory selected |
| `guide`, `guide off`, `guide here`, `guide spot` | The guided run, in the play panel's place (F1): `guide` opens it at the step that stands (`guide: what do you want to make? ...`), and with a factory just built, at what to make next. With a planned factory and no place, it asks where the base is; once the plan has a place (a click, or the base's origin) it scouts within 1 km and takes the first candidate that fits and stands on land, answering with a `guide: ...` line after the command's own. `guide spot` takes the next candidate, `guide here` the spot shown (then commit), `guide off` closes it. `guide here` or `guide spot` with nothing to act on fails and says why (`the guide is not open: 'guide' (F1) opens it`) |
| `show` | The selected planned factory, its floor, the others planned, the state, the world's factories, the nodes in reach |
| `help` | The commands |
| `quit` | Ends the session |

`fac state commit --design <file>` commits the same way, but only when
your origin is already the design's place: one command logs one event,
and a place names its factory. Otherwise it fails and names the `fac state
origin` command to run first.

`--record <file>` writes each line done, first a `# recorded from: fac
...` comment with the session's command line. A click is written as what
it meant (`origin`, `place`), not where it was, and camera moves as one
`camera look`, `camera orbit`, `camera dist`, `settle` before the next
line, so a recording is short and replays with `--script` to the same
design, place, and camera. `show` and `help` are not written.

A script that cannot be read fails before the session opens, exit 1:
`fac: cannot read s.txt: FileNotFound`, and nothing on stdout.
A bad script line stops it: stderr names the line, exit 2; with `--json`,
stderr holds the failure object, `error: "usage"`. A line typed at
the terminal that does not read is answered, and the session goes on. A
design file that does not read fails the session, exit 1, naming the line.

`--ui` runs fac-view, found beside fac and then on PATH, with the same
arguments; without it, fac fails, exit 1. `cd view && zig build` puts fac
and fac-view side by side in `view/zig-out/bin`. In the window a click on
a floor selects a block or an input, and keys make decisions: `P` passes
the selected item, `I` and `O` turn the sides clockwise (the HUD names
the next), `R` turns the factory on
the map, `L` runs its transport line toward the mouse (`Shift`-`L`: fac's
line), `Shift`-`S` scouts places, `1` to `9` pick a candidate, `U` undoes,
`M` goes into the floor (the selected design's, else the picked
factory's) and back out, Enter goes inside the picked factory, `Esc` on
a floor goes back to the map, `C` commits. Each is answered in the terminal, after its
line, as if typed. `C`, `Del` with a planned factory only the session keeps,
and `Esc` with one ask to be pressed again first; a typed or scripted
`commit`, `drop`, or `quit` goes at once. A hint by the mouse says what a
left click there will do. `?` lists every key, what it does now, and why
one does nothing yet; a key that does nothing says why in the window, not
the terminal. When a design's plan does not fit the state, a decision's
answer ends with `; it does not fit: <what binds>. To fit, <ways>`, from
`fac plan`'s infeasible failure: `lower the goals to 'goal <item> <rate>
...'` (each the most that fits together, rounded down to two places),
`reach further: 'radius <m>', then 'save'`, `raise your power budget to
<MW> MW ('fac state power <MW>')`, `reach tier <n> ('fac state tier
<n>')`, joined by `; or `.

`/` opens a command bar along the bottom of the window, and so does Enter
when no key above takes it. A line typed there runs as a line typed in the
terminal does, in its turn after them, and is answered in the terminal and
in the window, where its answer shows as the note at the bottom left,
after the line. Enter runs the line, `Esc` closes the bar, Up and Down go
through the lines run from it, and Tab fills in the command the window's
message gives as an example (`such as 'goal rip 5'`) or says to type, up
to its first blank. While the bar is open, the keys are its own. In the
window, a message that says to type a command says to press `/` and type
it; the terminal's answers are unchanged.
## fac-view: the map and a floor in a window

fac-view (`view/`, its own package) draws the map's nodes and a plan's
floor in 3D. An agent drives it with a script, one command a line, and
reads back JSON dumps on stdout and PNG shots. Everything a person does
with the mouse is one of these commands, so a script can do it all.

```
cd view
zig build                                  # zig-out/bin/fac-view, and fac beside it
zig-out/bin/fac-view map --state <log> --script <file> [--record <file>]
zig-out/bin/fac-view design <file> [<goals>] [flags] --script <file>
zig build shots                            # runs scripts/*.txt; PNGs in zig-out/shots
```

fac-view takes `fac map` and `fac design`'s arguments (Sessions, above),
and `fac ... --ui` runs it with them. Two flags are its own:
`--new-state <log>` starts that log empty first, replacing any log there,
so a script that saves logs the same every run; never give it the
player's own log. `--new-design` empties the design file likewise. Each
line a script or the window runs is echoed on stdout, `> line`, then its
answer.

| Command | Does |
|---|---|
| `size <w> <h>` | The window's size in pixels: the window opens at it, so it is the script's first command or not there; a later one stops the script (`SizeNotFirst`) |
| `scene map` | The map's nodes and wells |
| `scene floor <args>` | The floor of `fac layout floor <args>`, any of its goals and flags; a failure shows fac's own message. In a design, `scene floor` alone is the design's floor |
| `camera top` / `camera fit` | Look straight down, north up / frame the whole scene: on the map every factory, built, committed, or planned, and the origin's reach (with none, the whole map); in the window, clear of the HUD's panel |
| `camera iso` / `camera persp` | An orthographic view from the isometric angles (yaw -45, pitch 35.26: east runs down and right), framed by `camera fit` from then on / back to perspective, the camera where it is; `V` in the window switches between them |
| `camera orbit <yaw> <pitch>` | Degrees; yaw 0 looks north, 90 east; pitch 5 to 89.5 |
| `camera dist <m>` | Distance from the target |
| `camera look <x> / <y>` | The target: a map position on the map, meters from the floor's northwest corner on a floor |
| `drag <dx> <dy>` / `pan <dx> <dy>` / `scroll <ticks>` | What the mouse sends: orbit (a drag right looks right, down looks down, 0.25 degrees a point), pan, zoom (up zooms in) |
| `click <px> <py> [move\|place]` | On the map, pick the factory there, or set the origin (a `place` in a design) where the pixel meets the ground when there is none yet; a plain click never moves one that stands. `move` (a Ctrl-click) moves the origin, or a design's box (`stand`); `place` (a Shift-click) a design's place. On a floor, select the block or input there |
| `radius <m>` | The factory's radius, up to 20,000 m |
| `save` | Log the origin and radius with `fac state origin` and `fac state radius` |
| `settle` / `wait <n>` | Frames pass until the camera reaches its goal / n frames pass |
| `shot <path.png>` | Write the frame to a PNG |
| `dump` | Print what the view shows as one JSON line |
| `quit` | Close the window |

The camera eases toward each goal at a fixed step in a script, so a
script draws the same frames every run; `settle` ends exactly on the goal,
so `click` at the middle of the screen (`639.5 359.5` at 1280 x 720) picks
exactly the point `camera look` named. A bad line stops the script: stderr
names the line and fac-view exits 2.

`dump` gives `scene`, `frame`, `width`, `height`, `camera` (`target_m` in
the game's frame, meters, x east and y south; `yaw`, `pitch`,
`distance_m`, `ortho`, `settled`), `origin` (as the map writes it, or null),
`radius_m`, `in_reach` (each node within the radius: `id`, `resource`,
`purity`, `distance_m`), `message` (what the last command said, such as
`logged origin -60,000 / -212,000; logged radius 400`, or why it changed
nothing), and `floor`: `command`, `error` (fac's message, or null),
`fits`, `width_m`, `height_m`, `blocks` (`label`, `machine`, `machines`,
`placed`), `inputs` and `outputs` (`item`, `per_minute`, `surplus`,
`passed_per_minute`), `belts` (a count), and `boxes` (each machine's box,
`min_m` and `max_m`, in the floor's frame). In a design with a goal and
a place, `factory` is the ghost on the map (else `null`): `turn_degrees`,
`center_m` (where the box stands: the `stand`, else the place), `width_m`, `height_m`, `fits`, `in` and `out` (the sides as
they stand after the turn, the nearest when it is turned between them),
`in_bearing_degrees` and `out_bearing_degrees` (the way each side faces,
degrees clockwise from north), `corners_m` (north-west one first, clockwise),
`outputs` (`item`, `at_m`), `buses` (the trunk's lanes, one per resource
the plan mines, each running out of one ingress at the middle of the input
side, 4 m apart, only as far as its farthest node's junction: `item`,
`per_minute`, `from_m`, `to_m`, `nodes`, `behind`, `spur_total_m`, and
`spurs` of `id`, `along_m`, `across_m`, `length_m`; empty with a transport
line), `ingress_m` (with a line, where it comes in: the place), `line`
(with a line, fac's plan `transport` in map meters: `from_m`, `toward_m`,
`chosen`, `length_m`, `spur_m`, `cost_m`, `stations` of `along_m`, `at_m`,
and `joins` of `id`, `resource`, `per_minute`, `spur_m`, and `segments`
of `from_m`, `to_m`, and `load` of `item`, `per_minute`; else `null`),
and `note`, why a part is missing (no
place yet, no radius for fac to pick nodes). `scout` (after `scout`; else
`null`): `goals`, `near`, `within_m`, `radius_m`, `places` (how many fac
tries), `places_shown` (how far the playback has come), `done`, and
`candidates`, each one shown so far: `number` (in the order fac found
it), `rank` (once done; `null` while playing or when beaten), `status`
(`standing` or `beaten`), `beaten_by` (a number), `picked`, `place`,
`toward`, `cost_m`, `length_m`, `spur_m`, `longest_spur_m`, `stations`,
`nearest_factory_m`, `fits`, `binds`. A dump mid-play shows what the
window shows then; once `done`, what stands is fac's answer. Positions are map meters, x
east and y south, to the centimeter. From a real run, a heavy modular frame
turned 90 degrees: `"turn_degrees":90,"center_m":[2808.89,-1558.13],"width_m":216,"height_m":236,"fits":true,"in":"north","out":"south"`.
A spur's `along_m` is how far out along the trunk its node projects,
negative when the node lies behind the ingress (its line then runs to the
lane's start); `across_m` is the distance across from the trunk's middle,
positive to its right as it runs out. The lanes stand side by side in the
order whose spurs cross the fewest other lanes. The dump is for reading what is on screen; for exact numbers,
ask fac itself.

On Linux with no screen, run it under a virtual display with software GL
(packages: `xvfb libgl1-mesa-dri libx11-dev libxi-dev libxcursor-dev
libgl-dev`):

```
LIBGL_ALWAYS_SOFTWARE=1 xvfb-run -a -s "-screen 0 1280x720x24" zig build shots
```

Pixels differ between GPUs and software GL, so compare dumps, not PNGs;
read the PNGs to see what a player would.

## Not built yet

These are on the roadmap (ROADMAP.md, The ladder) and are not commands
yet. `fac help --json` lists what exists.

- Unlocks by tier, and belt and pipe speeds from the game data (step 4).
  Until then the plan checks machines against a tier table fac owns (from
  the wiki), may use recipes the player has not unlocked, and uses belt
  and pipe speeds fac owns.
- Recipe unlocks as a suggestion (step 7 waits on step 4): `suggestions`
  gives a lower rate, a radius or nodes to claim, power, and the tier
  that unlocks the plan's machines, but not the milestone or research
  that unlocks a recipe.
- Optimization over alternates (step 8). The plan lists unlocked alternates
  but does not use them.
