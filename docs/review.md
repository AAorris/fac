# Reviewing a change to fac

For anyone reviewing fac, a person or an agent running code review: where
to look first, and what most needs care. It adds to the quality rules
(`ROADMAP.md`, Q1 to Q7) and the verify skill
(`.claude/skills/verify/SKILL.md`), which the author has already run.

## Review the right tree

Name the repository you review by its full path, and the range by its
commits (`git diff <base>..<head>`). A review started with no target may
read another checkout on the same machine, as happened twice on the
night of Dec 10: one review read another worker's clone, and another
could not find the repository at all.

## Start from the golden diffs

What fac prints is its contract, and every case's transcript is in
`tests/e2e/golden/`. Start there, because a changed transcript is a
change a player or an agent will see:

```sh
git diff --stat <base>..<head> -- tests/e2e/golden tests/e2e/cases.zon
git diff <base>..<head> -- tests/e2e/golden
```

- Read every changed golden line as a player would. Each must follow from
  what the commit says it does; a change the commit does not explain is a
  finding, however small (a reordered list, a rounded number, a new
  blank line).
- A JSON field may be added, never renamed or removed (Q2.2). Text and
  JSON must say the same thing (Q2.2).
- A new command, flag, error, or behavior needs a case for success and for
  each failure (Q2.3), and the case goes under its feature in
  `docs/features.md`.
- Look for cases that should have changed and did not. A change to
  matching, rounding, or the plan that leaves every golden untouched is
  either untested or not doing what it says.

Then play the features the change touches, from `docs/features.md`,
with the built `./zig-out/bin/fac`.

## Take care with "user friendly" and fuzzy behavior

Anything that guesses what someone meant is where fac's worst bugs have
come from. On Dec 10, `fac state unlock rotor` logged Alternate: Steel
Rotor, because a fallback matched words inside recipe keys; it passed its
own piece's review and was caught only in a review of everything together.
When a change touches any of these, test it hard:

| Behavior | Where | What to try |
|---|---|---|
| Loose names, initials, and did-you-mean | `catalog.find` in `src/catalog/catalog.zig` | A name that matched before still matches the same thing. Initials apply only when no name matches. Short or common queries ("sp", "rotor", "plate", "fuel") report ambiguity instead of picking one. |
| Unlocking alternates | `findAlternate` in `src/cli/cli.zig` | Every standard recipe is refused, including those whose name sits inside an alternate's key. Two alternates with one name are ambiguous. |
| Unknown commands and flags | `src/cli/cli.zig` | A near miss is suggested and never run. |
| Rates and `max` | `state.parseRate` | `0`, `1/0`, negatives, huge values, `MAX`, many decimal places. |
| Map positions and meters | `src/core/map_point.zig` | Commas, signs, spaces around the slash, a comma after a decimal point. |
| Part ids for `state built --part` | `src/plan/plan.zig` | Two items whose names read the same, and the id of a part already built. |
| Flags placed anywhere | `src/cli/cli.zig` | `--json` before the command, among a query's words, and repeated. |

For each, ask three questions:

1. Can a query that worked before now mean something else? Sweep the
   whole data in a test (every item, recipe, or machine name, on the real
   IR in `src/dataset_test.zig`), not only a small fixture.
2. Can two answers fit, and if so, does fac say so rather than pick one?
3. Is the guess shown to the user before anything is logged or planned
   with it? A wrong guess written to `fac.state` changes every later plan.

## Where pieces meet

Review a change together with what it touches: state and plan, plan and
suggestions, the JSON failure contract, help against `docs/agents.md`,
and the README and play skill against their golden quotes. Reviewing
each piece alone missed two serious bugs on Dec 10.

## Report

Say which tree and range you reviewed, each finding with the case or
command that shows it, and what you did not check.
