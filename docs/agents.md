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
`not_alternate`, `infeasible`, `failed`. `candidates` are the nearest names
(typos allowed) for `not_found`, every match for `ambiguous`, the nearest
commands or flags for `usage` (`fac recipies` suggests `recipes`), and the
thing that was found for `not_raw` and `not_alternate` (`fac state unlock`
given a standard recipe). `failed` is anything else: a log fac cannot read
or write, nothing left to undo, `--at` past the end, or a number past what
fac computes exactly. Retry with a candidate's `key` rather than guessing a new
spelling. `infeasible` comes only from `fac plan`, and adds three fields:
`limits`, the binding ones; `suggestions`, what makes the plan fit; and
`plan`, the whole plan (see Planning a goal).

## Commands and their JSON

Top-level fields of each command's JSON. Nested `{key, name}` objects name
an item, recipe, or machine.

| Command | Fields |
|---|---|
| `items` | `items: [{key, name, form, raw, sink_points}]` |
| `item <name>` | `key, name, form, unit, raw, sink_points, description, default_source, default_recipe, extracted_by, produced_by, consumed_by` |
| `recipes [--machine m] [--produces i] [--consumes i] [--alternate]` | `recipes: [{key, name, machine, alternate, outputs}]` |
| `recipe <name>` | `key, name, machine, alternate, role, default_for, cycle_seconds, power_mw, power_range_mw, inputs, outputs` |
| `machines` | `machines: [{key, name, kind, power_mw, variable_power, unlock}]` |
| `machine <name>` | `key, name, kind, description, power_mw, variable_power, recipes, extractor, unlock` |
| `resources` | `map_version, resources: [{key, name, form, unit, extracted_by, nodes, well_satellites, wells, map_max_per_minute}]` |
| `resource <name>` | `key, name, form, unit, map_version, nodes, well_satellites, wells, extraction, map_max_per_minute` |
| `plan <item> <rate\|max> [<item> <rate> ...]` | `item, unit, per_minute, goals, state, fits, limits, suggestions, flow, steps, extraction, taken_in, surplus, totals, notes` |
| `help` | `name, version, usage, commands, flags, exit_codes, notes, numbers, errors` |
| `version` | `name, version` |
| `nodes [--resource r] [--near "x / y"] [--within m]` | `map_version, near, within_m, nodes: [{id, resource, unit, purity, site, well, position, distance_m, fastest, per_minute}], totals` |
| `state tier\|power\|belt\|pipe\|origin\|radius\|claim\|unlock <value>`, `state undo` | `path, logged, number, event, undoes, undone_event` |
| `state show [--at n]` | `path, exists, events, replayed, tier, power_mw, belt, pipe, origin, radius_m, claimed: [{id, resource, purity, site, position, distance_m}], unlocked` |
| `state log` | `path, exists, events: [{number, event, undoes, undone_by}]` |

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
  with no fraction, and so are map positions in centimeters.
- `power_mw` is the machine's draw; for a recipe whose power varies over a
  cycle it is the average, and `power_range_mw` holds `{min, max}`.

## Defaults: the recipe fac picks

`fac item` says where an item comes from by default: `default_source` is
`raw` (extracted), `unmade` (no recipe fac knows makes it: gathered, from
power plants), or `recipe`, and then `default_recipe` names the recipe and
machine. `fac recipe` says the recipe's `role` (production, packaging,
unpackaging, conversion, byproduct_recovery, event) and which items it is
the default for (`default_for`). The rule is written once, in
`src/resolve/resolve.zig`: a standard recipe before an alternate, a main
output before a byproduct, and a short list of named preferences where the
game offers a real choice.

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
$ fac state undo --json                           # cancels the latest event
$ fac state show --json
```

- A value already in effect is not logged: `logged` is false, exit 0.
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
  claimed, unlocked`). `tier`, `power_mw`, `belt`, `pipe`, `origin`, and
  `radius_m` are `null` when the player has not set them; `claimed` and
  `unlocked` are counts.
- `fits`: true when no limit binds. `limits: [{kind, resource, unit, scope,
  machine, milestone, needed, available, binding, message}]`, every limit
  the state sets, fitting or not: power, then supply, then tier. `kind` is
  `power` (`needed` is the plan's power, `available` the budget, both MW),
  `supply` (a raw resource per minute; `scope` is `reach`, the nodes within
  the radius of the origin plus claimed ones, or `map`, the whole map, when
  no origin and radius are set), or `tier`, one per machine the plan builds
  when the state sets a tier (`machine` and the `milestone` that unlocks
  it; `needed` is that milestone's tier, `available` the state's, `unit`
  is `tier`). A tier limit binds at any rate: the plan cannot be built
  until the player reaches that tier. A tier counts as every milestone in
  it. `machine` and `milestone` are `null` on the other kinds. Water is
  never a supply limit, though the Water Extractor, like every machine,
  is checked against the tier.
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
    setting the widest of them makes `fac plan` fail; claims may too). `power_mw` is the budget the plan needs with that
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
    the whole map or the whole map falls short.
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
  power_mw, inputs, outputs, unlocked_alternates}]`: each default recipe the
  plan runs. `machines` whole machines all run at `clock_percent`;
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
  per_minute}]` are the real nodes the plan stands on, richest first, then
  claimed, then nearest. With no reach to pick from (no origin and radius),
  `assumed_nodes: {impure, normal, pure}` counts the extractors placed on
  the map's other nodes, richest first and never more than the map has,
  for the player to pick.
  When the supply is short, every extractor runs at 100% and the shortfall
  is in `limits`.
- `flow: [{depth, item, unit, per_minute, total_per_minute, first, source,
  step, shows_step, extraction, byproduct_per_minute, line}]`: the tree,
  depth first from the goal. `source` is `recipe`, `extracted`, `taken_in`,
  or `byproduct`; `step` and `extraction` index the arrays above. An item
  that appears twice has `first: true` once; `total_per_minute` is its sum.
  `line` is `{carrier, mk, count}`: the slowest belt or pipe that carries the
  edge in one line, up to the player's `belt` or `pipe`, else `count` lines
  of it.
- `taken_in` and `surplus`: `{item, unit, per_minute}` that no recipe makes
  (gathered) and byproducts left over.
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
