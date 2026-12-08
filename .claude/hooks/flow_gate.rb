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
#    opening a draft PR, updating the PR, replying on review threads,
#    re-running the failed jobs of the pushed commit once, and resolving a
#    thread answered with a commit that fixes it. Merging and approving are
#    always refused. gh api writes are refused but for those gh pr and gh
#    issue would make, as cloud sessions have no GraphQL, which those need: a
#    draft PR, a PR's title or body, an ai-agent issue, the flow's issues,
#    issue comments and review-thread replies, each field a key=value the hook
#    can read. Reads, including Actions runs,
#    jobs and logs, are allowed. To check a re-run or a thread, the hook looks
#    it up with gh api, and refuses when GitHub can't answer.
# 6. Marking the PR ready, or opening a non-draft one, until a ready
#    "full diff" verdict covers the pushed commit.
# 7. In a bot review (a ledger the bot-review workflow writes, as agents can't
#    start flows), pushes until the last verdict is ready and covers HEAD,
#    and any push but a plain "git push" or "git push origin", so only HEAD
#    goes, to the PR's own branch; and any git command with an option but
#    -C <dir> before its subcommand. Feature and fix flows push as before.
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
# - Stop: ping Slack that Claude is waiting, if SLACK_WEBHOOK_URL is set.
#
# All of this runs in cloud sessions (CLAUDE_CODE_REMOTE=true). State lives in
# a ledger per branch, .claude/flow/ledgers/<branch>.json, ignored by git.
#
# Local sessions share a folder, and one can switch its branch under another,
# so there the hook only checks which branch a commit lands on (Local, below):
# never a protected branch; and after "start feature" or "start fix", only the
# branch of the session's first commit, which mustn't already have a PR.
#
# Tests run arbitrary code, so the session isn't a security boundary. These
# hooks keep agents on the flow. What protects main is the bot account, the
# ruleset and the maintainer merging.

REMOTE = ENV["CLAUDE_CODE_REMOTE"] == "true"

require "json"
require "time"
require "open3"
require "uri"
require "tmpdir"
require "digest"
require "fileutils"
require "net/http"

Encoding.default_external = Encoding::UTF_8
$stdin.set_encoding(Encoding::UTF_8)

ROOT = ENV.fetch("CLAUDE_PROJECT_DIR") { Dir.pwd }
LEDGER_DIR = ".claude/flow/ledgers"
CONFIG = JSON.parse(File.read(File.join(ROOT, ".claude", "flow", "config.json")))

BUILDER = CONFIG.fetch("builder_agent")
REVIEWER = CONFIG.fetch("reviewer_agent")
PROTECTED = CONFIG.fetch("protected_branches")
NEVER_WRITABLE = CONFIG.fetch("never_writable")
NEEDS_SPEC = CONFIG.fetch("needs_approve_spec", [])
DENIED = CONFIG.fetch("denied_commands", [])

FILE_TOOLS = %w[Edit Write MultiEdit NotebookEdit].freeze

module Git
  module_function

  def run(*args, env: {})
    out, status = Open3.capture2e(env, "git", "-C", ROOT, *args)
    [out.strip, status.success?]
  end

  def branch = run("branch", "--show-current").first

  def clean? = run("status", "--porcelain", "--", ".", ":(exclude)#{LEDGER_DIR}").first.empty?

  # Every path a commit could take: staged, changed or untracked. Read
  # unstripped, as each entry starts with its two status columns ("XY path").
  def changed_paths
    out, = Open3.capture2("git", "-C", ROOT, "status", "--porcelain", "-z", "--no-renames", "--untracked-files=all",
                          "--", ".", ":(exclude)#{LEDGER_DIR}")
    out.split("\0").filter_map { _1[3..] }
  end

  def branch_exists?(name) = run("rev-parse", "--verify", "--quiet", "refs/heads/#{name}").last

  # The commit a plain "git push" last sent, as git last fetched or pushed it, or nil.
  def pushed_commit
    out, ok = run("rev-parse", "--verify", "--quiet", "@{push}")
    ok ? out : nil
  end

  # True when the commit is on the pushed branch and not on a protected one,
  # locally or as last fetched.
  def pushed_fix?(ref)
    pushed = pushed_commit
    sha, ok = run("rev-parse", "--verify", "--quiet", "#{ref}^{commit}")
    return false unless pushed && ok && run("merge-base", "--is-ancestor", sha, pushed).last

    PROTECTED.flat_map { ["refs/heads/#{_1}", "refs/remotes/origin/#{_1}"] }.none? { run("merge-base", "--is-ancestor", sha, _1).last }
  end

  # A fingerprint of the working tree's content, staged or not, ignoring the
  # ledgers. Same content gives the same value, whatever has been committed.
  def tree
    with_index("HEAD") { |env| run("add", "-A", "--", ".", ":(exclude)#{LEDGER_DIR}", env: env) }
  end

  # The same fingerprint for a commit.
  def commit_tree(commit) = with_index(commit) { nil }

  def with_index(tree)
    Dir.mktmpdir do |dir|
      env = { "GIT_INDEX_FILE" => File.join(dir, "index") }
      run("read-tree", tree, env: env)
      run("rm", "-r", "--cached", "--quiet", "--ignore-unmatch", "--", LEDGER_DIR, env: env)
      yield env
      run("write-tree", env: env).first
    end
  end
end

