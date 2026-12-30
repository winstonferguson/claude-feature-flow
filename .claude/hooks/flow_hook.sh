#!/bin/bash
# Runs the flow gate for one hook event, as wired in settings.json:
#   flow_hook.sh session-start | prompt | pre-tool | post-tool
#
# In cloud sessions it first checks that the protected files (.claude, .github
# and CLAUDE.md; ledgers excepted) match main, so an agent can't loosen its own
# rules. When they differ, a prompt gets a warning and every other event is
# blocked. Then it brings in the latest main (session start and prompts only)
# and runs flow_gate.rb. Locally only flow_gate.rb runs.
event=$1
hooks="$CLAUDE_PROJECT_DIR/.claude/hooks"
paths=(.claude .github CLAUDE.md ':(exclude).claude/flow/ledgers')
changed='Protected files changed. Tell the maintainer.'

protected_files_match_main() {
  cd "$CLAUDE_PROJECT_DIR" || return 1
  if [ "$event" = session-start ]; then git fetch --quiet origin main 2>/dev/null || { fetch_failed=true; return 1; }; fi
  # Nothing this branch committed changes them,
  git diff --quiet origin/main...HEAD -- "${paths[@]}" 2>/dev/null || return 1
  # the working tree matches HEAD, or main as fetched now (an unfinished merge of main),
  git diff --quiet HEAD -- "${paths[@]}" 2>/dev/null ||
    { git fetch --quiet origin main 2>/dev/null && git diff --quiet origin/main -- "${paths[@]}" 2>/dev/null; } ||
    return 1
  # and nothing there is new and untracked.
  [ -z "$(git ls-files --others --exclude-standard -- "${paths[@]}")" ]
}

if [ "$CLAUDE_CODE_REMOTE" = true ] && ! protected_files_match_main; then
  if [ "$event" = prompt ]; then echo "$changed"; exit 0; fi
  if [ "$fetch_failed" = true ]; then
    echo "Couldn't fetch origin/main to check the protected files, so this session is blocked." \
      "Check the network and start a new session; if it keeps failing, tell the maintainer." >&2
  else
    echo "$changed" >&2
  fi
  exit 2
fi

# What the gate adds to the session's context, such as a merge of main.
# sync_main.sh prints only when it merged, and a merge prepares the app, so a
# session start prepares it here only when nothing was merged.
case $event in
  session-start | prompt) export FLOW_NOTE="$(bash "$hooks/sync_main.sh")" ;;
esac
if [ "$event" = session-start ] && [ -z "$FLOW_NOTE" ]; then
  FLOW_NOTE="$(bash "$hooks/cloud_services.sh")"
fi

ruby "$hooks/flow_gate.rb"
status=$?
if [ "$status" -ne 0 ] && [ "$event" = pre-tool ]; then
  echo 'The flow hook failed to run, so this is blocked. Tell the maintainer.' >&2
  exit 2
fi
exit "$status"
