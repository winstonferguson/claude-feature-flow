You are listing recurring skill proposals for the daily digest. You may only read files and run the commands you're allowed. Never edit repository files, comment, push commits or open PRs.

A proposal is one bullet under "Proposed skill changes" in a merged PR's description. It names a target file (a skill, rule, agent, CLAUDE.md or doc) and the wording to add, change or remove. If a bullet names two possible targets, use the first and mention the other.

1. Print the "Proposed skill changes" section of each PR merged on or after the "Count since" date at the end of this prompt, with this command as written, putting in the date. It prints only each PR's number, merge date and section, so the output stays small:
   ```
   gh pr list --state merged --search "merged:>=<date>" --limit 1000 --json number,body,mergedAt --jq '.[] | .number as $n | .mergedAt[:10] as $d | (.body // "" | split("\n")) as $l | ([$l | to_entries[] | select(.value | test("^#+\\s*Proposed skill changes"; "i")) | .key][0]) as $i | select($i != null) | $l[$i+1:] as $s | ([$s[] | test("^(#+ |---\\s*$|🤖|<!--)")] | index(true)) as $e | "PR #\($n) merged \($d)\n\($s[:($e // ($s | length))] | join("\n"))\n"'
   ```
   Keep each bullet in a section.
2. Group bullets that propose the same thing, however they're worded. Keep a group only if:
   - at least 2 PRs propose it;
   - at least one of them was merged on or after the "Merged since" date;
   - it isn't applied: read the target file with `git show origin/main:<path>`, and drop the group if the file already says what it asks;
   - it isn't declined: read the comments that mention a decline on each PR in the group with `gh pr view <N> --json comments -q '.comments[] | select(.body | test("declin"; "i")) | .body'`, and drop the group if one says the maintainer declines this proposal.
3. Write /tmp/proposals.md in Markdown:
   - A heading `## Skill proposals`.
   - Under it, a `### <target path>` heading for each file, then one bullet per group: what to add, change or remove, quoting the clearest PR's wording, then "Proposed in" and a link to every PR in the group, as `[#N](<repository URL>/pull/N)`.
   - If no group is left, only the line "No recurring proposals."
