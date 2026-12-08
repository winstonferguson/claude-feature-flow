# Feature flow for Claude Code

Left alone, coding agents write PRs too big to review. With this flow, PRs
went from 1,000+ lines to a few hundred, and I ship more.

**What it is:** a `.claude/` setup you copy into a Rails app. A person
writes a GitHub issue and types a few commands. A coordinator session, a
`builder` agent and a read-only `reviewer` agent take it to a draft PR in
small, reviewed slices. A Ruby hook refuses anything off the flow, from
editing before a flow starts to merging. It comes from a production Rails
app, with the product details removed.

**Try it:**

- **Read a run (2 minutes):** [an example issue](examples/issue.md), then
  [the hook's real replies while it is built](examples/hook-run.md).
- **Run the hook yourself** (Ruby 3.2+ and git, no gems to install). Clone this repo,
  then from its root:

  ```bash
  ruby examples/hook_run.rb
  ```

  ```bash
  ruby .claude/hooks/flow_gate_test.rb
  ```

- **Use it in your app:** [seven steps](#use-it-in-your-rails-app).

## The flow

**Issue → draft PR → `approve draft` → interaction tests → full-diff review → ready**

1. **Issue.** The maintainer writes the GitHub issue to the `spec-writing`
   skill: acceptance criteria, out of scope, open questions. The issue is the
   spec. They type `start feature #<issue>`. The coordinator asks at most
   three blocking questions and writes the answers back into the issue.
2. **Draft PR.** The builder works in small slices. Each slice starts with
   rule tests written from the criteria (model and controller tests that
   fail first), then the code that passes them. The reviewer checks each
   slice; on "ready" the coordinator commits and pushes. A draft PR opens
   after the first slice.
3. **Try it.** The maintainer uses the running feature. Feedback changes the
   issue first, then the code, until they type `approve draft`.
4. **Interaction tests.** Browser tests are written only now, for what was
   approved. Each one is proven by breaking what it guards.
5. **Full-diff review, then ready.** The reviewer checks the whole PR. Only
   a "ready" verdict on the pushed commit lets the PR leave draft. The
   maintainer merges.

Why this order: most of what's wrong with a feature shows the moment
someone uses it. The slow, brittle UI tests wait until the page is right.

Fixes are shorter: `start fix <name>`, then a failing test that reproduces
the bug, the fix, and the PR.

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
`approve draft`, triaging `ai-agent` issues, and merging. If
`SLACK_WEBHOOK_URL` is set, the Stop hook posts to Slack whenever Claude is
waiting for a reply.

## What the hooks enforce

`.claude/hooks/flow_gate.rb` is the gate. `.claude/settings.json` runs it on
each hook event through `flow_hook.sh`, which first checks the protected
files. It runs in cloud sessions (Claude Code on the web) and keeps
per-branch state in a git-ignored ledger.

Locally it only checks where a commit lands. Claude Code sets
`CLAUDE_CODE_REMOTE=true` only in cloud sessions; without it, the hook
refuses commits on a protected branch and, after `start feature` or
`start fix`, keeps the session's commits on the branch of its first commit,
which mustn't already have a PR. Local sessions can share a folder, and one
can switch the branch under another between the check and the commit, so
give each local session its own git worktree. Nothing else is checked
locally: no status line, no ledger, no protected-files check. `CLAUDE.md`,
the skills and the agents still guide Claude, and the `bin/rails db:*`
commands that wipe data still ask first.

In cloud sessions, `sync_main.sh` merges the latest `main` into the
session's branch when it can do so cleanly, and `cloud_services.sh` starts
Postgres and prepares the databases, since the cloud cache keeps files but
not running services.

- **No changes without a flow.** File writes are refused until the
  maintainer starts a flow on the branch. Writes outside the repo are
  refused, except to the session's scratchpad.
- **Protected paths.** Agents can never write `.claude/`, `CLAUDE.md`,
  `.github/`, `.env*` or credentials. Every file, shell, agent and GitHub
  tool call is blocked while `.claude/` (ledgers aside), `.github/` or
  `CLAUDE.md` differ from `main`.
- **Protected branches.** No commits on `main` and no pushes to it.
- **Gated paths.** Migrations and ADRs can't be written until `approve spec`,
  and a commit waits while a shell has written one.
- **Roles.** The reviewer can't change files. Only the coordinator commits
  or writes to GitHub.
- **GitHub writes.** Allowed: comment on any issue, edit the flow's own
  issue and the issues it created, create issues labelled `ai-agent`, open
  a draft PR, update it, reply on review threads, re-run the failed jobs of
  the pushed commit once, and resolve a thread answered with the commit
  that fixes it. Reads, including Actions logs, are allowed. Any other
  write is refused, and merging and approving always are.
- **`gh` in cloud sessions.** Cloud sessions have no GraphQL, which `gh pr`
  and `gh issue` need. Agents write through the GitHub MCP tools, or through
  the `gh api` calls the gate can read. Commands inside `$(…)` and
  backticks are checked too.
- **Ready.** A PR can leave draft only when a ready `full diff` verdict
  matches the content of the pushed commit.
- **Denied commands.** Deploy and production tools are listed in
  `.claude/flow/config.json`.
- **Fail closed.** If the hook errors, the tool call is blocked.

A block's message names the way forward when there is one. Otherwise the
agent stops and tells the maintainer. Agents never work around a block.

These hooks keep agents on the flow; they are not a security boundary,
because tests run arbitrary code. Branch protection and a human merge are
what protect `main`.

## Agents propose rule changes; they never make them

Skills, rules, `CLAUDE.md` and the hooks belong to the maintainer, and the
hooks make them unwritable for agents. When a builder finds a rule that
contradicts itself or the issue, it raises it with the exact change it
proposes. The reviewer passes it to the maintainer. The PR description
lists proposed skill changes, and the maintainer decides. That way lessons
from each feature end up in the skills without an agent rewriting its own
instructions.

## Agents in GitHub Actions (optional)

Four workflows in `.github/workflows/` run parts of the flow with no session
open, and do nothing until both repository variables below are set.
`build.yml` and `bot-review.yml` push code, so they act as a separate GitHub
account for the agent, held to the same gate as a cloud session. The daily
review and the planner don't run the gate: they use the workflow's own token,
so their comments come from `github-actions[bot]`, and a fixed tool list
that can't push.

| Workflow | Runs when | Does |
|---|---|---|
| `build.yml` | the maintainer labels an issue `ready` | Builds it up to a draft PR, slice by slice with the builder and reviewer. Blocking questions go on the issue with the `needs-maintainer` label; adding `ready` again carries on. A `ready` from anyone else is removed |
| `bot-review.yml` | Copilot or CodeRabbit reviews a PR the agent account opened | Fixes real findings one at a time, each reviewed before it's pushed; declines the rest or leaves them for the maintainer, with one reply per thread |
| `daily-ai-review.yml` | weekdays, 00:00 UTC | Labels open spec issues `needs-maintainer`, `waiting` or `looks-ready`, asking triage questions; opens at most three `ai-review` issues on codebase health; lists skill changes more than one PR proposed; counts the gate's blocks from PRs' "Blocks hit" sections. The digest goes in the run summary, and by email if set up |
| `parallel-issues.yml` | run by hand | Lists the ready issues that can be built at once without touching the same files, as `start feature` lines to paste |

`flow-gate.yml` runs the gate's tests on every push and pull request, and
needs no setup.

To turn the agents on:

1. Create a GitHub account for the agent and give it write access to the
   repo. Make it a fine-grained token with read and write access to
   contents, issues, pull requests and actions.
2. Add repository variables `MAINTAINER_LOGIN` (who starts builds and whose
   answers count) and `AGENT_LOGIN`.
3. Add secrets `CLAUDE_CODE_OAUTH_TOKEN` (from `claude setup-token`) and
   `AGENT_TOKEN`. For the digest by email, add `MAIL_USERNAME` and
   `MAIL_PASSWORD` (a Gmail app password).
4. Create the labels `ready`, `needs-maintainer`, `waiting`, `looks-ready`
   and `ai-review`.
5. `build.yml` and `bot-review.yml` start Postgres 16 and install
   `libpq-dev` and `libvips`; change them to match your app.

## Use it in your Rails app

1. Copy `.claude/` and `CLAUDE.md` into your app's root, and add this
   repo's `.gitignore` line. With this repo cloned next to your app, from
   your app's root:

   ```bash
   cp -R ../claude-feature-flow/.claude ../claude-feature-flow/CLAUDE.md .
   ```

   ```bash
   cat ../claude-feature-flow/.gitignore >> .gitignore
   ```

   For the tests in CI, and the agents in GitHub Actions, copy
   `.github/` too.

   If your app already has a `CLAUDE.md` or `.claude/settings.json`, merge
   them by hand instead of overwriting.
2. Edit `.claude/flow/config.json`: your protected branches, the paths
   agents never write, your deploy commands, and the paths that wait for
   `approve spec`. `.claude/hooks/cloud_services.sh` starts Postgres and
   runs `bin/rails db:prepare`; change it if your app needs other services.
3. Fit the skills to your app. The `testing` skill names test helpers
   (`sign_in_as`, `assert_notice`) and CSS frameworks (daisyUI, Tailwind);
   swap in yours. Add standing instructions under "Maintainer's notes" in
   `CLAUDE.md`.
4. Run `ruby .claude/hooks/flow_gate_test.rb`.
5. Commit and push to `main`. While `.claude/`, `.github/` or `CLAUDE.md`
   differ from `origin/main`, the hooks block every file, shell, agent and
   GitHub tool call, so the setup has to be on `main`
   before a session starts.
6. On GitHub, protect `main` (require a pull request and a review), and
   create an `ai-agent` label.
7. Write an issue to the `spec-writing` skill
   ([example](examples/issue.md)), open a cloud session on the repo, and
   type `start feature #<issue>`.

## What's here

    CLAUDE.md                       project instructions, flow commands
    .claude/skills/feature-flow     the flow, scope and size budget, PR format
    .claude/skills/spec-writing     the issue format
    .claude/skills/testing          which test layer asserts what
    .claude/agents/builder.md
    .claude/agents/reviewer.md
    .claude/hooks/flow_gate.rb      the gate
    .claude/hooks/flow_hook.sh      runs the gate for each hook event
    .claude/hooks/flow_gate_test.rb
    .claude/hooks/sync_main.sh      keeps a cloud session's branch up with main
    .claude/hooks/cloud_services.sh starts Postgres and prepares the databases
    .claude/flow/config.json        protected paths, branches, denied commands
    .claude/settings.json           hook wiring
    .github/workflows/flow-gate.yml the gate's tests in CI
    .github/workflows/              the agents in GitHub Actions (optional)
    .github/prompts/                their prompts
    examples/issue.md               an example issue
    examples/hook-run.md            the gate's real replies while it is built
    examples/hook_run.rb            the script that produces hook-run.md
    LICENSE                         MIT

Run the hook tests (Ruby 3.2+, no gems to install):

    ruby .claude/hooks/flow_gate_test.rb
