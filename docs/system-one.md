# Building factories with System One thinking

How fac, a player, an LLM, and a fast decision model work together on a
factory design: which part each one owns, what fac must give them, and
how the search shows itself in fac-view. It is a design note for work
from ROADMAP.md step 9 on (the transport line, scouting, chaining). Where
it describes something fac does not do yet, it says so. Read it before
adding a choice a player or agent makes, a search, or anything a model
answers.

## Two kinds of thinking

A factory design has two kinds of work in it.

- **What is certain.** What a plan needs, which nodes are in reach, what a
  line costs, whether a floor fits, which candidate beats which on every
  count. fac computes it exactly (Q1.1), the same answer every time, fast
  enough to run thousands of times a second. This is the code half, and
  it never moves out of fac.
- **What depends on the player.** Which of several good places they
  prefer, whether "near my base" means this place or that one, whether
  they would rather build a long line or long spurs, whether a sentence
  asks for a plan or a commit. No computation settles it, because the
  answer is in the player's head and their words.

Following TypeSafe's "How to build with TypeSafe" guide
(docs.typesafe.ai, concepts), the second kind is split in two again:

- **System One**: fast, narrow, typed judgments. A model such as Jev takes
  a small state and atomic questions (yes/no, pick one of a closed set,
  a score on ordered levels) and returns answers constrained to the
  options, each with a calibrated probability, in well under a second.
  It writes no text and runs no code.
- **System Two**: planning, explaining, writing, and asking the player.
  An LLM agent, or the player themself.

Code keeps control: it decides what to ask, combines the answers, and acts
on them only when the probability clears a threshold set by what a
mistake costs. An unsure answer goes to System Two or to the player.

## Rules

1. **fac computes; models choose.** A model never computes a rate, a
   length, a fit, or a dominance. It chooses among options fac has already
   measured, and fac checks whatever it chose. No float, no network, and no
   model call enters fac's core (Q1.1, Q4.1).
2. **Every open choice is a closed list.** A place, a line, a side, a
   byproduct's handling, a pass, a recipe, later the medium and which
   factory feeds which. fac gives each option a stable id and its exact
   features, so a player clicking, an agent typing, and a model picking all
   choose from the same list (copilot parity).
3. **Facts stay apart from preferences.** fac's answer to "where could it
   stand" is the candidates no other beats on every count (a Pareto
   front), with no weights in it. Picking one is a preference: an order of
   counts or weights, held as data in the design, set by the player, an
   agent, or a model's scores. The same front and the same preference
   always give the same pick.
4. **Decisions keep who made them.** A design file is a log of decisions.
   Each one may say who made it and how sure it was. It replays the same
   whoever answered; the note is for review and evaluation, not replay.
5. **Atomic questions, asked together.** A broad question ("is this a
   good place?") hides several judgments. Ask each on its own (near the
   base? short enough spurs? enough room?) and send them all in one
   request, even ones only some branches need; combine them in code.
6. **The state is small and pointable.** What a model sees is the compact,
   typed JSON fac already prints, never the whole log. Questions point
   into it by path (`candidates[2].spur_m`), so those paths are a
   contract: fields are added, never renamed or removed (Q2.2).
7. **Route on confidence.** Act on a confident answer, confirm a middle
   one with the player, and give a low one to System Two. What crosses into
   the player's game (a commit, a built line) is always confirmed, however
   confident the pick: a model being sure of what the player meant is not
   the player's go-ahead.
8. **The model stays outside fac.** Jev, or any model, is called from the
   play skill or a small adapter script that runs fac with `--json`. Sending
   the player's state or designs to an outside service needs their OK;
   candidate features alone carry far less than the log.

## The loop: propose, filter, rank, refine, pick

Every search fac runs for a design is the same five stages. Each stage is
code except the last, which is where a person or a model comes in.

