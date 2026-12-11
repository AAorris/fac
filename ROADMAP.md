# fac: vision, quality bar, and roadmap

## Vision

fac is a fast, exact, deterministic command-line planner for Satisfactory
factories. It reads the game's own data (`docs.json`, the game's
`CommunityResources/Docs/en-US.json`, copied into the gitignored
`bootstrap/` folder) and answers questions about it,
from "what is Iron Plate" up to "what is a good factory for 10 Fused Modular
Frames per minute under these constraints".

There is no single optimal factory. A factory is a set of choices (recipes,
machines, clock speeds, boosts, node purities, logistics), each with costs
(raw resources, power, buildings, space, belt throughput), under local
constraints (one machine, one belt) and global ones (map resources, power
grid). fac's job is to make each of those choices an explicit, typed, tested
primitive, then compose them, so that every higher-level answer is built from
lower-level answers that are already trusted.

The whole dataset fits in memory, so fac never pages, caches to disk, or
talks to a network. Its speed comes from doing little work, in one process,
on compact data.

## The ladder

Each level uses only the levels below it and lands with its own tests. A
level is done when its contract is typed, its CLI surface (if any) has golden
end-to-end tests, and its properties are tested.

| Level | Primitive | Status |
|---|---|---|
| L0 | **Data ingest.** The docs processor turns `bootstrap/docs.json` into the dataset fac embeds. | Step 1 (no-op pass-through) done |
| L1 | **Primitives.** Items, raw resources, recipes, machines, and their per-minute rates; the map's resource nodes and wells by purity, and what each extractor yields from them. Described by `fac`. | Step 1 done; map data done |
| L2 | **Relations.** The recipe graph: producers and consumers of each item, reachability from raw resources, tiers, loops. | Next |
| L3 | **One chain.** A target rate with one fixed recipe per item gives machine counts, raw inputs, power, and byproducts, exactly. | |
| L4 | **Best mix.** An exact rational linear program over all recipes, with objectives (raw use, power, machine count) and constraints (resource caps, banned or locked recipes). | |
| L5 | **Modifiers.** Clock speed and its power curve, production boost (Somersloops), node purity, miner tier. | |
| L6 | **Decomposition.** Subfactories, belt and pipe limits, whole machine counts, manifolds, local against global constraints. | |
| L7 | **Arrangement.** Spatial layout. Research, not yet scoped. | |

L0 has its own steps. Step 1 makes the pipeline real with an identity
transform, so the build graph, the embedding, and the tests exist before any
transform does. Step 2 moves decoding out of fac's startup: the processor
emits a compact UTF-8 dataset, and fac's cold start drops from parsing 10 MB
of UTF-16 JSON to reading a few hundred KB. The benchmark in `bench/` is the
measure that decides when step 2 is due.

### Known gaps in the data, found at CP1

These are true of docs.json as fac reads it today. Each must be handled
before the level named.

- **Resource Well Extractor draws 0 MW** in docs.json. Its power comes from
  the Resource Well Pressurizer (`FGBuildableFrackingActivator`), which fac
  does not read yet. Needed for L3 power totals.
- **Power plants are not modeled.** Uranium Waste and Plutonium Waste are
  recipe inputs that only power plants make (`src/dataset_test.zig` pins
  this). Generators and fuels belong with L5.
- **Alternates are marked two inconsistent ways** in docs.json (key prefix
  and display name). fac counts either (`isAlternate` in `src/docs/docs.zig`).
  Which alternates a player has unlocked is a later input, not data.

And of mapdata.json, found when fac learned the map:

- **Purity multipliers are not in either file.** fac owns the game's rule,
  impure ×½, normal ×1, pure ×2, in one place (`Purity.multiplier` in
  `src/catalog/catalog.zig`).
- **Map limits are at 100% clock, without belts or pipes.** Overclocking and
  the conveyor and pipe throughput that caps a fast miner belong with L5 and
  L6; until then "map maximum" is the 100% figure.
- **A well needs a pressurizer per core** to run any of its satellites. fac
  counts wells (17) but not their power. Needed with the 0 MW gap above.
- **Geysers are skipped.** They sit among the wells with no resource and
  belong to geothermal power, with L5.
- **The `obstructed` flag is ignored.** Every node that has it says false;
  fac counts every node as usable.

## Quality bar

These rules hold for every change. Cite their IDs in plans and reviews.
`.claude/skills/verify/SKILL.md` says how to check each one.

### Q1 Correctness

- **Q1.1** Every amount, rate, duration, and power figure is an exact
  `Rational` (`src/core/rational.zig`). No floating point in the model or in
  any computation. Text and JSON print decimals rounded to 6 places, exact
  when the value terminates.
- **Q1.2** Outside bytes never crash or hang fac. `docs.json`, command-line
  arguments, and any future input file are decoded with bounds and return
  errors with context. Every decoder of outside bytes has a property test that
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

- **Q4.1** Dependencies point one way: `core` ← `catalog` ← `docs` and
  `mapdata` ← `cli` ← `main.zig`. `catalog` never parses bytes; decoders
  never print and never import each other; `cli` never reads either file's
  format.
- **Q4.2** `src/main.zig` only wires. Feature logic lives in the module that
  owns it.
- **Q4.3** The docs processor (`src/docs_processor/`) imports only `std`. It
  runs at build time, so fac never depends on it at run time.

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

- **CP1** (this one): repository, verification, L0 step 1, L1 step 1.
- **CP2**: L0 step 2, L2, L3. fac answers "what does 60 Iron Plate per minute
  take" exactly.
- **CP3**: L4 and L5. fac finds the best mix under constraints.
- **CP4**: L6.
