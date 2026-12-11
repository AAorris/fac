# fac

fac is a fast, exact command-line planner for Satisfactory factories, written
in Zig. It reads the game's data from `docs.json` and builds up, level by
level, from items and recipes to whole factory designs.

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
asks for, and you said what you could not check.

## Toolchain

Zig 0.17.1 exactly (`build.zig.zon`), installed on Windows with winget. Zig
0.17 changed many std APIs; when unsure, read the installed std source rather
than recalling older versions.

```sh
zig build                       # zig-out/bin/fac and fac-docs
zig build test                  # unit, property, and real-dataset tests
zig build e2e                   # built fac against tests/e2e/golden
zig build e2e -Dupdate-golden   # rewrite golden files, then read the diff
zig build verify                # fmt check + build + test + e2e: the gate
zig build bench                 # ReleaseSafe timings against bench/budgets.zon
zig build run -- recipe iron plate
zig build dist-linux            # zig-out/dist/fac-linux-x86_64: static, stripped
```

## Layout

| Path | Owns | May import |
|---|---|---|
| `src/core/rational.zig` | Exact rational arithmetic; every quantity in fac | `std` |
| `src/core/json_reader.zig` | The streaming JSON reader every decoder uses | `std` |
| `src/catalog/` | The typed model: items, recipes, machines, lookup; and in `map.zig`, the map's nodes, wells, purities, and capacities | `std`, `core` |
| `src/docs/` | Decoding docs.json (UTF-16, JSON, Unreal property text) into a catalog | `std`, `core`, `catalog` |
| `src/mapdata/` | Decoding mapdata.json's resource nodes and well satellites into a map | `std`, `core`, `catalog` |
| `src/cli/` | Arguments, commands, snapshots, text and JSON output | all of the above |
| `src/fac.zig` | Library front door and the embedded dataset | |
| `src/main.zig` | Wiring only: process, streams, exit code | `fac` |
| `src/docs_processor/` | `fac-docs`, the build-time transform from docs.json to the dataset | `std` only |
| `src/dataset_test.zig` | Invariants of the real dataset | `fac` |
| `tests/e2e/` | Golden-transcript runner, cases, and golden files | `std` |
| `bench/` | Benchmark and budgets | `fac` |

Dependencies point one way (Q4.1). A new module gets its own folder and is
reached only through its front door.

## Data

Outside data lives in `bootstrap/`, which is gitignored: copy it in, never
commit it.

| File | Source | Used by |
|---|---|---|
| `bootstrap/docs.json` | The game's `CommunityResources/Docs/en-US.json`, unchanged (UTF-16 LE with a byte order mark). On this machine: `C:\Program Files (x86)\Steam\steamapps\common\Satisfactory\CommunityResources\Docs\en-US.json` | The build: `fac-docs` turns it into the dataset fac embeds |
| `bootstrap/mapdata.json` | Resource node map data from satisfactory-calculator.com, UTF-8 | The build embeds it as is; `fac resources`, `fac resource`, and `fac nodes` decode it for node positions, counts by purity, and map limits |

The build needs both files; in a fresh checkout it fails with
`file_open FileNotFound ...\bootstrap\<file>` until they are copied in.
Because fac embeds them, the built `fac` needs no files at run time. To
update either: copy the new file in, run `zig build verify`, and read every
failure in `src/dataset_test.zig` and the golden diffs before updating them.
Counts there are pinned to docs.json's game data and to mapdata.json's
`version`.

## Zig conventions

- Allocators are explicit. A CLI run uses one arena, freed at exit; library
  functions say who owns what they return.
- No floating point in the model or any computation: use `Rational` (Q1.1).
  Benchmarks may use floats for timings.
- Outside data gets errors, never `unreachable` or a panic. `unreachable` and
  `catch unreachable` guard only invariants the program itself owns.
- A `catch {}` says why in a comment.
- Local names may not shadow declarations in scope, so command methods are
  named `listItems`, `showRecipe`, and so on.
- Unit tests live in the file they test. `src/fac.zig` lists every file with
  tests.
- `zig fmt` formats everything; no emojis in code, output, or docs.