class Ledger
  attr_reader :data, :path

  def self.path_for(branch) = File.join(ROOT, LEDGER_DIR, "#{branch.gsub(/[^A-Za-z0-9_.-]/, '--')}.json")

  # Branch names can share a file ("feature/x" and "feature--x"), and a new
  # branch can carry another branch's ledger: either way it isn't this flow.
  def self.load(branch)
    path = path_for(branch)
    return nil unless File.exist?(path)

    data = JSON.parse(File.read(path))
    data["branch"] == branch ? new(path, data) : nil
  end

  def self.start(mode, slug, branch, issue)
    new(path_for(branch), {
      "feature" => slug, "mode" => mode, "branch" => branch, "issue" => issue, "active" => true,
      "approvals" => [], "verdicts" => [], "pending" => nil, "created_issues" => [], "reruns" => [], "log" => []
    })
  end

  def initialize(path, data)
    @path = path
    @data = data
  end

  def active? = data["active"] == true
  def bot_review? = data["mode"] == "bot review"
  def issue = data["issue"]
  def approved?(name) = data["approvals"].any? { _1["name"] == name }
  def created_issues = data.fetch("created_issues", [])
  def reruns = data.fetch("reruns", [])

  def last_full_diff = data["verdicts"].reverse.find { _1["checked"] == "full diff" }

  def log(event, detail, agent = "")
    data["log"] << { "at" => now, "event" => event, "detail" => detail, "agent" => agent }
  end

  def save
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "#{JSON.pretty_generate(data)}\n")
  end

  def now = Time.now.utc.iso8601
end

module Out
  module_function

  # What the cloud hooks that run first want the session told, such as a merge of main.
  NOTE = ENV["FLOW_NOTE"].to_s.strip

  def context(event, text)
    text = [text, NOTE].reject(&:empty?).join("\n")
    puts JSON.generate({ hookSpecificOutput: { hookEventName: event, additionalContext: text } })
    exit 0
  end

  def deny(reason)
    puts JSON.generate({ hookSpecificOutput: {
      hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: reason
    } })
    exit 0
  end

  def allow
    puts NOTE unless NOTE.empty?
    exit 0
  end
end

# What to do about a block, added to every refusal and status line.
BLOCKED_NOTE = "If a block names a way forward, take it and note the block in the PR notes. " \
               "Otherwise stop and tell the maintainer. Never work around a block."

# Looks things up on GitHub with gh api, as the account gh is signed in as.
module GitHub
  module_function

  # Why GitHub couldn't answer: gh's own message.
  class Unreachable < StandardError; end

  def api(*args)
    out, err, status = Open3.capture3("gh", "api", *args, chdir: ROOT)
    raise Unreachable, err.strip.lines.first.to_s.strip.then { _1.empty? ? "gh exited with #{status.exitstatus}" : _1 } unless status.success?

    JSON.parse(out)
  rescue Errno::ENOENT
    raise Unreachable, "gh isn't installed"
  rescue JSON::ParserError
    raise Unreachable, "gh's answer wasn't JSON"
  end

  # The commit an Actions run ran on.
  def run_commit(repo, id) = api("repos/#{repo}/actions/runs/#{id}")["head_sha"]

  THREAD = <<~GRAPHQL
    query($id: ID!) {
      viewer { login }
      node(id: $id) {
        ... on PullRequestReviewThread {
          pullRequest { headRefName }
          comments(first: 100) { nodes { author { login } body } }
        }
      }
    }
  GRAPHQL

  # The signed-in login, and the thread's PR branch and comments.
  def thread(id) = api("graphql", "-f", "query=#{THREAD}", "-f", "id=#{id}").fetch("data")

  # The number of a PR from the branch, open or not, or nil. gh fills in
  # {owner} and {repo} from the folder's remote.
  def pull_request(branch)
    api("repos/{owner}/{repo}/pulls?state=all&head={owner}:#{URI.encode_www_form_component(branch)}").first&.fetch("number")
  end
end

# ---------------------------------------------------------------------------
# Status, and the maintainer's typed commands (the first line of their message).

