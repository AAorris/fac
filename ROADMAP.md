# fac: vision, quality bar, and roadmap

## Vision

fac is an exact gameplay planning companion for Satisfactory. A player, or an
AI agent working with one, starts from a goal a few steps ahead, such as 1
Heavy Modular Frame per minute, and from where they are: what is unlocked,
how much power there is, which belts, where on the map. fac answers with the
supply chain that reaches the goal, or names exactly what stops it.

fac reads the game's own data (`docs.json`, the game's
`CommunityResources/Docs/en-US.json`) and the map's resource nodes
(`mapdata.json`), compiled into fac's own IR (`src/data/fac.zon`), which holds
only the facts fac uses; the originals stay local in `bootstrap/`. It
makes every choice in a factory (recipes, machines, clock speeds, nodes,
belts) an explicit, typed, tested primitive, and builds each answer only from
answers already trusted.

What the stakeholder settled at the CP1 interview:

- **Driven by an agent.** fac is the exact engine; an AI agent talks the plan
  through with the player and calls fac's CLI with `--json`. JSON output is
  the agent's API, so it is complete and only ever grows (Q2.2).
  `docs/agents.md` is the agent's guide, and `fac help --json` describes
  every command, flag, and failure for it.
- **State is an event log.** `fac state ...` commands append events; the
  player's state is their replay. History, undo, and what-ifs branched from
  any event come free, and tests and the verifier build exact scenarios the
  same way. Reading the save file is the long-term goal; an importer will
  emit the same events.
- **Simple plans first.** Default recipes, nearby nodes, few buildings,
  modular blocks, little fiddling. Whole machines at one shared clock speed:
  2.4 Constructors become 3 at 80%.
- **Limits from the start:** unlocked tiers and milestones, belt and pipe
  tiers, a power budget, and nodes within a straight-line radius (in meters)
  of a map position, written as the map shows it.
- **When a goal does not fit, name the binding limit**, exactly: "power:
  needs 212 MW, budget 30".
- **A plan reads as a flow tree** (goal on top, rates on every edge) **and
  totals** (raw input, power, machines, belt tiers).

The whole dataset fits in memory, so fac never pages, caches to disk, or
talks to a network. Its speed comes from doing little work, in one process,
on compact data.

## The ladder

Each step uses only the steps before it and lands with its own tests. A step
is done when its contract is typed, its CLI surface has golden end-to-end
cases, and its properties are tested.

| Step | Primitive | Status |
|---|---|---|
| 0 | **Data ingest.** `fac-ir` compiles the local originals into the IR, a ZON `Dataset` of facts only, committed; fac imports it at compile time, so it decodes nothing at run time. | Done |
| 1 | **Primitives.** Items, raw resources, recipes, machines, per-minute rates; map nodes and wells by purity and what each extractor yields. | Done |
| 2 | **Node positions.** Each node's position as the map shows it (the game's units, `-249,899 / -190,381`); `fac nodes --near "<x> / <y>" --within <meters>` finds the nodes in reach and what they yield. | Done |
| 3 | **Default recipe resolution, stress-tested.** Recipe roles (production, packaging, unpackaging, conversion, byproduct recovery, event), a stated rule for the default recipe of every item, and an unconstrained resolver run over every item in the game: it must terminate, avoid loops, end at raw or gathered items, and balance byproducts. `fac item` names the default, `fac recipe` the role. | Done |
| 4 | **Unlocks and logistics data.** Milestone tiers and what each unlocks, belt speeds and pipe flow limits, all from docs.json. | Data done: the IR holds the schematics (kind, tier, requirements, what grants them), what unlocks every recipe and machine, and belt and pipe tiers with their rates. Next: the planner and state read them in place of fac's own tables |
| 5 | **State as an event log.** `fac state tier/power/belt/pipe/origin/radius/claim/unlock/built/undo` append events to a text log, `fac state show` replays it (`--at <n>` replays a prefix), `fac state log` lists it, and `--state <path>` picks the file; replay is a pure function. | Done |
| 6 | **The plan.** `fac plan <item> <rate> ...` (one goal or several) under the state: default recipes, whole machines at one clock, belt or pipe tier per edge, flow tree and totals, or the binding limit. | Done; machines are checked against the tier from a table fac owns until step 4; recipe unlocks wait for step 4 |
| 7 | **Suggestions.** The smallest unlock, node, or lower target that makes an infeasible goal fit. | Done for the lower target (`fac plan <item> max`), the radius, the nodes to claim, power, and the tier for the plan's machines; recipe unlocks wait for step 4 |
| 8 | **Optimization.** An exact rational linear program over alternates and objectives (raw use, power, machines). Later, since simple default plans come first. | |
| 9 | **Modifiers and layout.** Overclocking and its power curve, Somersloops, subfactories, spatial arrangement. Research. | Started: machine sizes, space's observations, `fac layout` (rows, grids, pairs, floors), floor plans of a plan (`fac layout floor`), where each machine stands on them, fac-view, a window on the map and a floor, and sessions (`fac map`, `fac design`) that make a factory's decisions from the terminal or the window |

