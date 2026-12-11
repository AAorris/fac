---
name: play
description: >-
  Play Satisfactory alongside the player with fac: turn what they say about
  their game into fac's state log, plan goals with `fac plan`, name what
  stops a goal and the smallest step that fixes it, and explain a plan as a
  build list they can follow in game. Use when the player asks for help
  planning their factory with fac, starts or sets up a playthrough, tells
  you what they have unlocked or built, asks what they can build or how to
  reach a goal (Heavy Modular Frames, Computers, Adaptive Control Units),
  or asks why a goal does not fit.
---

# Playing along with fac

fac is the exact engine; you are the player's planning partner. You turn
their words into fac commands, read fac's JSON, and answer in game terms.
Never do factory math yourself: fac's numbers are exact, yours are not.
`docs/agents.md` is the full JSON contract; `fac help --json` lists every
command, flag, and failure. This page is the loop.

## Ground rules

- Use the built binary, `./zig-out/bin/fac` in this repo (`zig build`
  first; `fac` below means it), and add `--json` to every call you read. Show the player text
  output only when a table helps (`fac plan ...` without `--json` prints
  the flow tree, the nodes with map positions, and totals).
- One log per playthrough. Run fac in the player's save folder, or pass
  the same `--state <path>` on every call. The log is the shared memory of
  the playthrough: read it (`fac state show --json`) at the start of every
  session instead of asking again.
- Exit codes: 0 success (result on stdout). 1 the query failed: JSON on
  stderr, stdout empty. `error` is `not_found` or `ambiguous` (retry with a
  `candidates[].key`, or ask the player which); `not_raw` or
  `not_alternate` (the name found something else, the one candidate: tell
  the player); `infeasible`: the plan does not fit, and stderr holds
  `limits`, `suggestions`, and the whole `plan`; or `failed`: read
  `message` (an unreadable log, nothing left to undo). 2 usage: read
  `message`, fix the call.
- Numbers: every field `x` has `x_fraction`, the exact value (`"10/3"`).
  Compute with fractions; show the player the decimal.

## 1. Turn what the player says into state

"I'm at tier 6, 300 MW of coal power, Mk2 belts, base at -104,000 /
-203,000" is four events. Ask what fac needs and they did not say,
usually how far they will go for ore (the radius, in meters).

| They say | You run |
|---|---|
| tier 6 | `fac state tier 6 --json` (0 to 9) |
| 300 MW of power | `fac state power 300 --json` (the budget, MW) |
| Mk2 belts, Mk1 pipes | `fac state belt 2 --json`, `fac state pipe 1 --json` |
| base at -104,000 / -203,000 | `fac state origin "-104,000 / -203,000" --json` (as the map shows it) |
| I'll go about a kilometer | `fac state radius 1000 --json` |
| I'm using that iron node | `fac state claim <id> --json` (the id from `fac nodes` or a plan) |
| I unlocked Pure Iron Ingot | `fac state unlock pure iron ingot --json` (alternates only) |
| scratch that | `fac state undo --json` |

Each call echoes the canonical `event` it logged; read it back in plain
words so the player can catch a mistake ("logged: radius 1000 m"):

<!-- golden: play-state -->
```json
$ fac state radius 1000 --json
{
  "path": "fac.state",
  "logged": true,
  "number": 5,
  "event": "radius 1000",
```

`logged: false` means the value was already in effect: nothing to undo.
Names match loosely and by initials (`hmf`, `acu`, `pii` for Alternate:
Pure Iron Ingot); `ambiguous` lists every match, so ask which one.

## 2. Plan a goal

`fac plan <item> <rate> --json`: the rate is per minute (`1`, `2.5`,
`10/3`) or `max`, the most that fits. A plan that fits exits 0 with the
plan on stdout. One that does not exits 1 and puts this on stderr:

