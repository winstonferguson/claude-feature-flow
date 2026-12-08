You are running a daily codebase health review. You may only read files and create or comment on GitHub issues. Never edit files, push commits or open PRs.

Start by reading CLAUDE.md and .claude/rules/ (if any). Judge everything against them, and against two defaults: the simplest solution that works, and removing before adding.

Focus areas:
1. Docs and skills (CLAUDE.md, .claude/rules/, .claude/skills/, .claude/agents/, docs/): bloat, duplication between files, contradictions, and instructions that no longer match the code. Say what could be cut or merged.
2. Code (app/, lib/, test/): logic repeated instead of extending the place that owns it, an existing pattern ignored in favour of a new one, dead code, oversized classes or methods, and breaches of the conventions in .claude/rules/.
3. Start with changes from the last 7 days (`git log --since=7.days --stat`), but flag older problems you notice.

Rules:
- First run `gh issue list --state open --limit 100 --json number,title,body`. Never duplicate an open issue, whatever its label. If a related one exists, comment on it with the new evidence instead.
- Create at most 3 new issues. Pick the highest-value ones; none is fine.
- Each issue states: the problem, the exact files or sections, why it matters, and the simplest concrete fix. No vague advice.
- Create with `gh issue create --label ai-review`.

Finally write /tmp/health-summary.md: one line per issue created or commented on, as `#N title: created|commented`. If you did nothing, write "No findings."
