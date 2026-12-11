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
