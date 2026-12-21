# fac

fac is a fast, exact command-line planner for Satisfactory factories, written
in Zig. It compiles the game's data and the map's resource nodes in, and
builds up, step by step, from items and recipes to whole factory designs.

`ROADMAP.md` holds the vision, the ladder of steps (0 to 9), the
checkpoints, and the quality rules (Q1 to Q7). Read it before planning work,
and cite Q rule IDs in plans and reports.

## Roles

The agent owns fac: it sets direction, quality, and verification, and leads
the work up the ladder. The stakeholder reviews at each checkpoint in
`ROADMAP.md`, asks questions, and makes recommendations. Stop at a checkpoint
with a summary and the decisions that need input; between checkpoints, decide.

## Before you call anything done

Use the `verify` skill (`.claude/skills/verify/SKILL.md`). In short: `zig build
verify` passes, you ran `./zig-out/bin/fac` on the changed path, you ran `zig
build bench` if speed could change, you added the tests the skill's table
asks for, and you said what you could not check. A change to a command,
flag, JSON field, or failure also updates `docs/agents.md`, with output
taken from the built fac.

Every golden case is listed under the feature it tests in
`docs/features.md`, the feature map; `zig build e2e` fails on a case that
is not on it. A new feature adds its section there, with a short way to
play it. A lead plays the features a worker touched, together on main,
before wrapping up with that worker (the map's gate).

To review a change, read `docs/review.md` first: name the tree you review,
start from the golden diffs, and test anything that guesses what someone
meant (loose names, initials, did-you-mean, unlock) with care.

GitHub Actions runs `zig build verify` on Linux and Windows for every push
to main and every pull request (`.github/workflows/verify.yml`), then the
bench and chaos: a case over budget there is a warning, since shared runners are
noisy, but a bench that fails to build or crashes fails the run. Its `view`
job builds fac-view on both systems and runs `zig build test` in `view/`;
on Linux it also plays every `view/scripts/*.txt` under Xvfb (`zig build
shots`), so a viewer that doesn't compile or a script that fails stops the
run. The shots are the run's artifact for a week.

## Toolchain

Zig 0.17.1 exactly (`build.zig.zon`), installed on Windows with winget. Zig
0.17 changed many std APIs; when unsure, read the installed std source rather
than recalling older versions.

```sh
zig build                       # zig-out/bin/fac
zig build test                  # unit, property, and real-data tests
zig build e2e                   # built fac against tests/e2e/golden
zig build e2e -Dupdate-golden   # rewrite golden files, then read the diff
zig build verify                # fmt check + build + test + e2e: the gate
zig build bench                 # ReleaseSafe timings against bench/budgets.zon
zig build chaos                 # fac-view's frame, no window, as factories are committed
zig build chaos -- --sizes 0,50,200 --csv frames.csv   # sizes, per-frame CSV
zig build run -- recipe iron plate
zig build dist-linux            # zig-out/dist/fac-linux-x86_64: static, stripped
zig build ir                    # regenerate src/data/fac.zon from bootstrap/
zig build ir-check              # fail if src/data/fac.zon is stale (needs bootstrap/)
```

fac-view builds in `view/`, its own package, so fac's build fetches nothing
and needs no graphics libraries:

```sh
cd view && zig build            # view/zig-out/bin/fac-view, and fac beside it
cd view && zig build shots      # run view/scripts/*.txt; PNGs in view/zig-out/shots
cd view && zig build test       # the terrain lines up with the map's nodes
```

## Layout

| Path | Owns | May import |
|---|---|---|
| `src/core/rational.zig` | Exact rational arithmetic; every quantity in fac | `std` |
| `src/core/json_reader.zig` | The streaming JSON reader every decoder uses | `std` |
| `src/core/handling.zig` | A byproduct's picks: recycle, export, store, sink, as words joined by `+` | `std` |
| `src/core/map_point.zig` | Map positions and meters as the player types and reads them (`-249,899 / -190,381`) | `std`, `core` |
| `src/catalog/` | The typed model: items, recipes, machines, lookup, the `Dataset`; and in `map.zig`, the map's nodes, wells, purities, positions, and capacities | `std`, `core` |
| `src/docs/` | Decoding docs.json (UTF-16, JSON, Unreal property text) into a catalog | `std`, `core`, `catalog` |
| `src/mapdata/` | Decoding mapdata.json's resource nodes and well satellites into a map | `std`, `core`, `catalog` |
| `src/resolve/` | Recipe roles, the default recipe rule, and the unconstrained resolver (ROADMAP.md step 3) | `std`, `core`, `catalog` |
| `src/state/` | The player's state as an event log: events, the pure `replay`, and the log's text format (ROADMAP.md step 5) | `std`, `core`, `catalog` |
| `src/space/` | Where machines stand and the room they take: placements (a point and a quarter turn), boxes from `machine_sizes`, overlaps, bounds, foundations, row pitch, and floor height, in whole centimeters (ROADMAP.md step 9) | `std`, `core`, `catalog` |
| `src/plan/` | The plan: whole machines, power, extraction on nodes in reach, belts and pipes, the state's limits, and what each surplus takes to sink, on top of the resolver (ROADMAP.md step 6); and its floor plan (`floor_plan.zig`, step 9) | `std`, `core`, `catalog`, `resolve`, `state`, `space`, `floor` |
| `src/floor/` | Floor plans of any graph of blocks with ports, like a circuit: columns, order to cut crossings, a track a belt, loops against the flow, belts straightened to fewer turns and blocks nudged to line them up (`straighten.zig`), rows and columns only belts cross taken out (`compact.zig`), sides turned (ROADMAP.md step 9) | `std` |
| `src/cli/` | Arguments, commands, snapshots, text and JSON output (`json.zig`: every number with its exact `_fraction`); reading and appending the state log; running sessions and `--ui` | all of the above |
| `src/view/` | fac-view's state and behaviour with no window: commands, the orbit camera and picking, the map scene, a floor read from `layout floor --json`, the JSON dump, and the PNG writer; the drawing calls a frame makes (`draw.zig`, on any `gl`: sokol_gl in the window, a recorder without one), and chaos's pieces, a seeded world of many factories and a camera flying over it (`chaos.zig`), which `bench/chaos.zig` times frame by frame through a session. Asks the dataset for facts and a runner it is handed (`view.Fac`) for fac's answers | `std`, `core`, `catalog`, `space` |
| `src/session/` | `fac map` and `fac design`: a REPL over a view and a design file (an event log of decisions), its answers, recording, commit, the watch on the state log and design file, and its work run on a thread of its own for a window (`background.zig`) | `std`, `core`, `catalog`, `view` |
| `src/fac.zig` | Library front door | |
| `src/main.zig` | Wiring only: process, streams, exit code | `fac`, `dataset`, `console` |
| `src/console/` | The Windows console's code page, set to UTF-8 for a run and put back after | `std` |
| `src/ir/` | `fac-ir`, which compiles bootstrap/ into the IR | `fac` |
| `src/data/fac.zon` | The IR: a `catalog.Dataset` as ZON. Generated; read its diffs, never edit it | |
| `src/data/dataset.zig` | The `dataset` module: the IR imported at compile time | `fac` |
| `src/dataset_test.zig` | Invariants of the real data, run on the IR | `fac`, `dataset` |
| `tests/e2e/` | Golden-transcript runner, cases, and golden files. Each case runs in a fresh directory, with optional `files` and `setup` commands | `std` |
| `bench/` | Benchmark and budgets; `chaos.zig`, fac-view's frame as a world grows, and its budgets | `fac`, `dataset` |
| `view/` | fac-view's window, its own package (depends on fac by path and on sokol): sokol draws the session `src/session/` holds, turns input into its commands, and reads typed lines from stdin; `scripts/` holds the checks `zig build shots` runs | `fac`, `dataset`, sokol |

`docs/agents.md` is the guide for an AI agent that drives fac: the JSON
contract, failures, and a worked example. `docs/features.md` is the feature
map: every feature, how to play it, and its cases. `docs/review.md` is
how to review a change. `docs/system-one.md` is how fac, the player, an
LLM, and a fast decision model share a design: fac computes, models
choose from closed lists, and a search shows itself as it runs. `.claude/skills/play/SKILL.md` is
the skill an agent uses to play along with the player: their words to state
events, plans, the next step, and a build list. `README.md`, that skill,
and `docs/features.md` quote fac's output in blocks marked `<!-- golden:
<case> -->`; `zig build e2e` fails when a quoted line is not in that case's
golden file, so update the quote with the golden. A quote's last `$ fac
...` line is the case's own command; `$` lines before it may be its setup
commands.

Dependencies point one way (Q4.1). A new module gets its own folder and is
reached only through its front door.

## Data

fac's data is the IR, `src/data/fac.zon`: only the facts fac uses (items,
recipes, machines; each map node's resource, purity, position, and well;
the schematics that unlock recipes and machines, with their kind, tier, and
requirements; belt and pipe tiers with their rates), written as ZON and
committed. fac imports it at compile time, so building and
running fac needs nothing else, and the binary carries constant data with no
decoding at startup.

The IR is generated from originals that stay local, in the gitignored
`bootstrap/` folder:

| File | Source |
|---|---|
| `bootstrap/docs.json` | The game's `CommunityResources/Docs/en-US.json`, unchanged (UTF-16 LE with a byte order mark). On this machine: `C:\Program Files (x86)\Steam\steamapps\common\Satisfactory\CommunityResources\Docs\en-US.json` |
| `bootstrap/mapdata.json` | Resource node map data from satisfactory-calculator.com, UTF-8 |

To take up a game update or a newer map: copy the new original into
`bootstrap/` unchanged, run `zig build ir`, and read the diff of
`src/data/fac.zon`: it is the change in the game or on the map. Then run `zig
build verify` and read every failure in `src/dataset_test.zig` and the golden
diffs before updating them; counts there are pinned to the game data and to
the map's `version`. Commit the IR, the pins, and the golden changes together.
The IR refers to items and machines by index, so an added item shifts later
indexes and makes that diff noisy; purity, position, and rate changes diff
cleanly. With `bootstrap/` present, `zig build ir-check` proves the committed
IR is what the originals give.

## Zig conventions

- Allocators are explicit. A CLI run uses one arena, freed at exit; library
  functions say who owns what they return.
- No floating point in the model or any computation: use `Rational` (Q1.1).
  Benchmarks may use floats for timings, and fac-view for pixels (its
  camera and drawing); a picked map point is rounded to the centimeter once.
- Outside data gets errors, never `unreachable` or a panic. `unreachable` and
  `catch unreachable` guard only invariants the program itself owns.
- A `catch {}` says why in a comment.
- Local names may not shadow declarations in scope, so command methods are
  named `listItems`, `showRecipe`, and so on.
- Unit tests live in the file they test. `src/fac.zig` lists every file with
  tests.
- `zig fmt` formats everything; no emojis in code, output, or docs.
