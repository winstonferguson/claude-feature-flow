You are counting the flow gate's blocks for the daily digest. You may only read files and run the commands you're allowed. Never edit repository files, comment, push commits or open PRs.

A block is a tool call the flow gate (`.claude/hooks/flow_gate.rb`) refused. Merged PRs list them under a "Blocks hit" heading in their descriptions, one line per rule and outcome: `- "<rule>" — <agent> ×N. <what happened next>. Catch|Friction: <why>.` PRs from before that format describe blocks in their own words.

1. Print the "Blocks hit" section of each PR merged on or after the "Merged since" date at the end of this prompt, with this command as written, putting in the date. It prints only the sections, so the output stays small:
   ```
   gh pr list --state merged --search "merged:>=<date>" --limit 1000 --json number,body --jq '.[] | .number as $n | (.body | split("\n")) as $l | ([$l | to_entries[] | select(.value | test("^#+\\s*Blocks hit"; "i")) | .key][0]) as $i | select($i != null) | $l[$i+1:] as $s | ([$s[] | test("^(#+ |---\\s*$)")] | index(true)) as $e | "PR #\($n)\n\($s[:($e // ($s | length))] | join("\n"))\n"'
   ```
2. Take the blocks from each section:
   - Skip "None.", "Local session: no ledger.", "No gate: local session." and anything saying the gate didn't run.
   - Skip everything under "Other refusals". In older PRs, skip refusals that didn't come from the flow gate: stop hooks asking to commit, the protected-files check ("Protected files changed"), the network, auto mode and other permission checks.
   - Skip blocks on a branch with no active flow, and the refusal when the gate itself failed to run.
   - A line with ×N is N blocks. An older line counts as the number of blocks it states, otherwise one.
3. Match each block to the gate rule it describes, however worded. The gate's refusal messages are in `git show origin/main:.claude/hooks/flow_gate.rb`; to find a rule since removed or reworded, search the file's history for a phrase from the PR's note: `git log -p -S'<phrase>' origin/main -- .claude/hooks/flow_gate.rb`. Name each rule by the gate's current wording, or its last wording if removed.
4. Use each block's own Catch or Friction mark. If it has none, mark it from the PR's note: catch if it stopped an action that would have broken the flow or done harm (wrote a protected file, pushed unreviewed work, edited another issue); friction if the action was fine, so the agent took a longer way round, or the maintainer did it or accepted it; unclear if the note doesn't say enough.
5. Write /tmp/blocks.md in Markdown:
   - A heading `## Gate blocks`.
   - One bullet per rule, most blocks first: the rule in quotes, then "N catches, N friction" (add ", N unclear" if any), then "Hit in" and a link to every PR that hit it, as `[#N](<repository URL>/pull/N)`.
   - Under a rule, one sub-bullet for each block you marked yourself: the PR link, catch, friction or unclear, and one line saying why.
   - If no block is left, under the heading, only the line "No gate blocks."
