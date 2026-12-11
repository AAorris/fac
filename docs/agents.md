# Driving fac from an agent

fac is built to be called by an AI agent that talks a factory through with
a player (ROADMAP.md, Vision). This page is for that agent: how to call fac,
what comes back, and how to explore a supply chain with the commands that
exist today. Every command below runs on the current build.

## The contract

- Add `--json` to every call. JSON is the API: a field is only ever added,
  never renamed or removed (ROADMAP.md Q2.2). Text output is for people and
  may change.
- `--json` may go anywhere, also before the command: `fac --json item water`.
- Exit codes: 0 success, 1 the query failed (not found, ambiguous, not a raw
  resource), 2 usage error. Results go to stdout; diagnostics to stderr.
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

`error` is one of `usage`, `not_found`, `ambiguous`, `not_raw`, `failed`.
`candidates` are the nearest names (typos allowed) for `not_found`, every
match for `ambiguous`, the nearest commands or flags for `usage` (`fac
recipies` suggests `recipes`), and the thing that was found for `not_raw`.
Retry with a candidate's `key` rather than guessing a new spelling.

## Commands and their JSON

Top-level fields of each command's JSON. Nested `{key, name}` objects name
an item, recipe, or machine.

| Command | Fields |
|---|---|
| `items` | `items: [{key, name, form, raw, sink_points}]` |
| `item <name>` | `key, name, form, unit, raw, sink_points, description, default_source, default_recipe, extracted_by, produced_by, consumed_by` |
| `recipes [--machine m] [--produces i] [--consumes i] [--alternate]` | `recipes: [{key, name, machine, alternate, outputs}]` |
| `recipe <name>` | `key, name, machine, alternate, role, default_for, cycle_seconds, power_mw, power_range_mw, inputs, outputs` |
| `machines` | `machines: [{key, name, kind, power_mw, variable_power}]` |
| `machine <name>` | `key, name, kind, description, power_mw, variable_power, recipes, extractor` |
| `resources` | `map_version, resources: [{key, name, form, unit, extracted_by, nodes, well_satellites, wells, map_max_per_minute}]` |
| `resource <name>` | `key, name, form, unit, map_version, nodes, well_satellites, wells, extraction, map_max_per_minute` |
| `help` | `name, version, usage, commands, flags, exit_codes, notes, errors` |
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
- Every number is exact in fac and printed as a decimal rounded to 6
  places, exact when it terminates: a 3.333333 per minute rate is 10/3.
  `per_cycle` and `cycle_seconds` always terminate, so the exact rate is
  `per_cycle * 60 / cycle_seconds`. Compute with fractions from those,
  not by adding rounded rates.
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
  Iron Ingot) and refuses a standard recipe.
- `state show --at n` replays only the first n events: what the state was
  then.
- A log line fac cannot read (hand edited, or naming a node or recipe the
  data no longer has) fails every state command with its line number, so
  nothing is appended to a log fac misreads. The log is plain text; the
  player may fix it by hand.
- fac does not yet check the state against tier unlocks, or claims against
  the radius (ROADMAP.md, step 4).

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

fac computes machine counts for a target rate in its resolver, but no
command exposes that yet: to size a chain today, scale each recipe's rate
yourself, with exact fractions (see Numbers).

## Not built yet

These are on the roadmap (ROADMAP.md, The ladder) and are not commands
yet. Do not call them; `fac help --json` lists what exists.

- `fac plan <item> <rate>` (step 6): the supply chain for a goal under that
  state, with machine counts, belts, power, and the binding limit when it
  does not fit.
- Unlocks by tier and belt and pipe limits (step 4), suggestions (step 7),
  and optimization over alternates (step 8).
