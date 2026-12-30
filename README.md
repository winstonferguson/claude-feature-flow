# Feature flow for Claude Code

A `.claude/` setup you copy into a Rails app, so coding agents build features
in small, reviewed slices instead of one large PR.

You write a GitHub issue and type a few commands. A coordinator session, a
`builder` agent and a read-only `reviewer` agent take it to a draft PR. A Ruby
hook refuses the steps agents mustn't take, such as merging. It comes from a
production Rails app, with the product details removed.

**See it work:** read [an example issue](examples/issue.md), then
[the hook's real replies while it is built](examples/hook-run.md). Or run the
hook yourself, from this repo's root (Ruby 3.2+ and git, no gems):

```bash
ruby examples/hook_run.rb
```

## The flow

**Issue → draft PR → `approve draft` → interaction tests → full-diff review → ready**

1. **Issue.** You write the issue: acceptance criteria, out of scope, open
   questions. The issue is the spec. You type `start feature #<issue>`.
2. **Draft PR.** The builder works in small slices, each starting with tests
   that fail first. The reviewer checks each slice before it is committed.
3. **Try it.** You use the running feature. Feedback changes the issue first,
   then the code, until you type `approve draft`.
4. **Interaction tests.** Browser tests are written only now, for what you
   approved, because most of what's wrong with a feature shows once someone
   uses it.
5. **Ready.** The reviewer checks the whole PR, then you merge.

Fixes are shorter: `start fix <name>`, a failing test, the fix, the PR.

[The flow in detail](docs/flow.md) has the size limits and when agents stop to
ask you.

## Use it in your Rails app

1. Clone this repo next to your app. From your app's root, copy the setup:

   ```bash
   cp -R ../claude-feature-flow/.claude ../claude-feature-flow/CLAUDE.md .
   ```

   ```bash
   cat ../claude-feature-flow/.gitignore >> .gitignore
   ```

   If you already have a `CLAUDE.md` or `.claude/settings.json`, merge them by
   hand instead. To run the hook's tests in CI, copy
   `.github/workflows/flow-gate.yml` too.
2. Edit `.claude/flow/config.json`: protected branches, paths agents never
   write, deploy commands, and paths that wait for `approve spec`. Change
   `.claude/hooks/cloud_services.sh` if your app needs more than Postgres.
3. Fit the skills to your app. `testing` names test helpers (`sign_in_as`,
   `assert_notice`) and CSS frameworks (daisyUI, Tailwind). Add your own
   standing instructions to `CLAUDE.md`.
4. Run `ruby .claude/hooks/flow_gate_test.rb`.
5. Commit and push to `main` before you start a session. The hook blocks
   agents while their branch's setup differs from `main`.
6. On GitHub, create an `ai-agent` label and protect `main`: require a pull
   request, and your approval if agents use a separate account. GitHub doesn't
   let you approve a PR opened from your own.
7. Write an issue, open a cloud session on the repo, and type
   `start feature #<issue>`.

## What agents can't do

In cloud sessions, the hook refuses:

- changing files with the edit tools, or committing, before you start a flow
- committing or pushing to `main`
- changing `.claude/`, `CLAUDE.md`, `.github/` or credentials with the edit tools
- adding a migration or changing an ADR before you type `approve spec`
- marking a PR ready before a full-diff review passes
- merging, approving, resolving review threads or re-running CI
- running the deploy commands you list in `config.json`

Local sessions only get the check on where commits land.

The hook keeps agents on the flow, but it isn't a security boundary: agents
run code, and code can get around it. Branch protection and your merge are what
protect `main`. [The hooks in detail](docs/hooks.md) says what is and isn't
caught.

MIT licensed.
