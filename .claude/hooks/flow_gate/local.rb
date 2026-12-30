# frozen_string_literal: true

# Local sessions: only which branch a commit lands on.

module Local
  module_function

  OWN_BRANCH = "Make this work's own branch: git fetch origin main && git switch -c <branch> origin/main " \
               "(uncommitted changes go with it)."

  STARTED = "Local session: commits go on this work's own branch, never #{PROTECTED.join(' or ')}. " \
            "The session's first commit sets its branch, which mustn't already have a PR; later commits must be on it."

  def handle(input)
    case input["hook_event_name"]
    when "UserPromptSubmit" then start(input)
    when "PreToolUse" then commit(input) if input["tool_name"] == "Bash"
    end
  end

  # A started session's file holds the branch of its first commit, once made.
  def session_file(session) = File.join(ROOT, LEDGER_DIR, "sessions", "#{session.gsub(/[^A-Za-z0-9_-]/, '')}.json")

  def start(input)
    return unless input["prompt"].to_s.strip.lines.first.to_s.strip.downcase.match?(START)

    file = session_file(input["session_id"].to_s)
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, JSON.generate({ "branch" => nil }))
    Out.context("UserPromptSubmit", STARTED)
  end

  def commit(input)
    return unless Shell.commands(input.dig("tool_input", "command").to_s).any? { commit?(_1) }

    reason = refusal(Git.branch, session_file(input["session_id"].to_s))
    Out.deny("#{reason} #{BLOCKED_NOTE}") if reason
  end

  def commit?(words) = File.basename(words.first.to_s) == "git" && Shell.skip_options(words.drop(1), %w[-C -c --config-env]).first == "commit"

  def refusal(branch, file)
    return "No commits on #{branch.empty? ? 'a detached HEAD' : branch}. #{OWN_BRANCH}" if PROTECTED.include?(branch) || branch.empty?
    return nil unless File.exist?(file)

    own = JSON.parse(File.read(file))["branch"]
    return nil if own == branch
    return "This session commits on #{own}, but the folder is on #{branch} now: another session may be working here. Tell the maintainer." if own

    number = GitHub.pull_request(branch)
    return "#{branch} is PR ##{number}'s branch, and this session started new work. #{OWN_BRANCH}" if number

    File.write(file, JSON.generate({ "branch" => branch }))
    nil
  rescue GitHub::Unreachable => e
    "Couldn't check on GitHub whether #{branch} has a PR (#{e.message}), so this isn't committed."
  end
end