<!-- golden: play-acu-json -->
```json
$ fac plan acu 1 --json
{
  "error": "infeasible",
  "message": "the plan does not fit: power: needs up to 706.0125 MW, budget 300 MW",
  ...
  "suggestions": {
    "max_per_minute": 0.435986,
    "max_per_minute_fraction": "72000/165143",
    "max_rate": "72000/165143",
    "radius_m": null,
    "radius_m_fraction": null,
    "power_mw": 706.0125,
    "power_mw_fraction": "56481/80",
    "supply": []
  },
```

Read `limits` (each with `binding`) and `suggestions`, then offer the
player the real choices, smallest first, in their words:

- **Plan less**: `max_rate` is the most that fits. Plan it with
  `fac plan <item> max`, never by typing the rounded number.
- **More power**: `suggestions.power_mw` is the budget that fits this
  rate (an upper bound; see the gaps below): "one a minute needs up to
  706.0125 MW, and you have 300".
- **More reach**: `suggestions.radius_m` covers every short resource;
  each `supply[]` row gives that resource's own `radius_m` and the
  nodes to `claim` instead (id, purity, position, distance).
- **A higher tier**: a `limits[]` row with `kind: "tier"` binds when a
  machine the plan builds is unlocked above the player's tier; no rate
  fits until then (`max_rate` is `null`). `suggestions.tier` is the tier
  that unlocks every such machine, and `max_per_minute_at_tier` the most
  that fits there (`null` when something else must change too). Name the
  machine and its `milestone`:
  "Computers need a Manufacturer, from Industrial Manufacturing in tier
  6". Log the new tier only once the player has it.
- Several limits can bind at once; fac lists every one. Name them all.

Asked at tier 4, `fac plan computer 1` names three machines to unlock:

<!-- golden: play-computer -->
```text
  binds  Manufacturer: needs tier 6 (Industrial Manufacturing), you have tier 4
  binds  Oil Extractor: needs tier 5 (Oil Processing), you have tier 4
  binds  Refinery: needs tier 5 (Oil Processing), you have tier 4
  No rate of Computer fits below tier 6; at tier 6, at most 2.728926 Computer per minute.
```

Then log what the player decides and plan again. The player's state
changes only when they say so.

### Several parts at once: milestones and the Space Elevator

A milestone or an elevator phase asks for several parts together. Plan
them in one call, never one by one: `fac plan <item> <rate> <item>
<rate> ...` makes what they share once, from one extraction, under one
power budget, and says whether the whole set fits. Pick rates that
finish the delivery in the time the player wants (500 Reinforced Iron
Plate in 100 minutes is 5 a minute).

<!-- golden: plan-goals-infeasible -->
```text
$ fac plan 'heavy modular frame' 1 computer 2 'smart plating' 2
Plan: 1 Heavy Modular Frame, 2 Computer, and 2 Smart Plating per minute.
  binds  power: needs up to 504.4875 MW, budget 300 MW
  Plan at most 0.594662 Heavy Modular Frame, 1.189325 Computer, and 1.189325 Smart Plating per minute, together: fac plan Heavy Modular Frame 8000/13453 Computer 16000/13453 Smart Plating 16000/13453
```

The most that fits scales every part together, so the ratio the
milestone asks for holds: `suggestions.goals[].max_rate` is each part's
rate, and the `To fit:` command plans them. `max` plans one item only;
beside other goals it is a usage error. Tell the player how long the
delivery takes at those rates, or what power or reach keeps the rates
they chose.

A machine any part needs above the player's tier binds the whole set,
even when the other parts could be built now. `suggestions.tier` names
the tier, and `goals[].max_rate_at_tier` each part's rate there:

<!-- golden: plan-goals-tier-binds -->
```text
$ fac plan 'iron plate' 30 rip 5
  binds  Assembler: needs tier 2 (Part Assembly), you have tier 0
  No rates of Iron Plate and Reinforced Iron Plate fit together below tier 2; at tier 2, at most 18420/7 Iron Plate and 3070/7 Reinforced Iron Plate per minute, together.
```

