#!/usr/bin/env ruby
# frozen_string_literal: true

# Safety checks for the feature flow: issue -> draft PR -> approve draft ->
# interaction tests -> ready. The flow itself lives in the feature-flow skill;
# this script only refuses what agents must never do:
#
# 1. Writes outside the repository, other than to the session's scratchpad,
#    and to protected paths (never_writable), by any file tool.
# 2. Commits and pushes on, or to, a protected branch.
# 3. Denied commands.
# 4. Writes under needs_approve_spec (migrations, ADRs) until the maintainer types
#    "approve spec": by file tools, and, as a shell can write them too, a
#    commit while any such path is staged, changed or untracked.
# 5. GitHub writes other than: commenting on any issue, editing the flow's own
#    issue and the issues the flow created, creating issues labelled ai-agent,
#    opening a draft PR, updating the PR, and replying on review threads.
#    Merging, approving, resolving threads and re-running CI are always
#    refused. gh api writes are refused but for those gh pr and gh
#    issue would make, as cloud sessions have no GraphQL, which those need: a
#    draft PR, a PR's title or body, an ai-agent issue, the flow's issues,
#    issue comments and review-thread replies, each field a key=value the hook
#    can read. Reads, including Actions runs, jobs and logs, are allowed.
# 6. Marking the PR ready, or opening a non-draft one, until a ready
#    "full diff" verdict covers the pushed commit.
#
# Hook events (see .claude/settings.json):
# - SessionStart and UserPromptSubmit: status line, and the maintainer's typed
#   commands. Only a person's message triggers UserPromptSubmit, so agents
#   can't approve.
# - PostToolUse on the Agent tool: record the reviewer's verdict for the files
#   as they are. A reviewer launched in the background is recorded as pending
#   and read from its output file at the start of a later hook call.
# - PostToolUse on Bash and GitHub tools: record the number of each issue the
#   flow creates, so it can edit them.
# - PreToolUse: the checks above.
#
# All of this runs in cloud sessions (CLAUDE_CODE_REMOTE=true). State lives in
# a ledger per branch, .claude/flow/ledgers/<branch>.json, ignored by git.
#
# Local sessions share a folder, and one can switch its branch under another,
# so there the hook only checks which branch a commit lands on (local.rb):
# never a protected branch; and after "start feature" or "start fix", only the
# branch of the session's first commit, which mustn't already have a PR.
#
# Tests run arbitrary code, so the session isn't a security boundary. These
# hooks keep agents on the flow. What protects main is the bot account, the
# ruleset and the maintainer merging.
#
# The parts are in flow_gate/. One that's missing or broken stops the script,
# and flow_hook.sh then blocks the tool call.

%w[support commands reviews shell github gate local].each { require_relative "flow_gate/#{_1}" }

REMOTE = ENV["CLAUDE_CODE_REMOTE"] == "true"

input = {}
begin
  input = JSON.parse($stdin.read)
  unless REMOTE
    Local.handle(input)
    exit 0
  end

  # One hook at a time per repo, so parallel tool calls can't lose ledger writes.
  lock_path = File.join(Dir.tmpdir, "flow-gate-#{Digest::SHA1.hexdigest(ROOT)}.lock")
  File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
    lock.flock(File::LOCK_EX)
    resolve_pending
    case input["hook_event_name"]
    when "SessionStart" then Out.context("SessionStart", status_text(Ledger.load(Git.branch), Git.branch))
    when "UserPromptSubmit" then handle_prompt(input)
    when "PostToolUse" then handle_post_tool_use(input)
    when "PreToolUse" then handle_pre_tool_use(input)
    end
  end
  Out.allow
rescue StandardError => e
  # Fail closed: a broken gate blocks rather than lets everything through.
  Out.deny("The flow hook failed (#{e.class}: #{e.message}). Tell the maintainer.") if input["hook_event_name"] == "PreToolUse"
  warn "flow hook error: #{e.class}: #{e.message}"
  exit 1
end
