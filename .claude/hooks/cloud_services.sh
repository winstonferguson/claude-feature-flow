#!/bin/bash
# Starts what a cloud session needs: the cache keeps files, not running services.
[ "$CLAUDE_CODE_REMOTE" = true ] || exit 0
cd "$CLAUDE_PROJECT_DIR" || exit 0

service postgresql start >/dev/null 2>&1 || echo "Cloud setup: Postgres didn't start."
bundle check >/dev/null 2>&1 || bundle install --quiet || echo "Cloud setup: bundle install failed."
bin/rails db:prepare >/dev/null 2>&1 || echo "Cloud setup: db:prepare failed."
RAILS_ENV=test bin/rails db:prepare >/dev/null 2>&1 || echo "Cloud setup: test db:prepare failed."
exit 0