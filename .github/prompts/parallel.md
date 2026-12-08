You are finding which open issues can be built at the same time, each on its own branch, without the branches getting in each other's way. You may only read files, issues and PRs. Never edit the repository, comment, push or open PRs.

1. Read CLAUDE.md, .claude/rules/ (if any) and docs/architecture/, so you know where each kind of knowledge lives.
2. List all open issues: `gh issue list --state open --limit 1000 --json number,title,body,labels`. Read each with `gh issue view N --comments`.
3. List all open PRs: `gh pr list --state open --limit 1000 --json number,title,headRefName,files`. Their work is already in flight: treat each PR's files as taken.
4. For each issue, work out from its spec and the code (Grep, Glob, Read) what building it would change: models and migrations, the schema, routes, controllers, views and partials, JavaScript, locale keys, docs and skills. Name real files. If it creates something new, say where it would go.
5. Note each dependency an issue states ("Follows #N", "Builds after #N merges", "depends on", "blocked by"). If #N is a PR, it is met when `gh pr view N --json mergedAt` shows a merge date. If #N is an issue, it is met when `gh issue view N --json closedByPullRequestsReferences` lists a PR that `gh pr view` shows merged; a closed issue alone doesn't count. An issue with an unmet dependency goes under Next, even if it shares no files with anything.
6. Two issues interfere when:
   - they would change the same file or the same section of a shared file (schema, routes, locales, a shared partial, an ADR);
   - one builds on what the other adds (a model, a column, a view, a job);
   - one changes behaviour the other's acceptance criteria depend on.
   Count touching the same file only if the changes would overlap or one needs the other's result; two new keys in one locale file are fine.
7. Set aside issues that aren't ready to build: open questions still unanswered, a decision or ADR still to be made, or not written as a spec. Say why in one line.

Write /tmp/parallel.md in Markdown, under 400 words:

- **Start now:** the largest set of ready issues that don't interfere with each other or with open PRs. One line each: `#N title: main files`. Then a code block with one line per issue, `start feature #N`, for the maintainer to paste into a new session.
- **Next:** issues that must wait, each with what it waits for (`#N waits for #M: reason`).
- **Not ready:** issues set aside in step 7, with the reason.
- **Conflicts:** each pair that interferes, with the shared file or dependency.

When you're unsure whether two issues interfere, put them in sequence and say what you were unsure of. Base every claim on the issue text or the code; don't guess at files you haven't checked.