def status_text(ledger, branch)
  if ledger.nil?
    return "Flow: no flow on branch '#{branch}'. Files can't be changed until the maintainer types " \
           "'start feature #<issue>' or 'start fix <name>'. Don't try to start one yourself."
  end
  return "Flow: the flow for '#{ledger.data['feature']}' is stopped. No changes are allowed on this branch." unless ledger.active?

  issue = ledger.issue ? " for issue ##{ledger.issue}" : ""
  v = ledger.data["verdicts"].last
  ["Flow: #{ledger.data['mode']} '#{ledger.data['feature']}'#{issue}, branch #{ledger.data['branch']}.",
   "approve spec: #{ledger.approved?('spec') ? 'recorded' : "not recorded (needed only to write #{NEEDS_SPEC.join(', ')})"}.",
   "approve draft: #{ledger.approved?('draft') ? 'recorded' : 'not yet'}.",
   "Last review: #{v ? "#{v['verdict']} (checked #{v['checked'] || 'unknown'})" : 'none yet'}.",
   BLOCKED_NOTE].join(" ")
end

def reply(text) = Out.context("UserPromptSubmit", text)

# the maintainer's "start feature" and "start fix": the first line of their message, downcased.
START = /\Astart (feature|fix)(?:\s+(.*?))?\s*\z/

def handle_prompt(input)
  branch = Git.branch
  ledger = Ledger.load(branch)
  first_line = input["prompt"].to_s.strip.lines.first.to_s.strip.downcase

  case first_line
  when START
    mode, rest = Regexp.last_match(1), Regexp.last_match(2).to_s
    issue = rest[/(?:\A|\s)#(\d+)\z/, 1]&.to_i
    slug = slugify(rest.sub(/#\d+\z/, "")).then { _1.empty? && issue ? "issue-#{issue}" : _1 }
    reply("Flow not started. Type 'start feature #<issue>' or 'start fix <name>'.") if slug.empty?
    start_flow(mode, slug, issue, branch)
  when /\Aapprove (spec|draft)\s*\z/ then approve(ledger, Regexp.last_match(1))
  when /\Astop flow\b/ then stop_flow(ledger)
  else reply(status_text(ledger, branch))
  end
end

# Any wording the maintainer types, as a branch-safe name: "Show input’s #1" -> "show-inputs".
def slugify(text) = text.downcase.delete("'’").gsub(/[^a-z0-9]+/, "-").delete_prefix("-").delete_suffix("-")

# On main, the flow gets a new branch. On any other branch (such as the one a
# cloud session starts on), the flow runs on that branch.
def start_flow(mode, slug, issue, branch)
  reply("Flow not started: a feature needs its issue, as 'start feature #<issue>'.") if mode == "feature" && issue.nil?
  reply("Flow not started: the working tree has uncommitted changes.") unless Git.clean?
  reply("Flow not started: this branch already has a flow. Type 'stop flow' first.") if Ledger.load(branch)&.active?

  new_branch = branch
  if PROTECTED.include?(branch) || branch.empty?
    new_branch = "#{mode}/#{slug}"
    reply("Flow not started: branch '#{new_branch}' already exists.") if Git.branch_exists?(new_branch)
    _, ok = Git.run("switch", "-c", new_branch)
    reply("Flow not started: couldn't create branch '#{new_branch}'.") unless ok
  end
  ledger = Ledger.start(mode, slug, new_branch, issue)
  ledger.log("start", "started by the maintainer")
  ledger.save
  reply("Flow started by the maintainer. #{status_text(ledger, new_branch)}")
end

def approve(ledger, name)
  reply("Nothing to approve: no active flow on this branch.") unless ledger&.active?
  reply("'approve #{name}' is already recorded.") if ledger.approved?(name)

  ledger.data["approvals"] << { "name" => name, "at" => ledger.now }
  ledger.log("approve", "#{name} approved by the maintainer")
  ledger.save
  reply("Approved by the maintainer. #{status_text(ledger, ledger.data['branch'])}")
end

def stop_flow(ledger)
  reply("No active flow on this branch.") unless ledger&.active?
  ledger.data["active"] = false
  ledger.log("stop", "stopped by the maintainer")
  ledger.save
  reply("Flow stopped by the maintainer. No changes are allowed on this branch now.")
end

# ---------------------------------------------------------------------------
# The reviewer's verdicts, read when the Agent tool that launched it returns.

def handle_post_tool_use(input)
  record_created_issues(input)
  Out.allow unless input.dig("tool_input", "subagent_type") == REVIEWER
  ledger = Ledger.load(Git.branch)
  Out.allow unless ledger&.active?

  response = input["tool_response"]
  if response.is_a?(Hash) && response["isAsync"] == true && response["status"] == "async_launched"
    ledger.log("superseded", "pending review #{ledger.data['pending']['agent_id']} dropped", REVIEWER) if ledger.data["pending"]
    ledger.data["pending"] = { "agent_id" => response["agentId"], "output_file" => response["outputFile"],
                               "tree" => Git.tree, "at" => ledger.now }
    ledger.save
    Out.allow
  end

  if ledger.data["pending"]
    ledger.log("superseded", "pending review #{ledger.data['pending']['agent_id']} dropped", REVIEWER)
    ledger.data["pending"] = nil
  end
  source, message = reply_text(response)
  record_verdict(ledger, message, source, Git.tree, response)
  ledger.save
  Out.allow
end

# Records the issue a create call made, from the first issue URL that MCP
# issue_write answers with or a lone gh issue create prints, or the top-level
# number in the JSON a lone, unfiltered gh api create prints. A shell line with
# more than one command records nothing: its output can't be told apart.
def record_created_issues(input)
  tool = input["tool_name"].to_s
  args = input["tool_input"] || {}
  response = input["tool_response"]
  stdout = -> { response.is_a?(Hash) ? response["stdout"].to_s : text_in(response) }
  number =
    if tool == "Bash" && Shell.lone_api_issue_create?(args["command"].to_s)
      issue = begin
        JSON.parse(stdout.call)
      rescue JSON::ParserError
        nil
      end
      issue["number"] if issue.is_a?(Hash) && issue["number"].is_a?(Integer)
    else
      text =
        if tool == "Bash" && Shell.lone_issue_create?(args["command"].to_s) then stdout.call
        elsif tool.downcase.include?("github") && tool.split("__").last == "issue_write" && args["method"] == "create"
          text_in(response)
        end
      text.to_s[%r{https://github\.com/[^/\s"]+/[^/\s"]+/issues/(\d+)}, 1]&.to_i
    end
  return unless number

  ledger = Ledger.load(Git.branch)
  return unless ledger&.active?

  ledger.data["created_issues"] = ledger.created_issues | [number]
  ledger.log("created issue", "##{number}")
  ledger.save
end

def record_verdict(ledger, message, source, tree, response)
  verdict = message.to_s[VERDICT_LINE, 1]&.downcase
  entry = { "verdict" => verdict || "unreadable", "checked" => message.to_s[CHECKED_LINE, 1]&.downcase,
            "tree" => tree, "at" => ledger.now }
  verdict ? entry["source"] = source : entry["received"] = received(response)
  ledger.data["verdicts"] << entry
end

# Reads the report of a reviewer launched in the background. With no report
# yet, it stays pending.
def resolve_pending
  ledger = Ledger.load(Git.branch)
  review = ledger&.data&.dig("pending")
  message = review && handback(review["output_file"])
  return unless message

  record_verdict(ledger, message, "outputFile", review["tree"], message)
  ledger.data["pending"] = nil
  ledger.save
end

# The agent's report in its JSONL output file: the message of its last
# SubagentHandback call or, with none, its final answer. nil while it has
# neither.
def handback(path)
  return nil unless path.is_a?(String) && File.exist?(path)

  entries = File.foreach(path).filter_map do |line|
    entry = JSON.parse(line) rescue nil
    entry if entry.is_a?(Hash) && entry["message"].is_a?(Hash)
  end
  call = entries.flat_map { blocks(_1) }.reverse.find { _1["type"] == "tool_use" && _1["name"] == "SubagentHandback" }
  call ? call.dig("input", "message") : final_answer(entries)
end

# The text of the agent's last turn when it ends the run: a reviewer that ends
# with plain text. A turn is the assistant lines after the last other line, as
# the platform writes one line per content block. A turn that calls a tool
# isn't: each of its lines, text written ahead of the call included, has
# stop_reason "tool_use".
def final_answer(entries)
  turn = entries.reverse.take_while { _1["type"] == "assistant" }.reverse
  return nil if turn.any? { _1["message"]["stop_reason"] == "tool_use" }

  text = turn.flat_map { blocks(_1) }.filter_map { _1["text"] if _1["type"] == "text" }.join("\n")
  text.empty? ? nil : text
end

def blocks(entry)
  content = entry["message"]["content"]
  content.is_a?(Array) ? content.grep(Hash) : []
end

# The whole line must be one value, so a copied template line doesn't count.
VERDICT_LINE = /^[\s*_#>-]*verdict[*_]*\s*:[*_ \t]*(ready|fix first|needs the maintainer)[*_. \t]*$/i
CHECKED_LINE = /^[\s*_#>-]*checked[*_]*\s*:[*_ \t]*(slice|interaction|full diff)[*_. \t]*$/i

# Where the Agent tool's response may hold the reply, in the order searched.
# In cloud sessions "content" can say only that the report was delivered as a
# message, with the report itself under one of the others.
REPLY_KEYS = %w[content handbackReport handback].freeze

# The key and text of the agent's reply: the first that holds verdict and
# checked lines, then the first with a verdict line, otherwise the longest.
def reply_text(response)
  parts = response.is_a?(Hash) ? REPLY_KEYS.map { [_1, text_in(response[_1])] } : [["content", text_in(response)]]
  parts.find { _2.match?(VERDICT_LINE) && _2.match?(CHECKED_LINE) } || parts.find { _2.match?(VERDICT_LINE) } ||
    parts.max_by { _2.length }
end

def text_in(value)
  case value
  when String then value
  when Hash then value.key?("text") ? text_in(value["text"]) : value.values.map { text_in(_1) }.join("\n")
  when Array then value.map { text_in(_1) }.join("\n")
  else ""
  end
end

# What the hook was given when the verdict couldn't be read. It goes to a file
# outside the repo, as the reply can hold secrets; the ledger gets the path.
def received(response)
  keys = case response
         when Hash then response.keys
         when Array then response.grep(Hash).flat_map(&:keys).uniq
         else []
         end
  lines = ["class: #{response.class.name}", "keys: #{keys.empty? ? 'none' : keys.join(', ')}",
           "start: #{response.to_s[0, 300].inspect}"]
  lines += REPLY_KEYS.map { "#{_1}: #{response.key?(_1) ? response[_1].to_s[0, 300].inspect : 'missing'}" } if response.is_a?(Hash)
  path = "/tmp/flow-gate/unreadable-#{Time.now.utc.strftime('%Y%m%dT%H%M%S%LZ')}.txt"
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, lines.join("\n") + "\n")
  "see #{path}"
end

# ---------------------------------------------------------------------------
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

  record_rerun(ledger, gate.rerun) if reason.nil? && gate.rerun
  Out.allow unless reason
  if ledger
    ledger.log("blocked", "#{tool}: #{reason}", input["agent_type"].to_s)
    ledger.save
  end
  Out.deny("#{reason} #{BLOCKED_NOTE}")
end

def record_rerun(ledger, commit)
  ledger.data["reruns"] = ledger.reruns | [commit]
  ledger.log("rerun", "failed jobs of #{commit}")
  ledger.save
end

MERGE = "Merging and approving are the maintainer's steps; agents never do them."

# GitHub tools that only read, such as get_me, list_commits, pull_request_read
# or actions_list.
GITHUB_READ = /\A(get|list|search)(_|\z)|_read\z|\Aactions_(get|list)\z/i

GITHUB_WRITES = "Agents may comment on any issue, edit the flow's own issue and the issues the flow created, " \
                "create issues labelled ai-agent, open a draft PR, update the PR, reply on its review threads, " \
                "re-run the failed jobs of the pushed commit once and resolve threads answered with the commit " \
                "that fixes them; nothing else on GitHub."

NEEDS_AI_LABEL = "A new issue needs the ai-agent label. #{GITHUB_WRITES}"

RERUN_ONLY = "Only the failed jobs of the pushed commit can be re-run: actions_run_trigger with " \
             "rerun_failed_jobs, or gh run rerun <id> --failed."

GH_API_WRITES = "This gh api write is refused, as the gate can't check it. The gh api writes allowed are those " \
                "gh pr and gh issue make, for sessions without GraphQL: POST repos/{owner}/{repo}/pulls with " \
                "-F draft=true; PATCH .../pulls/<n> with title or body; POST .../issues with -f labels[]=ai-agent " \
                "(with no read flag but -H, so the hook can record the issue as the flow's); " \
                "PATCH .../issues/<n> with title or body, for the flow's issues; POST .../issues/<n>/comments with body; " \
                "POST .../pulls/<n>/comments/<id>/replies with body. Write the endpoint with the {owner}/{repo} " \
                "placeholders, so gh fills in this repository. " \
                "Give each field as its own -f or -F key=value with the key outside any quotes (a long body as " \
                "-F body=@<file>); no --input. Other writes go through the GitHub MCP tools or gh subcommands " \
                "(gh pr, gh issue, gh run rerun --failed). gh api reads (an endpoint with --jq, --header, --paginate " \
                "and the like; no method or fields) are allowed."

# A gh api write's endpoint: this repository, through gh's own placeholders.
THIS_REPO_ENDPOINT = %r{\A/?repos/\{owner\}/\{repo\}/(.+)\z}

# The gh api writes allowed, as [method, path after repos/{owner}/{repo}/, field keys].
GH_API_ALLOWED = {
  pr_create: ["POST", /\Apulls\z/, %w[title head base body draft]],
  pr_edit: ["PATCH", %r{\Apulls/\d+\z}, %w[title body]],
  issue_create: ["POST", /\Aissues\z/, %w[title body labels[]]],
  issue_edit: ["PATCH", %r{\Aissues/\d+\z}, %w[title body]],
  comment: ["POST", %r{\Aissues/\d+/comments\z}, %w[body]],
  thread_reply: ["POST", %r{\Apulls/\d+/comments/\d+/replies\z}, %w[body]]
}.freeze

GH_OPTIONS_FIRST = "gh options go after the subcommand; only gh pr and gh issue take -R/--repo before it."

# The gh actions that only read, in any group. Any other gh write the gate doesn't check is refused.
GH_READS = %w[view list status checks diff checkout watch download].freeze

GH_UNCHECKED = "gh reads (view, list, status, checks, diff, watch, download) are allowed; search through " \
               "gh issue list --search, gh pr list --search or gh api search/…. #{GITHUB_WRITES}"

# The only flags a gh api read may use: these take a value, attached or next.
GH_API_READ_VALUES = %w[-H --header -q --jq -t --template -p --preview --cache --hostname].freeze
GH_API_READ_SWITCHES = %w[-i --include --paginate --slurp].freeze

BOT_PUSH = "In a bot review, a push needs a ready review of the commit being pushed: " \
           "run the reviewer with the Agent tool on the committed fix, then push."

BOT_PUSH_PLAIN = "In a bot review, only HEAD goes, to the PR's own branch: push with a plain `git push`, " \
                 "no refspec or flag, and give git no option but -C <dir>."

READY = "Marking the PR ready needs a ready 'full diff' review that covers the pushed commit: " \
        "run the reviewer with the Agent tool on the pushed files, then try again."

# Reads a shell line; keeps no state.
module Shell
  module_function

  def lone_issue_create?(command)
    words, *rest = commands(command, nested: false)
    rest.empty? && words && File.basename(words.first) == "gh" && skip_options(words.drop(1), %w[-R --repo]).first(2) == %w[issue create]
  end

  # A lone gh api POST with fields to repos/{owner}/{repo}/issues and no read
  # flag but -H, so what it prints is the created issue's JSON, unfiltered.
  def lone_api_issue_create?(command)
    words, *rest = commands(command, nested: false)
    return false unless rest.empty? && words && File.basename(words.first) == "gh" && words[1] == "api"

    call = gh_api_call(words.drop(2))
    !call.nil? && call[:method].to_s.upcase.then { _1.empty? || _1 == "POST" } && !call[:fields].empty? &&
      call[:endpoints].size == 1 && call[:endpoints].first[THIS_REPO_ENDPOINT, 1] == "issues" &&
      call[:reads].all? { _1.match?(/\A(-H|--header)/) }
  end

  # A gh api call's method (nil when not given), endpoints, fields as
  # [key, value] and read flags' names; nil when it has a flag the gate doesn't read,
  # or a grouped one.
  def gh_api_call(args)
    args = args.dup
    call = { method: nil, endpoints: [], fields: [], reads: [] }
    while (arg = args.shift)
      if !arg.start_with?("-") then call[:endpoints] << arg
      elsif GH_API_READ_VALUES.include?(arg)
        call[:reads] << arg
        args.shift
      elsif GH_API_READ_SWITCHES.include?(arg) || GH_API_READ_VALUES.include?(arg[/\A(--[\w-]+(?==)|-\w(?=.))/])
        call[:reads] << arg
      elsif %w[-X --method].include?(arg) then call[:method] = args.shift.to_s
      elsif (value = arg[/\A(?:-X|--method=)(.+)/, 1]) then call[:method] = value
      elsif %w[-f -F --field --raw-field].include?(arg) then call[:fields] << args.shift.to_s.split("=", 2)
      elsif (value = arg[/\A(?:-[fF]|--field=|--raw-field=)(.+)/, 1]) then call[:fields] << value.split("=", 2)
      else return nil
      end
    end
    call
  end

  # Each command in a shell line, as its words: the line's own, then those it
  # runs through $(…), backticks or a heredoc fed to a shell, which bash runs
  # inside double quotes too. nested: false gives only the line's own, whose
  # output is what it prints.
  def commands(command, nested: true)
    top, inner, = scan(command)
    top_level(top) + (nested ? inner.flat_map { commands(_1) } : [])
  end

  SHELLS = %w[bash sh zsh].freeze
  HEREDOC = /\G<<-?[ \t]*((?:'[^'\n]*'|"[^"\n]*"|\\.|[^\s;&|<>()'"\\])+)/

  # Reads text from start as bash does: the line with comments dropped, each
  # $(…) and backtick replaced by _ and each heredoc body by <<HEREDOC; the
  # commands those run; and where it stopped, at the ) closing a $(…) when
  # inner. In a heredoc body (body:) only $(…) and backticks count.
  def scan(text, start = 0, inner: false, body: false)
    line = +""
    nested = []
    heredocs = []
    double = false
    word_start = true
    depth = 0
    i = start
    while i < text.size
      c = text[i]
      if c == "\\"
        line << text[i, 2]
        i += 2
        word_start = false
        next
      elsif text[i, 2] == "$("
        _, _, close = scan(text, i + 2, inner: true)
        nested << text[(i + 2)...close]
        line << "_"
        i = close + 1
        word_start = false
        next
      elsif c == "`"
        close = closing_backtick(text, i)
        # Inside backticks, bash drops the \ before \, ` and $.
        nested << text[(i + 1)...close].gsub(/\\([\\`$])/, '\1')
        line << "_"
        i = close + 1
        word_start = false
        next
      elsif body || double
        double = false if c == '"' && !body
        line << c
        i += 1
        next
      elsif c == "#" && word_start
        i = text.index("\n", i) || text.size
        next
      elsif c == "'"
        close = text.index("'", i + 1) || i
        line << text[i..close]
        i = close + 1
        word_start = false
        next
      elsif (i.zero? || text[i - 1] != "<") && (open = text.match(HEREDOC, i))
        command = unwrap(line[/[^;&|\n(]*\z/].split).first.to_s
        heredocs << { word: open[1], shell: SHELLS.include?(File.basename(command)) }
        line << "<<HEREDOC"
        i = open.end(0)
        word_start = false
        next
      elsif c == "\n" && heredocs.any?
        line << c
        i = heredoc_bodies(text, i + 1, heredocs, nested)
        heredocs.clear
        word_start = true
        next
      elsif inner && c == ")" && depth.zero?
        return [line, nested, i]
      end

      double = true if c == '"'
      depth += 1 if c == "("
      depth -= 1 if c == ")"
      word_start = c.match?(/[\s;&|()]/)
      line << c
      i += 1
    end
    [line, nested, text.size]
  end

  # Reads each heredoc's body from i, in order, adding the commands it runs
  # to nested; returns where the line after the last body starts. Bash runs a
  # body fed to a shell, and $(…) and backticks in one whose word is unquoted.
  def heredoc_bodies(text, i, heredocs, nested)
    heredocs.each do |heredoc|
      word = heredoc[:word].gsub(/\\(.)|['"]/) { $1.to_s }
      ending = text.match(/^[ \t]*#{Regexp.escape(word)}[ \t]*$/, i)
      body = text[i...(ending ? ending.begin(0) : text.size)]
      if heredoc[:shell] then nested << body
      elsif !heredoc[:word].match?(/['"\\]/) then nested.concat(scan(body, body: true)[1])
      end
      i = ending ? ending.end(0) : text.size
    end
    i
  end

  def closing_backtick(text, open)
    j = open + 1
    j += text[j] == "\\" ? 2 : 1 while j < text.size && text[j] != "`"
    j
  end

  # Each command in a line with no substitutions left, as its words.
  def top_level(text)
    text = text.gsub(/(['"])([\w.,\/=@{}\[\]-]+)\1/, '\2')
    # Other quoted words become _, keeping a leading flag, as "--field=body=two words",
    # so -H'Accept: x' stays one word. Empty quotes stay, to be removed below.
    blank = ->(flag, rest) { "#{flag}#{rest.empty? ? "''" : "_"}" }
    text = text.gsub(/'(-[\w-]*=?)?([^']*)'/) { blank.($1, $2) }.gsub(/"(-[\w-]*=?)?((?:\\.|[^"\\])*)"/) { blank.($1, $2) }
    # Join unescaped line continuations before splitting commands.
    text = text.gsub(/(?<!\\)((?:\\\\)*)\\\n/, '\1')
    # Backslashes and empty quotes stuck to a word hide it, as ''-XPUT or \-XPUT.
    text = text.delete("\\").gsub(/(?<=\S)(?:''|"")|(?:''|"")(?=\S)/, "")
    text.split(/&&|\|\||[;|\n&()]/).map(&:split).map { unwrap(_1) }.reject(&:empty?)
  end

  # Drops leading VAR=value, env, time, nice, command and bundle exec.
  def unwrap(words)
    words = words.drop(1) while words.first&.match?(/\A\w+=/) || %w[env time nice command nohup].include?(words.first)
    words = words.drop(2) if words[0] == "bundle" && words[1] == "exec"
    words
  end

  # Skips a CLI's own options before its subcommand, such as git -C dir.
  def skip_options(args, with_value)
    args = args.dup
    while args.first&.start_with?("-")
      flag = args.shift
      args.shift if with_value.include?(flag)
    end
    args
  end
end

class Gate
  # The commit whose failed jobs this call re-runs, to record once it's allowed.
  attr_reader :rerun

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

  def github(name, input)
    return nil if name.match?(GITHUB_READ)
    resolving = name == "resolve_review_thread" || (name == "pull_request_review_write" && input["method"] == "resolve_thread")
    return MERGE if name.match?(/merge|review/i) && name != "add_reply_to_pull_request_comment" && !resolving
    return "Only the main session writes to GitHub. #{GITHUB_WRITES}" unless main_session?
    return "No active flow on this branch. #{GITHUB_WRITES}" unless @ledger&.active?

    case name
    when "create_pull_request" then input["draft"] == true ? nil : ready_pr
    when "update_pull_request" then input["draft"] == false ? ready_pr : nil
    when "add_reply_to_pull_request_comment" then nil
    when "resolve_review_thread" then fixed_thread(input["threadID"].to_s)
    when "pull_request_review_write" then fixed_thread(input["threadId"].to_s)
    when "actions_run_trigger"
      input["method"] == "rerun_failed_jobs" ? rerun_failed("#{input['owner']}/#{input['repo']}", input["run_id"].to_s) : RERUN_ONLY
    when "issue_write"
      if input["method"] == "create"
        Array(input["labels"]).include?("ai-agent") ? nil : NEEDS_AI_LABEL
      else
        editable_issue?(input["issue_number"]) ? nil : "Only issue ##{@ledger.issue} and issues this flow created can be edited. #{GITHUB_WRITES}"
      end
    when "add_issue_comment" then nil
    else GITHUB_WRITES
    end
  end

  # Shell commands are checked only for commits and pushes, gh writes and the
  # commands config denies. Heredocs with a quoted delimiter and quoted
  # strings are literal text, so a message that mentions a command isn't one,
  # but a command in $(…) or backticks is checked, even inside double quotes.
  # A quoted single word, like --label "ai-agent", is unquoted.
  def bash(command)
    Shell.commands(command).each do |words|
      reason = segment(words)
      return reason if reason
    end
    nil
  end

  private

  # Allows one re-run of the failed jobs per pushed commit.
  def rerun_failed(repo, id)
    return RERUN_ONLY unless id.match?(/\A\d+\z/)

    pushed = Git.pushed_commit
    commit = GitHub.run_commit(repo, id)
    return "Run #{id} is for commit #{commit.to_s[0, 7]}, not this branch's pushed commit; only its runs can be re-run." unless pushed && commit == pushed
    return "The failed jobs of #{commit[0, 7]} were already re-run once; another re-run is the maintainer's. Tell the maintainer." if @ledger.reruns.include?(commit) || @rerun == commit

    @rerun = commit
    nil
  rescue GitHub::Unreachable => e
    "Couldn't check run #{id} on GitHub (#{e.message}), so it isn't re-run."
  end

  # A thread on this branch's PR, answered by the signed-in account with a
  # commit on the pushed branch and not on main.
  def fixed_thread(id)
    data = GitHub.thread(id)
    thread = data["node"] || {}
    return "Thread #{id} isn't on this branch's PR, so it can't be resolved." unless thread.dig("pullRequest", "headRefName") == @branch

    login = data.dig("viewer", "login")
    replies = thread.dig("comments", "nodes").to_a.select { _1.dig("author", "login") == login }
    return nil if replies.any? { |reply| reply["body"].to_s.scan(/\b\h{7,40}\b/).any? { Git.pushed_fix?(_1.downcase) } }

    "Thread #{id} has no reply from #{login} naming a commit on this PR's pushed branch (and not on main), so it " \
      "can't be resolved. Reply on the thread with the commit that fixes it, then resolve it."
  rescue GitHub::Unreachable => e
    "Couldn't check thread #{id} on GitHub (#{e.message}), so it isn't resolved. Sessions without GraphQL can't " \
      "resolve threads: reply on the thread with the commit that fixes it, if it has none yet, and leave it for " \
      "the maintainer to resolve."
  end

  # The flow's own issue, or one it created.
  def editable_issue?(number)
    number = number.to_i
    (!@ledger.issue.nil? && number == @ledger.issue) || @ledger.created_issues.include?(number)
  end

  # The session's own scratchpad: /tmp/claude-<uid>/<project>/<session id>/scratchpad/.
  def scratchpad?(full)
    return false if @session.empty?

    full.match?(%r{\A(/private)?/tmp/claude-#{Process.uid}/[^/]+/#{Regexp.escape(@session)}/scratchpad/})
  end

  def ready_pr
    return "The reviewer hasn't finished; wait for its report." if @ledger.data["pending"]

    review = @ledger.last_full_diff
    pushed = Git.pushed_commit
    return nil if review && review["verdict"] == "ready" && pushed && Git.commit_tree(pushed) == review["tree"]

    READY
  end

  # The last verdict is ready, on HEAD's files.
  def reviewed_head
    review = @ledger.data["verdicts"].last
    review && review["verdict"] == "ready" && Git.commit_tree("HEAD") == review["tree"] ? nil : BOT_PUSH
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
    return BOT_PUSH_PLAIN if @ledger&.bot_review? && !only_dir_options?(words)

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
      return BOT_PUSH_PLAIN if @ledger&.bot_review? && ![[], ["origin"]].include?(args.drop(1))
      return reviewed_head if @ledger&.bot_review?
    end
    nil
  end

  # git's options before the subcommand are only -C <dir>: any other, such as
  # -c or --git-dir, could change what a command does or which it runs.
  def only_dir_options?(words)
    words = words.drop(2) while words.first == "-C"
    !words.first.to_s.start_with?("-")
  end

  def gh(args)
    group, action, *rest = Shell.skip_options(args, %w[-R --repo])
    if group && args.first.start_with?("-") && !%w[pr issue].include?(group)
      return args.include?("api") ? GH_API_WRITES : GH_OPTIONS_FIRST
    end
    return MERGE if group == "pr" && %w[merge review].include?(action)
    return gh_api([action, *rest].compact) if group == "api"
    return GH_OPTIONS_FIRST if !%w[pr issue].include?(group) && action.to_s.start_with?("-")
    return nil if group.nil? || GH_READS.include?(action)
    return GH_UNCHECKED unless %w[pr issue].include?(group) || [group, action] == %w[run rerun]
    return "Only the main session writes to GitHub. #{GITHUB_WRITES}" unless main_session?
    return "No active flow on this branch. #{GITHUB_WRITES}" unless @ledger&.active?

    if group == "run"
      id = (rest - ["--failed"]).first.to_s
      return RERUN_ONLY unless rest.size == 2 && rest.include?("--failed")

      return rerun_failed("{owner}/{repo}", id)
    elsif group == "pr"
      return ready_pr if action == "ready" || (action == "create" && !rest.intersect?(%w[--draft -d]))
      return nil if %w[create edit comment].include?(action)
    elsif action == "create"
      return ai_agent_label?(rest) ? nil : NEEDS_AI_LABEL
    elsif action == "comment" || (action == "edit" && editable_issue?(rest.find { _1.match?(/\A#?\d+\z/) }.to_s.delete_prefix("#")))
      return nil
    end
    GITHUB_WRITES
  end

  # gh api is a GET unless given a method, fields or a body. Besides the read
  # flags, only a method and fields are read; any other flag, or a grouped
  # one, is refused. Without a method or fields it's a read.
  def gh_api(args)
    call = Shell.gh_api_call(args)
    return GH_API_WRITES if call.nil?
    return nil if call[:method].nil? && call[:fields].empty?

    gh_api_write((call[:method] || "POST").upcase, call)
  end

  # The writes gh pr and gh issue would make, with the same checks.
  def gh_api_write(method, call)
    endpoints, fields = call.values_at(:endpoints, :fields)
    path = endpoints.first.to_s[THIS_REPO_ENDPOINT, 1].to_s
    keys = fields.map(&:first)
    kind, = GH_API_ALLOWED.find do |_, (verb, pattern, allowed)|
      method == verb && path.match?(pattern) && !keys.empty? && (keys - allowed).empty?
    end
    return GH_API_WRITES if kind.nil? || endpoints.size != 1
    return "Only the main session writes to GitHub. #{GITHUB_WRITES}" unless main_session?
    return "No active flow on this branch. #{GITHUB_WRITES}" unless @ledger&.active?

    values = ->(key) { fields.select { _1.first == key }.map { _1[1] } }
    case kind
    when :pr_create then values.("draft").then { !_1.empty? && _1.all?("true") } ? nil : ready_pr
    when :issue_create
      # A valueless labels[] or -F labels[]=null empties the array gh sends.
      labels = values.("labels[]")
      return NEEDS_AI_LABEL unless labels.include?("ai-agent") && labels.none? { _1.nil? || _1 == "null" }

      # Its output must be the created issue's JSON, for the hook to record it.
      call[:reads].all? { _1.match?(/\A(-H|--header)/) } ? nil : GH_API_WRITES
    when :issue_edit
      number = path[/\d+/]
      editable_issue?(number) ? nil : "Only issue ##{@ledger.issue} and issues this flow created can be edited. #{GITHUB_WRITES}"
    end
  end

  # True when a --label or -l value, comma-separated or not, names ai-agent.
  def ai_agent_label?(args)
    args.each_cons(2).any? { |flag, value| %w[--label -l].include?(flag) && value.split(",").include?("ai-agent") }
  end
end

# ---------------------------------------------------------------------------
# The Slack ping when Claude stops. Cloud sessions fire Stop twice a few
# seconds apart, so a ping within DEBOUNCE seconds of the last is skipped.

DEBOUNCE = 90
SLACK_MARKER = "/tmp/flow-gate/slack-#{Digest::SHA1.hexdigest(ROOT)}"

def notify_slack
  url = ENV["SLACK_WEBHOOK_URL"].to_s
  return if url.empty?
  return if File.exist?(SLACK_MARKER) && Time.now - File.mtime(SLACK_MARKER) < DEBOUNCE

  uri = URI(url)
  response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
                                                 open_timeout: 5, read_timeout: 5, write_timeout: 5) do |http|
    http.post(uri.request_uri, JSON.generate({ text: waiting_text(Git.branch) }), "Content-Type" => "application/json")
  end
  return unless response.is_a?(Net::HTTPSuccess)

  FileUtils.mkdir_p(File.dirname(SLACK_MARKER))
  FileUtils.touch(SLACK_MARKER)
rescue StandardError
  nil
end

# What Claude is waiting on: "<feature> #<issue> · <phase>: needs a reply".
def waiting_text(branch)
  ledger = Ledger.load(branch)
  return "#{branch}: needs a reply" unless ledger&.active?

  phase = ledger.approved?("draft") ? "interaction" : "draft"
  issue = ledger.issue ? " ##{ledger.issue}" : ""
  "#{ledger.data['feature']}#{issue} · #{phase}: needs a reply"
end

# ---------------------------------------------------------------------------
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

# ---------------------------------------------------------------------------

input = {}
begin
  input = JSON.parse($stdin.read)
  unless REMOTE
    Local.handle(input)
    exit 0
  end
  if input["hook_event_name"] == "Stop"
    notify_slack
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