### Why step 3 comes before any planner

A probe of the real data at CP1 showed that "the default recipe for an item"
is not something docs.json says, and that the obvious rule (the one standard
recipe whose main output is the item) fails four ways:

- **Ambiguity:** 21 items have several standard recipes with the same main
  output. Packaging round trips (Fuel and Unpackage Fuel, and six more),
  Converter recipes that turn one raw resource into another (Coal (Iron),
  Copper Ore (Quartz)), byproduct recovery (Residual Plastic, Residual Rubber,
  Residual Fuel), and variants (Ficsite Ingot ×3, Power Shard ×4, Biomass ×4).
- **Loops through packaging:** the only standard recipe whose main output is
  Heavy Oil Residue is Unpackage Heavy Oil Residue, and Turbofuel's only
  standard source is unpackaging, so a naive resolver cycles through the
  Packager.
- **Byproducts:** Heavy Oil Residue really comes from Plastic and Rubber, and
  Water from Aluminum Scrap and Battery, as byproducts. A resolver that walks
  main outputs as a tree cannot see them; resolution must balance flows, not
  walk greedily.
- **No default at all:** 17 inputs, among them Plastic, Rubber, and Fuel until
  the ambiguity is settled, and Biomass, Mycelia, and the nuclear wastes,
  which come from gathering or power plants.

So recipe roles are derived, the default rule is written down in one place,
and a test resolves every item in the game before step 6 builds on it.

How step 3 settled it (`src/resolve/resolve.zig`):

- **Roles** come from the machine, the recipe's shape, and its name, since
  schematics are not in the IR: event recipes trace back to the FICSMAS Gift;
  Packager recipes with one output package and with two unpackage; a recipe
  whose first output is raw converts; `Recipe_Residual*` recovers byproducts;
  everything else is production.
- **The rule:** raw items are extracted and items no recipe makes are taken
  in; otherwise a short preference table, then the one candidate in the first
  tier that has any (standard main output, standard byproduct, alternate main
  output, alternate byproduct), never unpackaging or byproduct recovery. A
  recipe MAM research unlocks counts as standard even where the data marks
  it alternate, since it needs no hard drive: so the rule itself picks
  Turbofuel and Compacted Coal, which only such recipes make on purpose. A
  choice the table does not settle is an error, so a game update that adds
  one fails a test.
- **The preference table** settles seven items, each with its reason in the
  source: Alien Protein, Biomass, Ficsite Ingot, Power Shard, Turbo Rifle
  Ammo, Heavy Oil Residue (from Rubber), and Fabric (from Mycelia, not
  Polyester Fabric, which research also unlocks).
- **The resolver** runs each default recipe once, in an order where every
  recipe that uses or also makes an item comes before that item's default, so
  byproducts net against demand exactly: 10 Rocket Fuel a minute makes the
  Compacted Coal that its own Turbofuel would otherwise need. Every item in
  the game resolves at two rates and balances item by item.

### How step 5 settled the state

`src/state/` holds the event type, the pure `replay`, and the log's text
format; the CLI reads and appends the file.