| Stage | Who | What | For a place and line (`fac scout`) |
|---|---|---|---|
| Propose | fac | Cheap candidates, in a fixed order | Each node of a resource the plan mines, as a place; best first by an exact lower bound on cost |
| Filter | fac | Drop what cannot work | Lines that do not cover the supply |
| Rank | fac | Keep what nothing beats | The front on fit, line and spurs, stations, longest spur, nearness to the player's factories |
| Refine | fac | Try nearby variants of the front, checked in full | Places and lines off the nodes, then a full plan and floor for each |
| Pick | player, agent, or model | Choose by preference; ask when unsure | Questions over the front; the answer is logged as `place` and `toward` |

A lower bound on cost makes the proposals arrive best first: any node a
line collects lies no further from the place than the distance along the
line plus its spur, so a place costs at least its distance to the nearest
node of each resource it needs. That bound is exact, and a search
stopped early still holds good candidates.

## See the machine working

The search is something to watch, not a pause before the answer. That
asks two things of fac.

- **A search steps.** `start` it, then call `step` with a time budget; it
  returns events: a place being tried, a line being tried, a candidate
  joining the front, a candidate beaten and by which one, a stage done,
  done. The batch answer is the stepper run to the end, and a property
  test checks that the two agree. A search can be cancelled at any step.
- **Everyone sees the same events.** fac-view runs a few milliseconds of
  steps a frame and draws them by stage: places lighting up, lines
  sweeping out, candidates joining the front and fading when beaten, the
  pick in full. Moving the ghost cancels the search and starts a new one,
  so an uncommitted factory redesigns itself as it moves. An agent reads
  the same events as JSON lines from the command line and from the view's
  `dump`, and the same frames through `zig build shots` (read parity).

## Questions and answers

Each choice fac offers comes out in one shape, a question. The shape is
a sketch, as nothing prints it yet; the numbers are from scouting one
Heavy Modular Frame a minute:

```json
{
  "id": "place",
  "kind": "choice",
  "options": [
    { "id": "BP_ResourceNode115", "place": { "x": -166731, "y": -26566 }, "cost_m": 606.63, "stations": 3 },
    { "id": "<node id>", "place": { "x": -113216, "y": -44145 }, "cost_m": 623.98, "stations": 4 }
  ]
}
```

`kind` is one of the three a System One model answers: `noul` (yes/no),
`choice` (one of the options), or `score` (a level on an ordered scale).
The options are fac's, measured exactly; the question's wording, which
carries what the player said, is the caller's. An answer becomes the
design decision it names, with who made it and how sure:

```
place -113,216 / -44,145  # by jev p=0.82
```

An example turn, with the player saying "put the frames near my steel,
and I hate long belts":

1. The agent (System Two) runs `fac scout hmf 1 --json` and gets the front.
2. In one request it asks Jev, per candidate: is it near the steel
   factory (yes/no, using `nearest_factory_m` and the state's factories),
   and how far are its spurs from "short" (a score on `longest_spur_m`).
3. Code combines the answers: candidates near the steel with short spurs,
   then by fac's own order. Above 0.7 it proposes the top one; between
   0.3 and 0.7 it shows the player the top two and asks.
4. The player says yes; the agent logs `place` and `toward` in the design,
   and fac-view draws the line. Nothing is committed until the player asks.

## Testing

fac's goldens stay deterministic: they pin the candidates, the events,
and the questions, never a model's answer. The model layer is evaluated
on its own: a set of player requests, each with the candidate it should
pick, scored on accuracy and on whether its probabilities are honest
(confidence against accuracy), with thresholds tuned on that set and
not on a handful of cases.

## Where fac stands (2026-12-15)

- Done: exact lines and their costs (`src/plan/transport.zig`), `--toward
  best`, a factory keeping its line in the state, the design's `toward`,
  and fac-view drawing fac's line.
- `fac scout`, the front of places with typed features and what binds
  (`src/plan/scout.zig`), as a stepper: places in order of an exact lower
  bound on cost, `--events` for each step, and the batch call the same
  search run to the end.
- fac-view plays a design's `scout` back on the map (`src/view/scout_scene.zig`);
  `pick <n>` logs the candidate's place and line, with a `# pick` comment
  saying what was picked (provenance, by hand for now).
- Not built: the question shape, preferences as data, the refine stage,
  and a model's answer with its probability in the design file. Chaining factories (C to B to A) adds
  one more kind of question, which factory a line ends at, and fits the
  same loop.
