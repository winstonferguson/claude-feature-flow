# frozen_string_literal: true

# Checks before each tool call.

def handle_pre_tool_use(input)
  tool = input["tool_name"].to_s
  branch = Git.branch
  ledger = Ledger.load(branch)
  gate = Gate.new(ledger, branch, input["agent_type"].to_s, input["session_id"].to_s)
  tool_input = input["tool_input"] || {}

  reason =
    if tool.downcase.include?("merge") then MERGE
    elsif tool.downcase.include?("github") then gate.github(tool.split("__").last, tool_input)
    elsif FILE_TOOLS.include?(tool) then gate.file_change(tool_input["file_path"] || tool_input["notebook_path"])
    elsif tool == "Bash" then gate.bash(tool_input["command"].to_s)
    end

  Out.allow unless reason
  if ledger
    ledger.log("blocked", "#{tool}: #{reason}", input["agent_type"].to_s)
    ledger.save
  end
  Out.deny("#{reason} #{BLOCKED_NOTE}")
end

FILE_TOOLS = %w[Edit Write MultiEdit NotebookEdit].freeze

class Gate
  include GitHubRules

  def initialize(ledger, branch, agent, session = "")
    @ledger = ledger
    @branch = branch
    @agent = agent
    @session = session
  end

  def main_session? = @agent.empty?

  # Returns a reason to refuse, or nil.
  def file_change(path)
    return "The reviewer never changes files." if @agent == REVIEWER
    return "Can't tell which file this changes." if path.to_s.empty?

    full = File.expand_path(path, ROOT)
    return nil if scratchpad?(full)
    return "Only files inside the repository or the session's scratchpad can be changed." unless full.start_with?("#{ROOT}/")

    rel = full.delete_prefix("#{ROOT}/")
    return "No changes on #{@branch}. The maintainer starts a flow by typing 'start feature #<issue>'." if PROTECTED.include?(@branch)
    return "No active flow on this branch, so no changes are allowed." unless @ledger&.active?
    return "#{rel} can't be changed by agents." if matches?(rel, NEVER_WRITABLE)

    waits_for_spec(rel)
  end

  # Shell commands are checked only for commits and pushes, gh writes and the
  # commands config denies. Quoted text and heredocs are skipped, so a message
  # that mentions a command isn't one.
  def bash(command)
    Shell.commands(command).each do |words|
      reason = segment(words)
      return reason if reason
    end
    nil
  end

  private

  # The session's scratchpad: /tmp/claude-<uid>/, then s/<number> or <project>/<session id>, then /scratchpad/.
  def scratchpad?(full)
    return false if @session.empty?

    full.match?(%r{\A(/private)?/tmp/claude-#{Process.uid}/(s/\d+|[^/]+/#{Regexp.escape(@session)})/scratchpad/})
  end

  def waits_for_spec(rel)
    return nil unless matches?(rel, NEEDS_SPEC) && !@ledger.approved?("spec")

    "#{rel} changes stored data or an ADR: run the architecture check against the ADRs in " \
      "docs/architecture/, put the proposed shape in the issue, and wait for the maintainer " \
      "to type 'approve spec'."
  end

  def matches?(rel, patterns)
    flags = File::FNM_PATHNAME | File::FNM_DOTMATCH | File::FNM_EXTGLOB
    patterns.any? { File.fnmatch?(_1, rel, flags) }
  end

  def segment(words)
    cmd = File.basename(words.first)
    return "#{cmd} isn't allowed for agents." if DENIED.include?(cmd)
    return git(words.drop(1)) if cmd == "git"
    return gh(words.drop(1)) if cmd == "gh"

    nil
  end

  def git(words)
    args = Shell.skip_options(words, %w[-C -c --config-env])
    case args.first
    when "commit"
      return "Only the main session commits, after the reviewer returns ready." unless main_session?
      return "No commits on #{@branch}." if PROTECTED.include?(@branch)
      return "No active flow on this branch, so nothing can be committed." unless @ledger&.active?

      # A shell write skips the file-tool check, so a commit checks every change it could take.
      Git.changed_paths.each { |rel| reason = waits_for_spec(rel) and return reason }
    when "push"
      targets = args.drop(1).reject { _1.start_with?("-") }.drop(1).map { _1.split(":").last.delete_prefix("+").delete_prefix("refs/heads/") }
      return "No pushes to #{PROTECTED.join(' or ')}." if PROTECTED.include?(@branch) || targets.any? { PROTECTED.include?(_1) }
    end
    nil
  end
end
