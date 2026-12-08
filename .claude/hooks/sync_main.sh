#!/bin/bash
# Brings the latest main into a cloud session's branch, so a session isn't
# left behind when main moves on. Best effort: it skips when there are
# uncommitted changes, tracked or not, and backs out of a merge that conflicts.
# After a merge it prepares the app again and prints a notice for the session.
[ "$CLAUDE_CODE_REMOTE" = true ] || exit 0
cd "$CLAUDE_PROJECT_DIR" || exit 0

git fetch --quiet origin main 2>/dev/null
git merge-base --is-ancestor origin/main HEAD 2>/dev/null && exit 0
dirty=$(git status --porcelain) || exit 0
[ -z "$dirty" ] || exit 0
before=$(git rev-parse --short HEAD)
if git merge --quiet --no-edit origin/main >/dev/null 2>&1; then
  echo "Merged origin/main into this branch ($before..$(git rev-parse --short HEAD)). Files read before this may have changed; read them again before editing."
  bash "$CLAUDE_PROJECT_DIR/.claude/hooks/cloud_services.sh"
else
  git merge --abort >/dev/null 2>&1
fi
exit 0
