---
name: play
description: >-
  Play Satisfactory alongside the player with fac: turn what they say about
  their game into fac's state log, plan goals with `fac plan`, name what
  stops a goal and the smallest step that fixes it, explain a plan as a
  build list they can follow in game, commit to the plan they chose, log
  it built, and plan what's next on top of it. Use when the player asks for help
  planning their factory with fac, starts or sets up a playthrough, tells
  you what they have unlocked or built, asks what's next, what they can
  build, or how to reach a goal (Heavy Modular Frames, Computers, Adaptive Control Units),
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
| I'm building somewhere new / back at my base | `fac state origin "<x> / <y>" --json`: a new place is a new factory (section 4) |
| I'll go about a kilometer | `fac state radius 1000 --json` |
| I'm using that iron node | `fac state claim <id> --json` (the id from `fac nodes` or a plan) |
| I unlocked Pure Iron Ingot | `fac state unlock pure iron ingot --json` (alternates only) |
| I'll build that plan (5 RIP a minute) | `fac state commit rip 5 --json` (section 4) |
| It's built / the screws are up | `fac state built --json` / `fac state built --part screws --json` (section 4) |
| I built 5 RIP a minute (never committed) | `fac state built rip 5 --json` (section 4) |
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
   `surplus` (Heavy Oil Residue from Plastic), and `sinks` says how each
   goes in the AWESOME Sink. Recycle (the default) or `--export <item>`;
   a floor's `risks` are recycled inputs that can back up and lock it.
   `--byproduct <item>=recycle+sink` (or `+store`, `+export`) gives the
   floor an overflow port so it never locks; `--pass <raw item>` runs its
   miners at full clock and passes the rest through. Commit with the picks
   and sides the player wants: `fac state commit` keeps them.
5. **Floor**, when they ask what fits: `fac layout row <machine> <n>
   --json` for a step's machines (or `pair` for two rows on one belt)
   gives `bounds_cm` and `foundations_per_floor`. Boxes only: a machine
   takes everything in at one end and gives it out at the other, but fac
   does not know where along the end each port sits. For the whole
   plan as a floor plan, `fac layout floor <goals> --in <side> --out
   <side>`: blocks, belts, loops, and a map.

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

## 4. Burn it down: move, plan, commit, build, then what's next

The playthrough is a loop: move, plan, commit, build. The player checks in
the plan they chose, builds it, marks that checkpoint built, then explores
the next plan on top of what stands. Logging is what makes the next plan
honest: without it, fac plans from zero and spends the same power and
nodes twice.

