# frozen_string_literal: true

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
