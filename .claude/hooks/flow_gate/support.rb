# frozen_string_literal: true

# What every part of the gate uses: the config, git, the ledger and replies to
# Claude Code.

require "json"
require "time"
require "open3"
require "uri"
require "tmpdir"
require "digest"
require "fileutils"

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
      "approvals" => [], "verdicts" => [], "pending" => nil, "created_issues" => [], "log" => []
    })
  end

  def initialize(path, data)
    @path = path
    @data = data
  end

  def active? = data["active"] == true
  def issue = data["issue"]
  def approved?(name) = data["approvals"].any? { _1["name"] == name }
  def created_issues = data.fetch("created_issues", [])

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