1. **Move.** When they build somewhere new, log where:
   `fac state origin "<x> / <y>" --json` (and `fac state radius` for how
   far they will go). Plans then use the real nodes near them. **Moving
   starts a new factory**: a factory is a place and its goals, and every
   commit and built line records the origin it was planned at. So "1 RIP
   here, and 1 RIP over there" is two factories, each with its own parts,
   and what the first spends (power, nodes) stays spent. To build more of
   a factory, go back to its place first (`fac state show` lists each
   factory's place to copy), then plan, commit, or log `--part` there.
   When the player names a direction for the factory's transport line
   ("a belt out east toward the pure iron"), plan with `--toward "<x> /
   <y>"`: fac then picks nodes along that line, within the radius of it,
   and gives each node's spur (`line_m`), so the build is one line with
   short spurs rather than a belt to each node. `--toward best` lets fac
   pick the line; commit with the same `--toward` and fac keeps the line
   with the factory, so later plans there run along it.
   When the player asks where to build ("where should the frames go?"),
   run `fac scout <goals> --json`, with `--near "<x> / <y>" --within <m>`
   when they name an area. It gives the places no other beats, each with
   its line and what it is best at (line and spurs, stations, longest
   spur, nearness to their factories, and what binds when it does not
   fit). Offer the two or three that differ most, say what each trades,
   and let the player pick; then plan it with `--origin <place> --toward
   <toward>`. A model choosing for the player is a proposal, never a
   commit: `docs/system-one.md`. With the player's window open on a
   design (`fac design <file> ... --ui`), type `scout` there instead so
   they watch fac search, then `pick <n>` for the one they choose.
2. **Plan** the goal (section 2) and give the build list (section 3).
3. **Commit** the plan they chose: `fac state commit rip 5 --json` (or
   several goals: `rip 5 rotor 4`). fac plans it under the state as it
   stands and records it as it will be built: its steps (recipe, machines,
   clock), its power, exactly, and the nodes it picked. It must fit, as a
   built line must. Until it is built it holds its power and nodes from
   every other plan, so exploring the next plan meanwhile is honest; its
   own plan shows its parts "committed". Read the line back: "committed: 1
   Heavy Modular Frame a minute, up to 241.25 MW, on 5 nodes".

<!-- golden: state-commit -->
```text
$ fac state commit hmf 1
Committed: until you log it built, it holds up to 241.25 MW and 5 nodes from every other plan. Build it, then log it: fac state built
```

4. **Build, then mark it built.** The player builds it in game; ask them
   to say when it runs. Then `fac state built --json` marks the latest
   committed plan built, all of it. Built on an output, its inputs are
   built too. Read the `note` back: whether the committed plan is built
   in full.

<!-- golden: state-commit-built-rest -->
```text
$ fac state built
Your committed plan is built in full: plan the next one on top of it.
```

   Nothing committed? `fac state built` alone logs nothing, exit 1: commit
   first, or name what they built, with the goals and rates they planned:
   `fac state built rip 5 --json`. fac plans it again under the state as
   it stands and logs what that plan spends.

<!-- golden: state-built -->
```text
$ fac state built rip 5
Logged event 4 to fac.state: built Desc_IronPlateReinforced_C 5; steps Recipe_IronPlateReinforced_C 1 at 100%, Recipe_IronPlate_C 2 at 75%, Recipe_Screw_C 2 at 75%, Recipe_IronRod_C 1 at 100%, Recipe_IngotIron_C 2 at 100%; power 41.5; nodes BP_ResourceNode123_5084; origin -104,000 / -203,000
```

   **Built only part of it?** A big plan goes up a piece at a time. Every
   step of `fac plan` is a part with a short id, listed under "Parts, by
   id" (`parts` in JSON). Log the piece that runs by its id:
   `fac state built --part screws --json` for the committed plan, or
   `fac state built rip 5 --part screws --json`. A part is its step and
   every step that feeds it, at exactly the share they need; repeat
   `--part` for more. An id the plan does not have fails, exit 1, with the
   plan's parts as candidates: read them to the player and pick again.

<!-- golden: state-built-part -->
```text
$ fac state built rip 5 --part screws
Logged event 4 to fac.state: built Desc_IronPlateReinforced_C 5; part screws; makes Desc_IronScrew_C 60; steps Recipe_Screw_C 2 at 75%, Recipe_IronRod_C 1 at 100%, Recipe_IngotIron_C 1 at 50%; power 12.625; nodes BP_ResourceNode123_5084; origin -104,000 / -203,000
```

   Plan the same goals at the same rates again, from the same origin, and
   the built parts show "built": fac plans only the rest, on the power and
   nodes left. `--part <id>` always means the factory at their origin;
   `fac state built` alone logs the latest committed plan at their origin
   (else the latest anywhere), planned at its own place. Then
   `fac state built` (or `fac state built rip 5`) without `--part` logs
   that rest; once all of it is built it logs nothing ("every part of
   this plan is already built").

<!-- golden: state-built-part-plan -->
```text
60            Screws               built                   belt Mk 1
  built    screws                 2 x Constructor at 75%
```

5. **What's next.** Explore the next plan on top. Every plan now gets what
   is left: the power limit is the budget less the built lines' and what
   committed plans hold, and their nodes are taken. A goal that fit before may not now, and that is the point:
   the player learns "I can't do this yet" before they build it.

<!-- golden: state-built-plan-power -->
```text
$ fac plan "smart plating" 2
  binds  power: needs up to 54.0375 MW, 18.5 MW left of the 60 MW budget after 41.5 MW built
  46.5  Iron Ore  mined on the nodes of the factory for 5 Reinforced Iron Plate: run its extractors faster  at -104,000 / -203,000  0 m away
    fac state power 95.5375
```

Before the Reinforced Iron Plate line was logged, the same plan fit at
54.0375 MW of 60. Now the choices are the usual ones (section 2): more
power (95.5375 MW keeps 2 a minute; the suggestion counts the built
line's 41.5), or plan less. A node holds one extractor, so a plan never
stands on a built line's node; but the line's miner below 100% leaves the
rest of its node, and a plan of other goals takes that first (run that
miner faster), before it picks other nodes:

<!-- golden: state-built-plan-node -->
```text
  45  Iron Ore  mined on the nodes of the factory for 5 Reinforced Iron Plate: run its extractors faster  at -104,000 / -203,000  0 m away
```

What a built line makes is spoken for: it feeds what the player built it
for, so a plan of other goals never uses it and makes everything it
needs anew. Only a plan of the line's own goals, at the same rates,
builds on it; "another rate is another factory", so such a plan offers
no lower rate to fit, and only from the same origin: at another place the
same goals are a new factory, planned in full:

<!-- golden: state-places-built-two -->
```text
$ fac state origin "-103,000 / -203,000"
$ fac state built rip 1
Logged event 6 to fac.state: built Desc_IronPlateReinforced_C 1; steps Recipe_IronPlateReinforced_C 1 at 20%, Recipe_IronPlate_C 1 at 30%, Recipe_Screw_C 1 at 30%, Recipe_IronRod_C 1 at 20%, Recipe_IngotIron_C 1 at 40%; takes Desc_OreIron_C 12 from Desc_IronPlateReinforced_C 1 at -104,000 / -203,000; power 8.3; origin -103,000 / -203,000
```

The first factory at -104,000 / -203,000 stands on the pure node
BP_ResourceNode123_5084, its miner at 10%, so the second, 10 m east,
takes 12 ore of what that node has left rather than a node of its own.
A line logged before fac recorded steps ("whole plan, no parts
recorded" in `fac state show`) feeds no plan; one logged before fac
recorded places ("no origin logged") is of its goals' factory at any
place.

5. **Build on it: free its output.** When the player says what a
   factory they built makes now feeds the next one ("the plates and
   rotors go to Smart Plating now"), log that before you plan it: `fac
   state free rip 5 rotor 4 --json` frees all it makes (its goals at
   their rates), `fac state free rip 2 --json` only 2 a minute. fac
   records which factory, by goals and place: the one at the player's
   origin when two could give it, and when neither is there it logs
   nothing and lists them by place, so move there first (`fac state
   origin`). Then move to where the next factory goes and plan it: fac
   takes what it needs from the first factory, never more than is freed
   or than it makes, and plans only the rest. Read `fed[]` back with the
   place and the distance, which is the belt they run: "2 Reinforced Iron
   Plate and 2 Rotor a minute come from your factory 10 m west; you build
   one Assembler, 15 MW":

<!-- golden: state-free-elsewhere-plan -->
```text
$ fac state free rip 5 rotor 4
$ fac state origin "-103,000 / -203,000"
$ fac plan "smart plating" 2
  fits  power: needs up to 15 MW, 23.625 MW left of the 110 MW budget after 86.375 MW built
2             Reinforced Iron Plate  from another factory         belt Mk 1
  2  Reinforced Iron Plate  from the factory for 5 Reinforced Iron Plate and 4 Rotor/reinforced-iron-plate  at -104,000 / -203,000  10 m away
```

   From ore, the same 2 a minute needs 54.0375 MW and does not fit the
   23.625 MW left. Ask more than the factory gives and fac plans the
   rest (`+ 5 from another factory` beside the step that makes it). The
   same goals at another place are another factory, so they take it too.
   Log the new factory as usual (`fac state commit`, then `fac state
   built`, or `fac state built "smart plating" 2`): it records what it
   `takes` and from where, so no later plan takes the same output again,
   and a committed plan holds it until built. `fac state free` fails,
   exit 1, when no factory has that much left to free; its `message`
   says what each has left. A plan of the first factory's own goals at
   its place now plans what was freed again. `fac state undo` takes a
   free back.

`fac state show` lists the built lines, the power they draw and what is
left, the nodes they stand on, the committed plans, and each factory's
parts, by place then goals, built or still committed (`factories` in
JSON);
`fac state undo` takes the last event back, a commit too. `fac state built` logs nothing, exit 1, when the line does not fit
(`infeasible`: log the power or reach they added first) or when the state
sets no origin and radius, so the plan picks no nodes (set them, or claim
the nodes the line stands on). It takes rates, not `max`: plan `max`
first, then log the rate it gave.

## 5. The log is the playthrough's memory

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

## 6. Gaps to tell the player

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
- Built lines' outputs are used by a later plan only once the player frees
  them (`fac state free`), and then by any other factory: other goals, or
  the same goals at another place. A plan that takes freed output offers
  no lower rate (`max` still finds the most that fits). fac says where the
  giving factory is and how far (`fed[].origin`, `distance_m`), not how to
  route the belt between them, and does not check that its belts carry it.
  Belts are not counted as spent (a belt Mk is a tier, not a capacity).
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
fac state commit rip 5 rotor 4 --json   # the plan they will build next: held for it
fac state built --json                  # once it is built: spent from now on
```

<!-- golden: play-acu-max -->
```text
Plan: 0.435985 Adaptive Control Unit per minute.
Fits, up to 0.435985 Adaptive Control Unit per minute.
  fits  power: needs up to 300 MW, budget 300 MW
```

Then ask the player: build power toward 706 MW for one ACU a minute, or
start at the most 300 MW gives and grow it?