- **The log** is a UTF-8 text file, `fac.state` in the current directory
  unless `--state` names another: one event per line (`tier 3`, `power
  300.5`, `belt 3`, `pipe 1`, `origin -249,899 / -190,381`, `radius 500`,
  `claim BP_ResourceNode555`, `unlock Recipe_Alternate_PureIronIngot_C`,
  `undo`), with blank lines and `#` comment lines skipped, so it can be read
  and edited by hand. fac writes canonical forms: node ids and recipe keys
  after resolving loose names, power with at most 6 decimals, radius to the
  centimeter. So a log replays the same anywhere. A hand-edited log is
  decoded with bounds (1 MiB) and refused with its line number on any error,
  on purpose also when a game or map update drops a node id or recipe key it
  names: fac says which line, and the player edits it, rather than replay a
  different state without saying so. A log saved on Windows as UTF-8 with a
  byte order mark, or as UTF-16 with one (PowerShell 5's `>`), reads too,
  and fac appends to it in its own encoding.
- **Undo is an event**, so the log only grows. It cancels the latest event
  still in effect that is not an undo; repeated undos walk back one event at
  a time. Undos are never undone (no redo yet), and an undo with nothing left
  to cancel changes nothing on replay; `fac state undo` refuses it (exit 1)
  rather than log it.
- **An event that changes nothing is not logged** (exit 0, says so), so
  setting the same tier twice is safe for an agent and keeps the log clean.
- **Limits fac owns until step 4:** tiers 0 to 9, belts Mk 1 to 6, pipes Mk
  1 and 2 (`src/state/state.zig`). Step 4 should replace them with what
  docs.json says. Claims must be map node ids; unlocks must be alternate
  recipes, so a name that finds a standard recipe fails as `not_alternate`
  rather than reach for an alternate whose key holds the word (`rotor` is
  not Alternate: Steel Rotor). Concurrent state commands lock the log
  while they append, so each keeps its event. Claims are not checked against the radius: the state records
  facts, and the planner decides what is in reach.
- **Built lines** (`fac state built rip 5`, one goal or several) record
  what the player built and keeps, as fac planned it when logged: the
  goals, the power exactly (a fraction such as `80/3` where it is no
  short decimal, so parts built one by one add up to the plan's power;
  rounded up to 6 decimals only when the log's lines would otherwise add
  past what fac computes exactly, `state.Draws`; a line logged when it
  was always rounded reads as written),
  and the node ids the plan picked. The event holds these facts rather than the goals alone, so
  replay stays pure (the state module cannot plan) and a map or game
  update does not change what was built. Nothing is logged when the line
  does not fit, or when the plan picks no nodes (no origin and radius).
  Since parts landed, a line also records each step (recipe key, whole
  machines, clock), and `--part <id>` logs one part of the plan: a step
  and every step that feeds it, at exactly its share, with the ids and
  what they make. Lines logged before that still replay as they did.
  Parts are `planned` or `built`; placement (positions, a `placed`
  state, links between parts) and a save import that matches machines
  onto logged steps by class, recipe, and position are later steps.
- **A factory is a place and its goals.** Since places landed, a commit
  or built line records the origin it was planned at (the state's origin
  when logged), and a plan, a commit, `built <goals>`, and `--part` mean
  the factory of their goals at the state's origin: the same goals
  elsewhere are another factory, planned in full, which neither builds on
  nor is held from by the first as its own (`state.samePlace`). The
  origin names a factory, rather than a name or flag, because a plan
  needs that origin to pick nodes near the factory anyway. A line logged
  without an origin is of its goals' factory at any place, as all lines
  were, so old logs replay unchanged. A factory's goals are its net
  output, named by place and goals, for exports between factories later.
- **Not yet:** releasing one claim or lock other than by undoing back to it,
  redo, and import from a save file (the importer will emit these same
  events).

### How step 6 settled the plan

`src/plan/plan.zig` builds a plan on the step 3 resolution and the step 5
state; the CLI renders it. Every number is an exact rational; text and JSON
render the same snapshot.

- **The rate** follows the item: `1`, `2.5`, or `10/3` per minute, above 0
  and at most 1,000,000, with a denominator of at most 1,000,000 once
  reduced. Anything else is a usage error (exit 2).
- **Whole machines at one clock:** each recipe the resolution runs needs
  `exact` machines; the plan builds `n = ceil(exact)` and runs all of them at
  `exact / n`. So `n * clock == exact`, `0 < clock <= 1`, and `n` is the
  fewest that can do the work. A property test holds all three.
- **Power** is each machine's draw at 100% clock times its exact machine
  count, summed, and labeled an upper bound. The game scales draw by
  `clock^1.321928`, which is at most `clock`, so `n` machines at `exact / n`
  never draw more; the curve itself is step 9. Variable-power machines count
  their average. Resource Well Extractors draw 0 MW in the data, and the
  pressurizer each well needs is not counted; the plan says so in a note
  rather than invent a number.
- **Extraction** uses the slowest extractor of each kind (Miner Mk.1, not
  Mk.3), the first one the game unlocks, whatever the tier; the plan says
  so. Water is
  pumped anywhere, unlimited. Other resources go on nodes, or on wells when
  the map has no nodes of them. With both an origin and a radius set, the
  nodes in reach are the claimed ones, wherever they are, and every node
  within the radius of the origin; the plan takes the fewest of them that
  cover the demand, best purity first, claimed before unclaimed, then
  nearest, and runs every extractor at one shared clock. Without both, the
  plan has no position to pick nodes by: it uses the claimed nodes, then
  counts extractors on the map's other nodes by purity alone, richest first
  and never more than the map has, for the player to pick, and checks the
  demand against the whole map's capacity at 100%. The plan names which of
  the two it did.
- **Limits:** the power budget when the state sets one (`power: needs up
  to X MW, budget Y MW`), and always each resource's supply other than
  water: in reach when the state sets an origin and a radius, else on the
  whole map. Every limit is listed, fitting or binding, and
  the plan reports every binding one, not only the first. A plan that does
  not fit still prints on stdout; the reason goes to stderr and fac exits 1.
  With `--json`, stdout is empty and stderr holds one failure object with
  `error: "infeasible"`, the binding `limits`, and the whole `plan`, so an
  agent reads one shape whether or not it fits.
- **Belts and pipes:** until step 4 reads them from docs.json, fac owns the
  game's speeds, belts 60, 120, 270, 480, 780, 1200 and pipes 300, 600 per
  minute (`src/catalog/catalog.zig`). Each edge of the flow tree gets the
  slowest tier that carries it in one line, up to the state's belt or pipe;
  past that, as many lines of the state's tier as it takes. That is a note,
  not a limit: more lines always fit.
- **Alternates** the player has unlocked are listed beside the step they
  could replace, never used; choosing among them is step 8.
- **Tiers**, when the state sets one: each machine the plan builds is a
  limit, `Assembler: needs tier 2 (Part Assembly), you have tier 0`, from
  the milestone that unlocks it (`machine_unlocks` in
  `src/catalog/catalog.zig`, a table fac owns, read from the official
  wiki for Satisfactory 1.0, until step 4 reads unlocks from docs.json;
  a dataset test holds a row for every machine). A tier counts as every
  milestone in it. One above the tier binds at any rate, for one goal or
  several. Machines in lines already built are not checked: they stand.
  Recipes are not checked against the tier: the plan may use recipes the
  player has not unlocked, and says so.
- **What is built is spent.** The power limit is the budget less what
  built lines draw, no extractor or suggestion uses a node one stands on,
  and the power suggested adds theirs back. Their outputs are spoken for,
  never supply for a plan of other goals. A plan of a line's own goals at
  the same rates builds on its steps and plans only the rest; another
  rate is another factory, so such a plan suggests no lower rate. Belts
  are not spent: a belt Mk is a tier.
- **Several goals are one plan.** `fac plan rip 5 rotor 4` resolves
  every goal at once, so what two goals need is made by one step, from
  one extraction, under one set of limits; planned one by one, their
  shared ore and power would count twice. The most that fits scales the
  goals together, keeping their ratio as a milestone does; `max` plans
  one goal alone.
- **Not yet:** recipe unlock checks (step 4), the power curve and
  overclocking (step 9). Suggestions for a plan that does not fit came
  with step 7, below.

### How step 7 settled suggestions

`src/plan/suggest.zig` reads a plan and its state and says what makes the
plan fit; every plan carries the answer, in text under `To fit:` and in
JSON as `suggestions`, also inside the `infeasible` failure on stderr.
Every figure is exact, and property tests hold each one on fixtures and on
the real map.

- **Linearity, checked rather than assumed.** The resolver scales every
  step with the rate, so machine counts, steps' power, and raw demand are
  linear through 0. Extraction power is not: it is the extractors' work,
  `k * demand / capacity(k)` for the fewest `k` that cover the demand,
  which jumps where one more extractor is taken. So power is linear on
  each piece between those breakpoints, and each piece's best rate is
  exact: the piece's top if it fits, else top times budget over power
  there.
- **The most that fits** walks the pieces from the top of what supply
  allows down, and stops at the first rate that fits. With a reach the
  nodes go richest first, power only grows, and the fitting rates are one
  interval. Without a reach the claimed nodes go first whatever their
  purity, so a pure node joining an impure claimed one lowers power, and
  the fitting rates need not be one interval; the walk still finds the
  largest (a fixture test covers that case). The answer is a rate `fac
  plan` takes: exact when its denominator is at most 1,000,000, else
  rounded down to 6 decimals, never up, and at most 1,000,000; a most
  below 0.000001 is no rate `fac plan` takes. The walk runs in i64 and,
  for the rare plan whose numbers pass it, again on big integers, so a
  budget like 333.333333 MW never costs the plan. JSON gives
  it twice: `max_per_minute`, a number (Q1.1 rounding), and `max_rate`,
  the exact string to type. `fac plan <item> max` plans it, and fails as
  `infeasible` with `no rate fits` when nothing does, as when a resource
  has no node in reach. Property tests: the most fits, one 6-decimal tick
  more binds, no larger rate typed with 6 decimals fits, and the answer
  does not depend on the rate planned.
- **More reach**, per binding resource: the smallest radius, rounded up to
  the centimeter, whose nodes and the claimed ones cover the demand with
  the plan's extractor, and the other way, the fewest nodes outside reach
  to claim, and of those the set whose farthest node is nearest. When the
  whole map falls short, both are absent and the row says what the map
  gives. Past 20,000 m, the widest radius the state takes, only the
  claims are offered. Property tests: the radius fits and a centimeter
  less binds; the claims fit.
- **More power**: the budget the plan needs at the suggested radius,
  rounded up to 6 decimals, since a wider reach changes the extractors and
  so the power. The radius suggestion is the largest of the resources';
  setting it and the power makes the plan fit at the same rate (property
  tested). When the plan at that radius would pass what fac computes
  exactly, no radius is suggested and the power is the plan's as it
  stands.
- **The tier**: when a machine binds above the state's tier, no rate
  fits, and the suggestion is the lowest tier that unlocks every machine
  the plan builds, with the most of every goal that fits together
  there. No other unlock is suggested: what a tier unlocks beyond
  machines is step 4 data fac does not have.

Beside step 7, names learned players' shorthand (`src/catalog/catalog.zig`):
when no name or key matches loosely, initials do, so `hmf` is Heavy Modular
Frame and `acu` Adaptive Control Unit. A word is a run of letters (its first
letter) or a run of digits (every digit); a name needs two words to have
initials; a recipe named `Alternate: X` also answers to X's initials. A
loose match always wins, so initials never change what a name already
meant (property tested), and initials several names share are `ambiguous`
with every match.

### How step 9 starts: space

Layout starts with a building block, not a layout engine: accurate
observations of where machines stand, then arrangements built only
from them, and `fac layout` to show them (`src/space/`).

- **The frame** is the game's own: whole centimeters, x and y
  horizontal, z up, as the map's positions are. No rational is needed;
  nothing here divides.
- **A placement** is a machine, the centre of its base, and a yaw in
  quarter turns only (the steps the game snaps to on foundations). A
  layout is a slice of placements; turning or moving one is a pure
  function, and turning a whole layout about a pivot turns each yaw too.
- **A box** is derived from a placement and the machine's size, never
  stored: centred across the floor, rising from it, half-open, so
  machines that only touch do not overlap. A quarter turn swaps width
  and length. Every size is even, so every box is centred exactly.
- **Observations**: which boxes overlap (every pair, in a fixed order),
  the box around them all, how many 8 m foundation squares they stand
  over, the least pitch of a row (whole meters), and the least floor
  height that clears them (whole meters), plus snapping a point to a
  grid. Snapping and standing a layout on a height have no caller in
  fac yet.
- **Property tested**: four quarter turns are the identity; overlap is
  symmetric; moving or turning a whole layout keeps which machines
  overlap; a row at the least pitch never overlaps and 1 m closer always
  does, for every machine, yaw, and axis; bounds hold every box and
  nothing more; foundations match a brute-force count.

- **Arrangements** are layouts made from placements and nothing else: a
  row of n along x, centred on the origin; a grid of copies along y; a
  pair, the second copy turned 180 degrees across an aisle; a stack of
  floors; standing a layout on a height. Property tested: at least the
  least spacing, rows, pairs, grids, and stacks never overlap and their
  bounds are their parts added up; a stack one step below its least
  floor height always overlaps.
- **`fac layout row|grid|pair`** prints an arrangement in meters, the
  pitch and floor height it chose (the least that fits unless
  `--pitch`), its bounds, foundations a floor, and every placement;
  overlapping machines exit 1 with `error: "overlap"`.

- **Ports and manifolds** (library only): a port is a machine's belt or
  pipe face in its own frame, turned and moved with its placement; a
  manifold is the straight line `lane` out from one port of every machine
  in a layout, with a tap for each, or `NotInLine` when the ports do not
  line up. Property tested with a made-up machine: a manifold moves and
  turns with its row.

- **Floor plans**: `src/floor/` lays out any graph of blocks with ports
  as a layered drawing, like a circuit: inputs on one side, outputs on
  any side, columns from the input side, blocks ordered to cut crossings,
  each net its own track in the channels between columns, and edges that
  run against the flow (a byproduct fed back) found and routed as loops.
  Property tested on 1000 random graphs with every pair of sides: belts
  stay axis-aligned, inside the floor and out of blocks, meet only to
  cross straight or where they split or merge, and crossings are counted
  exactly. `fac layout floor` makes a plan's steps blocks (one row of
  machines each, a manifold an item down each side) and lays them out;
  every item in the game lays out. Rough: ports are sides only.
