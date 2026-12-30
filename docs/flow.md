# The flow in detail

The [README](../README.md) has the five steps. The maintainer is the person
running the flow; agents never take that role.

## Roles

| Role | Who | Does | Never |
|---|---|---|---|
| Maintainer | a person | writes issues, types the commands, tries the draft, merges | — |
| Coordinator | main Claude session | asks questions, runs builder and reviewer, commits, opens the PR | merges, approves |
| `builder` | subagent, fresh context | one slice or the interaction tests, then a short summary | commits, edits a failing rule test |
| `reviewer` | subagent, read-only | checks work against the issue, code and skills; returns `Verdict:` and `Checked:` lines | edits files |

Builder prompts carry the issue text, the last summary and the maintainer's
notes, not the coordinator's reading of them. Review findings are passed on
unchanged. Two "fix first" rounds, then stop and ask.

Only the maintainer can type `start feature`, `start fix`, `approve spec`,
`approve draft` and `stop flow`. They work because the hook reads them on
`UserPromptSubmit`, which only a person's message fires.

## Limits

Short reports keep the maintainer's reading small. Code, inline code and
file paths don't count towards word limits.

| What | Limit |
|---|---|
| Blocking questions before the draft | 3, interaction first |
| Acceptance criteria per issue | At most 10: the reviewer refuses an 11th and asks the maintainer which part comes first. More than 5 is over the size budget (next row): simplify the issue, or split off a part that can ship alone as its own issue |
| Size budget per PR | About 400 changed lines of app and test code, or 5 acceptance criteria (row above), whichever comes first |
| Builder's report | 150 words, at most five "Done" bullets |
| Reviewer's report | 200 words, at most five findings, a three-line reply to the builder |
| Other agent summaries | 200 words |
| A message to the maintainer | 100 words: what's blocked or decided, then numbered one-line questions, each with a recommendation |
| "Fix first" rounds | 2, then stop and ask |

Going over the size budget blocks nothing. The coordinator simplifies until
the change fits, or splits the extra part into a new issue, and tells the
maintainer which it chose.

## When the maintainer is called in

Otherwise agents state their recommendation and carry on. They stop and ask
the maintainer when:

- the issue conflicts with an ADR, or there's a real design choice;
- a block names no way forward, including a failed hook or protected files
  that differ from `main`;
- the reviewer returns `needs the maintainer`: more than 10 criteria, an
  interaction that doesn't say what the user sees during it, a block the
  builder worked around, or a decision or gap the issue doesn't settle;
- two "fix first" rounds haven't reached "ready";
- a review finding offers a choice, such as whether a constraint becomes a
  criterion or is cut;
- a builder proposes a change to a skill or rule.

The maintainer also acts at fixed points: `start feature` or `start fix`,
`approve spec` when a migration or ADR changes, trying the draft and typing
`approve draft`, triaging `ai-agent` issues, and merging.

## Agents propose rule changes; they never make them

Skills, rules, `CLAUDE.md` and the hooks belong to the maintainer, and the
hooks make them unwritable for agents. When a builder finds a rule that
contradicts itself or the issue, it raises it with the exact change it
proposes. The reviewer passes it to the maintainer. The PR description
lists proposed skill changes, and the maintainer decides. That way lessons
from each feature end up in the skills without an agent rewriting its own
instructions.
