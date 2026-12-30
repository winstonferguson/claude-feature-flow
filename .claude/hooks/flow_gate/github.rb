# frozen_string_literal: true

# What agents may do on GitHub, by its MCP tools, gh or gh api.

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

  # The number of a PR from the branch, open or not, or nil. gh fills in
  # {owner} and {repo} from the folder's remote.
  def pull_request(branch)
    api("repos/{owner}/{repo}/pulls?state=all&head={owner}:#{URI.encode_www_form_component(branch)}").first&.fetch("number")
  end
end

MERGE = "Merging, approving and resolving threads are the maintainer's steps; agents never do them."

# GitHub tools that only read, such as get_me, list_commits, pull_request_read
# or actions_list.
GITHUB_READ = /\A(get|list|search)(_|\z)|_read\z|\Aactions_(get|list)\z/i

GITHUB_WRITES = "Agents may comment on any issue, edit the flow's own issue and the issues the flow created, " \
                "create issues labelled ai-agent, open a draft PR, update the PR and reply on its review threads; " \
                "nothing else on GitHub. CI re-runs are the maintainer's: ask for one."

NEEDS_AI_LABEL = "A new issue needs the ai-agent label. #{GITHUB_WRITES}"

GH_API_WRITES = "This gh api write is refused, as the gate can't check it. The gh api writes allowed are those " \
                "gh pr and gh issue make, for sessions without GraphQL: POST repos/{owner}/{repo}/pulls with " \
                "-F draft=true; PATCH .../pulls/<n> with title or body; POST .../issues with -f labels[]=ai-agent " \
                "(with no read flag but -H, so the hook can record the issue as the flow's); " \
                "PATCH .../issues/<n> with title or body, for the flow's issues; POST .../issues/<n>/comments with body; " \
                "POST .../pulls/<n>/comments/<id>/replies with body. Write the endpoint with the {owner}/{repo} " \
                "placeholders, so gh fills in this repository. " \
                "Give each field as its own -f or -F key=value with the key outside any quotes (a long body as " \
                "-F body=@<file>); no --input. Other writes go through the GitHub MCP tools or gh subcommands " \
                "(gh pr, gh issue). gh api reads (an endpoint with --jq, --header, --paginate " \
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

READY = "Marking the PR ready needs a ready 'full diff' review that covers the pushed commit: " \
        "run the reviewer with the Agent tool on the pushed files, then try again."

# The GitHub checks, as part of Gate. Each returns a reason to refuse, or nil.
module GitHubRules
  def github(name, input)
    return nil if name.match?(GITHUB_READ)
    return MERGE if name.match?(/merge|review/i) && name != "add_reply_to_pull_request_comment"
    return "Only the main session writes to GitHub. #{GITHUB_WRITES}" unless main_session?
    return "No active flow on this branch. #{GITHUB_WRITES}" unless @ledger&.active?

    case name
    when "create_pull_request" then input["draft"] == true ? nil : ready_pr
    when "update_pull_request" then input["draft"] == false ? ready_pr : nil
    when "add_reply_to_pull_request_comment" then nil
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

  private

  # The flow's own issue, or one it created.
  def editable_issue?(number)
    number = number.to_i
    (!@ledger.issue.nil? && number == @ledger.issue) || @ledger.created_issues.include?(number)
  end

  def ready_pr
    return "The reviewer hasn't finished; wait for its report." if @ledger.data["pending"]

    review = @ledger.last_full_diff
    pushed = Git.pushed_commit
    return nil if review && review["verdict"] == "ready" && pushed && Git.commit_tree(pushed) == review["tree"]

    READY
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
    return GH_UNCHECKED unless %w[pr issue].include?(group)
    return "Only the main session writes to GitHub. #{GITHUB_WRITES}" unless main_session?
    return "No active flow on this branch. #{GITHUB_WRITES}" unless @ledger&.active?

    if group == "pr"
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