- **Byproducts**: each factory recycles a byproduct (the default) or
  exports it (`--export <item>` on `plan` and `layout floor`), and every
  surplus says how the AWESOME Sink takes it: as is, after one recipe (a
  fluid is packaged or refined first), or not at all. A floor lists each
  block input a recycled byproduct feeds, recycled against fresh, as an
  overflow risk. Tested on the real data: every item's sink answer, and
  with every byproduct exported, no floor has a risk.
- **Plan, adjust, commit**: `--byproduct <item>=<picks>` picks recycle,
  export, store, and sink per byproduct, several at once; recycle with a
  destination gives the floor an overflow port, so the risk is handled.
  `--pass <raw item>` runs its extractors at full clock and passes the rest
  through the floor on a through line. A floor's score is belt cells plus
  empty cells; two column rules are tried and the lower kept. `fac state
  commit` and `built` keep the picks, passes, and sides with the factory's
  line, and later plans of it use them. Tested on the real data: the
  overflow port and pass-through line, and on random graphs, both column
  rules pass the floor checks. Not yet: the sink's processing steps as
  blocks, sizes for sinks and storage, and changing a committed plan's
  picks in place (undo, then commit again).

- **Where machines stand on a floor**: `floor_plan.placements` gives each
  machine's middle and yaw, turned with the floor, and `layout floor
  --json` gives them as `placements`. Tested on every item in the game and
  every pair of sides: each machine's box inside its block, none
  overlapping.
- **fac-view** (`src/view/`, and its window in `view/`): the map's nodes
  in 3D, a click for the origin, a radius showing the nodes in reach, and
  save through `fac state`; and a floor as fac laid it out, drawn from
  `layout floor --json`. It asks the dataset for facts and the CLI for
  answers, so it shows what an agent reads. Every input is a text command,
  so a script drives it as a person does and it writes PNGs and JSON
  dumps: an agent with no screen checks it under a virtual display. Not
  yet: terrain or map imagery, editing a floor by hand, and the plan's
  flow beside the floor.
- **Sessions** (`src/session/`): `fac map` and `fac design <file>`, a REPL
  over one model whose lines come from the terminal, a script, or the
  window (`--ui`), each answered as text or JSON. A design file is an
  event log of decisions (goal, pass, export, byproduct, sides, place,
  undo), logged only when fac lays the design out; `commit` logs it to
  the state through `fac state`. No daemon: the session watches the state
  log and the design file. `--record` writes a script that replays the
  session. The floor's spot and turn on the map: a design's `turn`
  and `stand` decisions and a ghost (a black box at its stand, apart from
  the place the plan's nodes are picked around, its input and output
  sides, and one trunk out of the middle of its input side, a lane per
  mined resource, with the plan's nodes joined to their lanes by straight
  spurs), laid out by fac as if the player stood at the place
  (`--origin` on `plan` and `layout floor`). A factory's transport line:
  `--toward` runs it from the origin toward a point, and the radius
  reaches from that line, not the origin alone (a capsule; a circle is the
  line of one point), so fac picks nodes along it, the nearest the line
  first among nodes alike, exactly (`Position.lineDistanceSquared`), and
  suggests the radius of the line that covers the demand. The plan shows
  the line (`src/plan/transport.zig`): a station where each spur meets it,
  what each stretch carries in, and its cost, line and spurs in meters;
  `--toward best` picks the cheapest line toward a node the plan mines.
  With a line, `layout floor` takes everything in at one ingress, to a
  station block that feeds each item on (`floor_plan.layIngress`).
  `state commit` and `state built` keep the line with the factory (`;
  toward` in the log), and its later plans run along it. A design takes
  `toward <x> / <y>` or `toward best` (`L`, `Shift`-`L`); the ghost draws
  fac's line, stations, and spurs, and stands the box on it, its ingress
  at the place.
  `fac scout` finds places: at each free node of a resource the plan
  mines, the line `--toward best` takes, keeping the candidates no other
  beats on fit, line and spurs, stations, longest spur, and nearness to
  the player's factories (`src/plan/scout.zig`), with each count typed for
  whoever picks. The search steps (`scout.Search`), cheapest possible
  place first, and `--events` prints each step; a design's `scout` plays
  them back on the map and `pick` takes a candidate as its place and line.
  How a player, an agent, and a decision model choose
  among what fac computes, and how a search shows itself in fac-view, is
  in `docs/system-one.md`. Not yet: recipes and
  alternates as decisions, nudging the ghost, a bus that routes around
  the box, and a shared session (`--listen`).

- **Build sheets** (`fac sheet`) count what to bring and what it costs:
  `catalog.build` holds each building's build cost (the game's build gun
  recipes, from Satisfactory Tools' read of docs.json for 1.0), the power
  pole and line rules, and each machine's ports (how many belts and pipes
  in at one end and out at the other, from the wiki). A block's manifolds
  are measured to each machine's port (`floor_plan.portRuns`), and power
  is a chain of Mk.1 poles plus a line of poles out to each node.

Next comes where along its end each machine's port sits, which no public
source gives (fac takes the middle; measuring them in the game would
settle it), so a floor's manifolds sit on real ports; then the build gun
recipes read from docs.json into the IR in place of `catalog.build`'s
table; then denser floors (blocks sharing a column's height, shorter
channels).

### Known gaps in the data

These are true of docs.json as fac reads it today. Each must be handled
before the level named.

- **Resource Well Extractor draws 0 MW** in docs.json. Its power comes from
  the Resource Well Pressurizer (`FGBuildableFrackingActivator`), which fac
  does not read yet. The plan's power totals leave it out and say so in a
  note (step 6); reading the pressurizer closes the gap.
- **Power plants are not modeled.** Uranium Waste and Plutonium Waste are
  recipe inputs that only power plants make (`src/dataset_test.zig` pins
  this). Generators and fuels belong with step 9.
- **Alternates are marked two inconsistent ways** in docs.json (key prefix
  and display name). fac counts either (`isAlternate` in `src/docs/docs.zig`).
  Which alternates a player has unlocked is state (step 5), not data.
- **Building sizes are not in docs.json.** fac owns each machine's size,
  whole centimeters, from the official wiki's infobox, used as its
  clearance box (`machine_sizes` in `src/catalog/catalog.zig`, one cited
  row per machine; the wiki shows none for Converter, Packager, and
  Quantum Encoder, whose rows come from satisfactory-calculator.com).
  `src/dataset_test.zig` fails when a machine has no size. Step 9's
  layouts build on these, through `src/space/`.
- **Schematics are not in the IR**, so fac does not read what a milestone
  unlocks. Until step 4 does, fac owns the milestone that unlocks each
  machine (`machine_unlocks` in `src/catalog/catalog.zig`), read from the
  official wiki for 1.0; recipes are not checked against the tier.

Found when step 4 read unlocks (2026-12-12):

- **Background unlocks name no milestone.** "Oil Processing 2"
  (`Schematic_5-1-1_C`), "Matter Conversion - Background Unlocks", and their
  kind are `EST_Custom` schematics that the game grants with a milestone in
  code: docs.json has no link from the milestone, only a matching tier and
  the key's numbering. The IR keeps them as `custom` with their tier and no
  `granted_by`; "Starting Blueprints" (tier 0) is one, held from the start.
- **MAM research has a tier but is not a milestone tier.** A recipe
  unlocked only by research (47 of the 291) needs that research, which the
  state does not track yet.
- **Requirements can be "any of".** 59 dependency groups need any one
  schematic rather than all (`Requirement.all`); one dependency is on a
  game phase, which names no schematic and is not kept.
- **Two shop items require schematics docs.json lacks** (Gas Filters needs
  `Schematic_6-4_C`, Supercomputer `Research_Caterium_6_1_C`), left over
  from removed content. Neither unlocks anything fac knows, so neither is in
  the IR; a kept schematic that named a missing one would fail `fac-ir`.
- **Shop variants share a HUB tier's rate.** Clean Pipeline Mk.1 and Mk.2
  are AWESOME Shop twins of the HUB's pipes; the Mk tiers count the HUB's
  unlocks only (`catalog.progressionRates`).

And of mapdata.json, found when fac learned the map:

- **Purity multipliers are not in either file.** fac owns the game's rule,
  impure ×½, normal ×1, pure ×2, in one place (`Purity.multiplier` in
  `src/catalog/catalog.zig`).
- **Map limits are at 100% clock, without belts or pipes.** Overclocking
  arrives in step 9. Belt and pipe throughput from docs.json is in the IR
  (step 4); until the planner reads it, "map maximum" is the 100% figure,
  and the plan uses belt and pipe speeds fac owns, which a test holds equal
  to the IR's (step 6).
- **A well needs a pressurizer per core** to run any of its satellites. fac
  counts wells (17) but not their power. Needed with the 0 MW gap above.
- **Geysers are skipped.** They sit among the wells with no resource and
  belong to geothermal power, with step 9.
- **The `obstructed` flag is ignored.** Every node that has it says false;
  fac counts every node as usable.

## Quality bar

These rules hold for every change. Cite their IDs in plans and reviews.
`.claude/skills/verify/SKILL.md` says how to check each one.

### Q1 Correctness

- **Q1.1** Every amount, rate, duration, and power figure is an exact
  `Rational` (`src/core/rational.zig`). No floating point in the model or in
  any computation. Text and JSON print decimals rounded to 6 places, exact
  when the value terminates; JSON also gives every such field `x` exactly,
  as the string `x_fraction` (`"10/3"`), so nothing an agent chains is
  rounded (`src/cli/json.zig`). Two exceptions, both whole centimeters so
  distances compare exactly in integers: map positions, rounded once when
  mapdata.json is decoded (`Position` in `src/catalog/map.zig`), and
  machine sizes (`machine_sizes` in `src/catalog/catalog.zig`). fac-view
  draws with floats, which only place pixels; a point picked on its map
  is rounded to the centimeter once, as a map position is.
- **Q1.2** Outside bytes never crash or hang fac. `docs.json`, command-line
  arguments, the player's state log, and any future input file are decoded
  with bounds and return errors with context. Every decoder of outside bytes has a property test that
  feeds it random bytes.
- **Q1.3** The real dataset's invariants are tested against
  `bootstrap/docs.json`: every reference resolves, every recipe has one machine and at
  least one product, every duration is positive.
- **Q1.4** Output is deterministic. The same input gives byte-identical
  output: no hash-map iteration order, clock, or unseeded randomness reaches
  it. Property tests use fixed seeds.

### Q2 Interfaces

- **Q2.1** Results go to stdout, diagnostics to stderr. Exit 0 on success, 1
  when a query fails (not found, ambiguous), 2 on a usage error.
- **Q2.2** Text and `--json` render the same snapshot struct. A JSON field is
  only ever added, never renamed or removed.
- **Q2.3** Flags are kebab-case. Every command and flag is documented in
  `fac help` and covered by a golden end-to-end case.

### Q3 Performance

- **Q3.1** Budgets live in `bench/budgets.zon` and are measured on a
  ReleaseSafe build. `zig build bench` fails when a budget is exceeded.
- **Q3.2** A budget only gets looser by an explicit decision recorded in its
  comment, with the measurement that justified it.

### Q4 Architecture

- **Q4.1** Dependencies point one way: `core` ← `catalog` ← `docs`,
  `mapdata`, `resolve`, and `state` ← `plan` ← `cli` ← `main.zig`;
  `space` depends on `core` and `catalog` only; `floor` depends on
  nothing of fac's, and `plan`'s floor plan on `floor` and `space`;
  `view` reaches fac through a runner it is handed (`view.Fac`), and
  `session` holds a view and a design; `cli` runs sessions and hands them
  `cli.InProcess`, and only fac-view's window (`view/`) imports `session`
  and `view` besides `cli`.
  `catalog` never parses bytes; decoders never print and never import each
  other; `cli` never decodes a file's format itself: it reads and appends
  the state log's bytes, and `state` decodes them.
- **Q4.2** `src/main.zig` only wires. Feature logic lives in the module that
  owns it.
- **Q4.3** fac reads no game or map bytes at run time: their decoders run
  only in `fac-ir`, and fac's data is the IR compiled in. The originals never
  enter git; the IR, which holds facts only, does. The one file fac reads at
  run time is the player's own state log (step 5).

### Q5 Tests

- **Q5.1** A bug fix lands with a test that fails before the fix. A feature
  lands with unit tests, and a CLI change with golden end-to-end cases.
- **Q5.2** Algebraic code (rationals, later solvers) has property tests for its
  laws, not only examples.
- **Q5.3** Never skip, delete, or loosen a test to make a change pass. Update
  a golden file only when the output change is the intent, and read its diff.

### Q6 Scope

- **Q6.1** Build from first principles: state what must be true, then the
  simplest design that keeps it true. Keep no part only because it exists.
- **Q6.2** Do the smallest change that solves the problem. No flag, layer, or
  helper for a need that does not exist yet.

### Q7 Done

- **Q7.1** Work is done only when `zig build verify` passes, the freshly built
  `zig-out/bin/fac` has been run on the changed path, and anything that could
  not be checked is named.

## Checkpoints

A checkpoint is where the stakeholder reviews direction before the next
levels start.

- **CP1** (done): repository, verification, steps 0 and 1, the map, and the
  interview that set the vision above.
- **CP2**: steps 2 to 4. fac knows where nodes are, resolves every item's
  default chain without loops, and knows what each tier unlocks.
- **CP3**: steps 5 and 6. fac answers "1 Heavy Modular Frame per minute, from
  here, with what I have" or names the binding limit.
- **CP4**: steps 7 and 8.
