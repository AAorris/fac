---
name: verify
description: >-
  fac's verification bar: how to prove a change to fac is correct before
  calling it done, which tests each kind of change must add, and how to report
  the result. Use before saying any fac work is done, ready, or working; after
  changing Zig code, docs.json, the docs processor, CLI output, or golden
  files; when a test, golden case, or benchmark fails; and when asked to
  verify, check, test, or benchmark fac.
---

# Verifying fac

fac's quality rules are the Q rules in `ROADMAP.md`. This skill says how to
check them. Work is done only when every step below that applies has passed
and you have said what you could not check (Q7.1).

## 1. Run the gate

```sh
zig build verify
```

It runs, in one command:

| Part | What it proves |
|---|---|
| `zig fmt --check` | `build.zig`, `src/`, `tests/`, `bench/` are formatted. Fix with `zig fmt src build.zig tests bench`. |
| build | `zig-out/bin/fac` and `zig-out/bin/fac-docs` compile, and the docs processor ran on `docs.json`. |
| `zig build test` | Unit tests, property tests, and the real-dataset invariants in `src/dataset_test.zig`. |
| `zig build e2e` | The built `fac` reproduces every transcript in `tests/e2e/golden/` byte for byte; and, run by a shell (cmd or sh), it appends to a log it shares and reads stdin from where the shell left it. |

It must exit 0. If Zig is missing, it is installed with
`winget install --id zig.zig --version 0.17.1 --exact` (ask first: it is a
download). Use exactly 0.17.1, the version in `build.zig.zon`.

## 2. Run the binary on the changed path

Tests do not replace running the product. Run the freshly built
`./zig-out/bin/fac` (never a `fac` from PATH) on the command your change
affects, and read the output as a user would: are the numbers right against
the game, is the text clear, is stderr empty on success? Quote the command and
the relevant output in your report.

## 3. Benchmark when speed could change

```sh
zig build bench
```

Run it when a change touches decoding, the docs processor, the dataset,
startup, CLI dispatch, or building the catalog, and at every checkpoint. It
builds ReleaseSafe whatever `-Doptimize` says, times each case 15 times after
2 warmups, and fails when a median exceeds `bench/budgets.zon`. A case over
budget is measured again, up to 3 attempts, since a shared machine slows
for moments; the table says when it took more than one.

- Faster now? Tighten the budget to about 30% over the new median and update
  the comment with the date and numbers.
- Slower and over budget? Fix the regression. Loosen a budget only with the
  measurement that justifies it written into its comment (Q3.2), and say so in
  your report.

## 4. Add the tests the change needs

| Change | Must land with |
|---|---|
| A bug fix | A test that fails before the fix (Q5.1). Run it before fixing to see it fail. |
| Arithmetic, a solver, any algebra | Property tests of its laws with a fixed seed and thousands of cases, like `src/core/rational.zig` (Q5.2). |
| A decoder of outside bytes | A property test over random bytes and over mutated real input, like `src/docs/docs.zig`. Errors return with a `Diagnostic`, never a panic (Q1.2). |
| What fac reads from docs.json or mapdata.json | The decoder change with its fixture tests; then `zig build ir`, a read of the `src/data/fac.zon` diff, and `zig build ir-check`. And an invariant in `src/dataset_test.zig` that checks it across the whole real data (Q1.3), including where the two sources meet, as every map node needing an extractor that stands on it does. |
| A command, flag, JSON field, or error | A row in `specs` in `src/cli/cli.zig`, its help line, and a golden case in `tests/e2e/cases.zon` for success and each failure (Q2.3). Text and JSON render the same snapshot (Q2.2). `docs/agents.md` updated, with output taken from the built fac. Each new case listed under its feature in `docs/features.md`. |
| A new feature | Its section in `docs/features.md`: what it gives the player, a short "Play it" block quoted from a golden case, and its `Cases:` line. |
| A hot path | A benchmark case in `bench/bench.zig` with a budget. |

Property tests use `std.Random.DefaultPrng` with a literal seed, so a failure
reproduces exactly. Never skip, delete, or loosen a test to get to green
(Q5.3).

## 5. Golden files

A golden transcript records one run: arguments, exit code, stdout, stderr.
When output changes on purpose:

```sh
zig build e2e -Dupdate-golden
git diff -- tests/e2e/golden
```

Read every changed line of that diff. Each must be a change you intended and
can explain; anything else is a bug the golden test just caught. A new case
needs a new entry in `cases.zon`; the runner fails on a case with no golden
file and on a golden file with no case. It also fails when a line that
`README.md`, `.claude/skills/play/SKILL.md`, or `docs/features.md` quotes
under `<!-- golden: <case> -->` is no longer in that case's golden file:
update the quote, and any prose that restates its numbers, with the
golden. And it fails when a case is not listed, exactly once, on a
`Cases:` line of `docs/features.md`: add it under the feature it tests. Remember Q2.2: a JSON field may be
added, but never renamed or removed.

## 6. Report

End with a short report:

- Commands run and their result (`zig build verify` passed: N unit tests, N e2e cases).
- The `fac` invocations you ran by hand, with the output that matters.
- Benchmark table, if it ran, and any budget you changed.
- What you could not verify, and why.

## Gotchas

- `zig build verify` does not read `bootstrap/`: fac builds from the
  committed IR. When a change touches a decoder, the IR generator, or the
  originals, also run `zig build ir-check` (it needs the local `bootstrap/`
  files), and say so in the report if they were not available.
- docs.json is UTF-16 LE with a byte order mark. Python reads it with
  `open(path, 'rb').read().decode('utf-16')`. Run Python with `-I`.
- Counts in `src/dataset_test.zig` are pinned to the current
  `bootstrap/docs.json` and to `bootstrap/mapdata.json`'s `version`. After
  replacing either, expect them to fail; update them only after reading what
  changed in the game or on the map.
- `bootstrap/` holds the originals, local and gitignored; never commit
  them. Replace one only with the new file unchanged, regenerate the IR, and
  commit the IR with the updated pins and golden files (CLAUDE.md, Data).
- In this environment, backslash escapes inside shell heredocs can be
  rewritten before Python sees them. Edit Zig sources with the Edit tool, not
  with scripted string replacement that contains `\n`.