Say which part needs the machine ("Reinforced Iron Plate needs an
Assembler, from Part Assembly in tier 2"), and offer to plan the parts
the tier allows on their own.

## 3. Explain a plan as a build list

Players build machines, belts, and miners, not JSON. From a plan, give:

1. **Mine**: `extraction[]`: each resource's extractors (`machines` x
   `machine.name` at `clock_percent`), on which nodes: `purity`,
   `position` as the map shows it (JSON is centimeters: `x: -110588` is
   `-110,588`), `distance_m` from the base. `assumed_nodes` (no origin
   and radius set) means the player picks nodes; say so.
2. **Build**: `steps[]` top-down: `machines` x `machine.name` making
   `makes[]` at `clock_percent`. `totals.machines` is the shopping list.
3. **Belts and pipes**: `flow[].line` per edge; `totals.belt_mk` and
   `pipe_mk` are the fastest needed.
4. **Power**: `totals.power_mw`, an upper bound. Byproducts to deal with:
   `surplus` (Heavy Oil Residue from Plastic).

From the quick start's plan (`fac plan heavy modular frame 1`, text):

<!-- golden: play-quick-start -->
```text
Fits, up to 1.243523 Heavy Modular Frame per minute.
  fits  power: needs up to 241.25 MW, budget 300 MW
Coal: 90 items per minute, 2 x Miner Mk.1 at 75%, on nodes in reach (240 per minute there).
  normal  60  -99,604 / -146,823   563.48 m    BP_ResourceNode122
  normal  60  -102,630 / -140,320  626.94 m    BP_ResourceNode7_380
  Machines              38, all whole
```

So: "two Miner Mk.1 on the normal coal nodes at -99,604 / -146,823 (563
m) and -102,630 / -140,320 (627 m), both at 75%; 38 machines in all;
241 MW at most of your 300." Offer to claim the nodes they will use.

## 4. The log is the playthrough's memory

- `fac state log --json` lists every event, numbered, with its undos;
  `fac state show --at <n> --json` shows the state after event n ("what
  did I have before the power plant?").
- `fac state undo --json` cancels the latest event still in effect;
  repeat to walk back. There is no redo: log the value again.
- **What-ifs never touch the real log.** Copy it and point fac at the copy:
  `cp fac.state what-if.state`, then
  `fac state power 800 --state what-if.state --json` and
  `fac plan acu 1 --state what-if.state --json`. Delete the copy after.
- A log line fac cannot read fails every state command with its line
  number; the log is plain text, so fix that line with the player.

## 5. Gaps to tell the player

Say these when they matter, every time, not once per session:

- **Machines are checked against the tier; recipes are not** (ROADMAP.md
  step 4). The milestone that unlocks each machine comes from a table fac
  owns, read from the wiki for 1.0, and a tier counts as every milestone
  in it: at tier 2, ask whether they bought Part Assembly before they
  build Assemblers. A plan may still use recipes they have not unlocked.
- **Power is an upper bound**: each machine's 100% draw times its work.
  Underclocked machines draw less in game.
- **Extraction uses the slowest extractor**: Miner Mk.1 rates, so a
  player with Mk.2 or Mk.3 miners needs fewer, or can underclock.
- Alternates the player unlocked are listed (`unlocked_alternates`), never
  used. Resource Well pressurizer power is not counted (a plan note says
  so). Recipe unlocks are never suggested.

## A first session, end to end

```sh
fac state tier 6 --json
fac state power 300 --json
fac state belt 2 --json
fac state origin "-104,000 / -203,000" --json
fac state radius 1000 --json
fac plan heavy modular frame 1 --json   # exit 0: fits, 241.25 MW of 300
fac plan acu 1 --json                   # exit 1: power binds, 706.0125 MW
fac plan acu max                        # the most that fits, as text
fac plan rip 5 rotor 4 --json           # a milestone's parts, as one plan
```

<!-- golden: play-acu-max -->
```text
Plan: 0.435985 Adaptive Control Unit per minute.
Fits, up to 0.435985 Adaptive Control Unit per minute.
  fits  power: needs up to 300 MW, budget 300 MW
```

Then ask the player: build power toward 706 MW for one ACU a minute, or
start at the most 300 MW gives and grow it?
