# fac

fac is a fast, exact command-line planner for Satisfactory factories. Tell
it where you are (power, belts, where you build, how far you will go for
ore) and a goal, such as one Heavy Modular Frame a minute, and it answers
with the supply chain: whole machines at one clock speed, the map nodes to
mine, belts and pipes, power, or exactly what stops the goal and the
smallest change that fits it. Every number is an exact fraction. fac is
built to be driven by an AI agent talking a playthrough through with you.

## Build

Zig 0.17.1 exactly:

```sh
zig build            # zig-out/bin/fac
zig build verify     # the full test gate
```

Put `zig-out/bin` on your PATH, or call fac by its full path, so `fac`
runs from any folder.

## Try it in a new playthrough

In the folder where you keep your playthrough's notes (fac writes its
state log, `fac.state`, there):

```sh
fac state power 300                       # MW you can spend
fac state belt 2                          # your fastest belt, Mk 2
fac state origin "-104,000 / -203,000"    # where you build, as the map shows it
fac state radius 1000                     # how far you will go for ore, in meters
fac plan heavy modular frame 1            # one a minute
```

<!-- golden: play-quick-start -->
```text
Fits, up to 1.243523 Heavy Modular Frame per minute.
  fits  power: needs up to 241.25 MW, budget 300 MW
  fits  Coal: needs 90 items per minute, 240 in reach with Miner Mk.1
  fits  Iron Ore: needs 240 items per minute, 720 in reach with Miner Mk.1
  fits  Limestone: needs 90 items per minute, 540 in reach with Miner Mk.1
```

The plan goes on with the flow tree, the nodes to mine with their map
positions, and totals. Try `fac plan acu 1` (Adaptive Control Unit) to see
a goal that does not fit, and `fac plan acu max` for the most that does.
A milestone asks for several parts at once: `fac plan rip 5 rotor 4` plans
them as one factory, with what both need made once and one power total.
`fac help` lists every command; `fac state undo` takes back the last
change.

The loop is move, plan, commit, build: commit to the plan you chose, build
it, mark it built, and plan what's next on what is left:

```sh
fac state commit hmf 1                    # the plan you will build next: held for it
fac state built                           # built: its power and nodes are spent now
fac plan computer 1                       # planned on the power and nodes left
```

Without a commit, name what you built: `fac state built heavy modular
frame 1`.

A built line keeps its power and its nodes, so the next plan says when
the factory on the ground has no room for it yet.

A factory is a place and its goals: every line records the origin it was
planned at. Move (`fac state origin` somewhere new) and the same goals
plan a new factory there, with its own parts and the nodes near it; go
back to a place to build more of its factory. `fac state show` lists the
parts by factory.

What a factory makes is spoken for: another factory's plan makes
everything it needs anew, until you free it for what's next. Then the
next factory takes it first, and says where it comes from and how far:

```sh
fac state built rip 5 rotor 4             # a Reinforced Iron Plate and Rotor factory here
fac state free rip 5 rotor 4              # what it makes now feeds other factories
fac state origin "-103,000 / -203,000"    # move to where the next one goes
fac plan smart plating 2                  # takes 2 of each from the first, 10 m away, plans the rest
```

Built only part of a plan so far? Each step in `fac plan` is a part with
an id; log the part that runs, and plan the rest:

```sh
fac state built --part steel-beam                         # that step of the committed plan, and all that feeds it
fac plan heavy modular frame 1                            # the same goal: only the rest is planned
```

Log your milestone tier (`fac state tier 2`) and a plan names each
machine it needs above it, with the milestone that unlocks it. Recipes are
not checked against your tier yet, so a plan may use recipes you have not
unlocked; its power figure is an upper bound; and it extracts with Miner
Mk.1 rates.

## With an agent

- `.claude/skills/play/SKILL.md`: the skill a Claude Code agent uses to
  play along: your words to fac's state, plans, what to change, and a
  build list you can follow in game.
- `docs/agents.md`: the JSON contract for any agent driving fac.
- `ROADMAP.md`: the vision, the ladder of steps, and the quality rules.
