# The hooks in detail

`.claude/hooks/flow_gate.rb` is the gate, with its parts in `flow_gate/`.
`.claude/settings.json` runs it on each hook event through `flow_hook.sh`,
which first checks the protected files. It runs in cloud sessions (Claude Code
on the web) and keeps per-branch state in a git-ignored ledger.

## Local sessions

Locally the gate only checks where a commit lands. Claude Code sets
`CLAUDE_CODE_REMOTE=true` only in cloud sessions; without it, the hook
refuses commits on a protected branch and, after `start feature` or
`start fix`, keeps the session's commits on the branch of its first commit,
which mustn't already have a PR. Local sessions can share a folder, and one
can switch the branch under another between the check and the commit, so
give each local session its own git worktree. Nothing else is checked
locally: no status line, no ledger, no protected-files check. `CLAUDE.md`,
the skills and the agents still guide Claude, and the `bin/rails db:*`
commands that wipe data still ask first.

## Cloud sessions

`sync_main.sh` merges the latest `main` into the session's branch when it can
do so cleanly, and `cloud_services.sh` starts
Postgres and prepares the databases, since the cloud cache keeps files but
not running services.

The gate enforces:

- **No changes without a flow.** The edit tools are refused until the
  maintainer starts a flow on the branch, and so are commits. The edit tools
  can't write outside the repo either, except to the session's scratchpad. A
  shell command that writes a file isn't refused, but its change can't be
  committed without a flow.
- **Protected paths.** The edit tools can never write `.claude/`, `CLAUDE.md`,
  `.github/`, `.env*` or credentials. Every file, shell, agent and GitHub
  tool call is blocked while `.claude/` (ledgers aside), `.github/` or
  `CLAUDE.md` differ from `main`.
- **Protected branches.** No commits on `main` and no pushes to it.
- **Gated paths.** The edit tools can't write migrations or ADRs until
  `approve spec`, and a commit waits while a shell has written one.
- **Roles.** The reviewer can't change files. Only the coordinator commits
  or writes to GitHub.
- **GitHub writes.** Allowed: comment on any issue, edit the flow's own
  issue and the issues it created, create issues labelled `ai-agent`, open
  a draft PR, update it, and reply on review threads. Reads, including
  Actions logs, are allowed. Any other write is refused: merging, approving,
  resolving threads and re-running CI are the maintainer's.
- **`gh` in cloud sessions.** Cloud sessions have no GraphQL, which `gh pr`
  and `gh issue` need. Agents write through the GitHub MCP tools, or through
  the `gh api` calls the gate can read.
- **Shell commands.** A short check finds `git commit`, `git push`, `gh` and
  denied commands on the line. It catches mistakes, not disguises: a command
  inside a double-quoted `$(…)` or a heredoc is missed.
- **Ready.** A PR can leave draft only when a ready `full diff` verdict
  matches the content of the pushed commit.
- **Denied commands.** Deploy and production tools are listed in
  `.claude/flow/config.json`.
- **Fail closed.** If the hook errors, the tool call is blocked.

A block's message names the way forward when there is one. Otherwise the
agent stops and tells the maintainer. Agents never work around a block.

## What it doesn't protect against

These hooks keep agents on the flow; they are not a security boundary,
because tests run arbitrary code. Branch protection and a human merge are
what protect `main`.
