# frozen_string_literal: true

# Tests for flow_gate.rb. Each test builds a throwaway git repo with this
# repo's .claude/ hooks and config, then feeds the script hook events the way
# Claude Code would. Run: ruby .claude/hooks/flow_gate_test.rb

require "minitest/autorun"
require "json"
require "open3"
require "tmpdir"
require "fileutils"
require "socket"
require "digest"

class FlowGateTest < Minitest::Test
  SOURCE = File.expand_path("..", __dir__) # this repo's .claude/
  SCRIPT = File.join(SOURCE, "hooks", "flow_gate.rb")

  def setup
    @remote = "true"
    @repo = Dir.mktmpdir("flow-repo")
    FileUtils.mkdir_p(File.join(@repo, ".claude", "flow"))
    FileUtils.cp(File.join(SOURCE, "flow", "config.json"), File.join(@repo, ".claude", "flow"))
    write("app/models/part.rb", "class Part; end\n")
    write("test/models/part_test.rb", "# test\n")
    FileUtils.cp(File.join(SOURCE, "..", ".gitignore"), @repo)
    git("init", "--quiet", "--initial-branch=main")
    git("config", "user.email", "test@example.com")
    git("config", "user.name", "Test")
    git("add", "-A")
    git("commit", "--quiet", "-m", "Initial")
    fake_gh!
  end

  def teardown = FileUtils.rm_rf([@repo, @origin, @bin, slack_marker].compact)

  # --- helpers -------------------------------------------------------------

  def git(*args) = Open3.capture2e("git", "-C", @repo, *args).first.strip

  def write(path, content)
    full = File.join(@repo, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, content)
  end

  SESSION = "5f1c2d3e-0a1b-4c2d-9e8f-123456789abc"

  def hook(event, fields = {}, env = {})
    input = { "hook_event_name" => event, "session_id" => SESSION, "cwd" => @repo }.merge(fields)
    env = { "CLAUDE_PROJECT_DIR" => @repo, "CLAUDE_CODE_REMOTE" => @remote, "PATH" => "#{@bin}:#{ENV['PATH']}" }.merge(env)
    out, err, status = Open3.capture3(env, "ruby", SCRIPT, stdin_data: JSON.generate(input))
    flunk("hook crashed: #{err}") unless status.success?
    out.strip.empty? ? {} : JSON.parse(out)
  end

  def say(text) = hook("UserPromptSubmit", "prompt" => text).dig("hookSpecificOutput", "additionalContext").to_s

  def pre(tool, tool_input, agent: nil, session: SESSION)
    fields = { "tool_name" => tool, "tool_input" => tool_input, "session_id" => session }
    fields.merge!("agent_id" => "a1", "agent_type" => agent) if agent
    output = hook("PreToolUse", fields)
    output.dig("hookSpecificOutput", "permissionDecision") == "deny" ? output.dig("hookSpecificOutput", "permissionDecisionReason") : :allowed
  end

  def edit(path, agent: nil) = pre("Edit", { "file_path" => File.join(@repo, path), "old_string" => "a", "new_string" => "b" }, agent: agent)
  def bash(command, agent: nil, session: SESSION) = pre("Bash", { "command" => command }, agent: agent, session: session)
  def github(tool, tool_input = {}, agent: nil) = pre("mcp__github__#{tool}", tool_input, agent: agent)
  def write_file(path, agent: nil) = pre("Write", { "file_path" => path, "content" => "notes" }, agent: agent)

  # A tool call returning, as PostToolUse sees it.
  def ran(tool, tool_input, response) = hook("PostToolUse", "tool_name" => tool, "tool_input" => tool_input, "tool_response" => response)

  # The flow creating an issue with the MCP tool, which answers with its URL.
  def creates_issue(number)
    ran("mcp__github__issue_write", { "method" => "create", "title" => "Split off", "labels" => ["ai-agent"] },
        [{ "type" => "text", "text" => JSON.generate({ "id" => "I_kw#{number}", "url" => "https://github.com/owner/repo/issues/#{number}" }) }])
  end

  def scratchpad(session = SESSION, base: "/tmp") = "#{base}/claude-#{Process.uid}/-tmp-flow-repo/#{session}/scratchpad"

  # The coordinator's Agent call returning with the agent's reply.
  def returns(agent, response)
    hook("PostToolUse", "tool_name" => "Agent", "tool_input" => { "subagent_type" => agent, "prompt" => "go" },
                        "tool_response" => response)
  end

  def review(verdict, checked)
    returns("reviewer", [{ "type" => "text", "text" => "Verdict: #{verdict}" },
                         { "type" => "text", "text" => "Checked: #{checked}\n\nFindings:\n1. none" }])
  end

  # The coordinator launching the reviewer in the background; its transcript
  # goes to an output file, as the platform writes it.
  def launch_reviewer(id = "a1")
    @output = File.join(@repo, ".git", "reviewer-#{id}.jsonl")
    transcript([{ "type" => "user", "message" => { "role" => "user", "content" => "Review the slice." } }])
    returns("reviewer", { "isAsync" => true, "status" => "async_launched", "agentId" => id,
                          "description" => "Review", "prompt" => "go", "outputFile" => @output })
  end

  def transcript(entries) = File.write(@output, entries.map { JSON.generate(_1) }.join("\n") + "\n")

  def tool_use(id, name, input) = { "type" => "assistant", "message" => { "role" => "assistant", "stop_reason" => "tool_use", "content" => [
    { "type" => "text", "text" => "Working." }, { "type" => "tool_use", "id" => id, "name" => name, "input" => input }
  ] } }

  def tool_result(id, text) = { "type" => "user", "message" => { "role" => "user", "content" => [
    { "type" => "tool_result", "tool_use_id" => id, "content" => text }
  ] } }

  # The reviewer still reading, then, with a report, handing it back.
  def reviewer_runs(report = nil)
    entries = [{ "type" => "user", "message" => { "role" => "user", "content" => "Review the slice." } },
               tool_use("t1", "Read", { "file_path" => "app/models/part.rb" }), tool_result("t1", "class Part")]
    entries += [tool_use("t2", "SubagentHandback", { "message" => report }), tool_result("t2", "Report delivered to your caller")] if report
    transcript(entries)
  end

  # The reviewer's last turn as the platform writes it: a thinking line, then
  # a text line. "end_turn" ends the run; "tool_use" means a tool call follows.
  def reviewer_answers(text, stop_reason: "end_turn")
    turn = [{ "type" => "thinking", "thinking" => "Writing it up." }, { "type" => "text", "text" => text }].map do |block|
      { "type" => "assistant", "message" => { "role" => "assistant", "content" => [block], "stop_reason" => stop_reason } }
    end
    transcript([{ "type" => "user", "message" => { "role" => "user", "content" => "Review the slice." } },
                tool_use("t1", "Read", { "file_path" => "app/models/part.rb" }), tool_result("t1", "class Part")] + turn)
  end

  def ledger = JSON.parse(File.read(File.join(@repo, ".claude/flow/ledgers", "#{git('branch', '--show-current').gsub('/', '--')}.json")))

  def start! = say("start feature duplicate-invoice #92")

  def commit!(message = "work")
    git("add", "-A")
    assert_equal :allowed, bash("git commit -m #{message.inspect}")
    git("commit", "--quiet", "-m", message)
  end

  def push!
    @origin = Dir.mktmpdir("flow-origin")
    git("init", "--quiet", "--bare", @origin)
    git("remote", "add", "origin", @origin)
    git("push", "--quiet", "-u", "origin", "HEAD")
  end

  # A feature with one built slice, committed and pushed.
  def drafted!
    start!
    write("app/models/part.rb", "class Part; def dup; end; end\n")
    commit!("Slice")
    push!
  end

  # A fake gh first on the hook's PATH. It answers gh api lookups of Actions
  # runs, review threads and a branch's PRs from @github, and fails as gh does
  # when GitHub can't be reached or doesn't know the run or thread.
  FAKE_GH = <<~'RUBY'
    #!/usr/bin/env ruby
    require "json"
    require "uri"
    dir = File.dirname(__FILE__)
    abort "error connecting to api.github.com" if File.exist?(File.join(dir, "offline"))
    github = JSON.parse(File.read(File.join(dir, "github.json")))
    abort "fake gh: only gh api is faked" unless ARGV.first == "api"
    if ARGV[1] == "graphql"
      id = ARGV.grep(/\Aid=/).first.to_s.delete_prefix("id=")
      thread = github["threads"][id] or abort "gh: Could not resolve to a node with the global id of '#{id}'"
      puts JSON.generate({ "data" => { "viewer" => { "login" => github["login"] }, "node" => thread } })
    elsif (head = ARGV[1].to_s[%r{\Arepos/\{owner\}/\{repo\}/pulls\?state=all&head=\{owner\}:(.+)\z}, 1])
      puts JSON.generate(github.fetch("prs", {}).fetch(URI.decode_www_form_component(head), []).map { { "number" => _1 } })
    else
      run = github["runs"][ARGV[1].to_s[%r{/actions/runs/(\d+)\z}, 1].to_s] or abort "gh: Not Found (HTTP 404)"
      puts JSON.generate(run)
    end
  RUBY

  def fake_gh!
    @bin = Dir.mktmpdir("fake-gh")
    File.write(File.join(@bin, "gh"), FAKE_GH)
    FileUtils.chmod("+x", File.join(@bin, "gh"))
    @github = { "login" => "flow-bot", "runs" => {}, "threads" => {} }
    github_knows!
  end

  def github_knows! = File.write(File.join(@bin, "github.json"), JSON.generate(@github))
  def github_unreachable! = FileUtils.touch(File.join(@bin, "offline"))

  # An Actions run on GitHub for the commit.
  def run_on_github(id, sha)
    @github["runs"][id.to_s] = { "id" => id, "head_sha" => sha, "status" => "completed", "conclusion" => "failure" }
    github_knows!
  end

  # A review thread on GitHub: a reviewer's comment, then the replies, as [login, body].
  def thread_on_github(id, replies = [], branch: "feature/duplicate-invoice")
    comments = [["coderabbitai", "This loses the copy's name."], *replies].map { { "author" => { "login" => _1 }, "body" => _2 } }
    @github["threads"][id] = { "isResolved" => false, "pullRequest" => { "number" => 3, "headRefName" => branch },
                               "comments" => { "nodes" => comments } }
    github_knows!
  end

  # A PR on GitHub from the branch.
  def pr_on_github(number, branch)
    (@github["prs"] ||= {})[branch] = [number]
    github_knows!
  end

  def rerun(run_id, method: "rerun_failed_jobs", agent: nil) =
    github("actions_run_trigger", { "method" => method, "owner" => "owner", "repo" => "repo", "run_id" => run_id }, agent: agent)

  def resolve(thread, agent: nil) = github("resolve_review_thread", { "threadID" => thread }, agent: agent)

  # --- size ----------------------------------------------------------------

  # The gate only shrinks: when a change makes it shorter, lower this to match.
  MAX_LINES = 1168

  def test_the_gate_stays_within_its_size_cap
    lines = File.foreach(SCRIPT).count
    assert_operator lines, :<=, MAX_LINES, "flow_gate.rb is #{lines} lines, over its cap of #{MAX_LINES}. Cut a rule; don't raise the cap."
  end

  # --- local sessions ------------------------------------------------------

  def test_local_sessions_are_only_checked_for_where_commits_land
    @remote = nil
    assert_equal :allowed, edit("app/models/part.rb")
    assert_equal :allowed, bash("git push origin HEAD:main")
    assert_equal "", say("hello")
    assert_match(/commits go on this work's own branch/, say("start feature duplicate-invoice #92"))
    assert_equal "main", git("branch", "--show-current")
  end

  def test_local_commit_on_main_is_refused
    @remote = nil
    assert_match(/No commits on main. Make this work's own branch: .*git switch -c <branch> origin\/main/,
                 bash("git add -A && git -C . commit -m work"))
    assert_match(/No commits on main/, bash("bash <<'EOF'\ngit commit -m work\nEOF"))
  end

  def test_local_session_not_started_commits_on_any_other_branch
    @remote = nil
    git("switch", "--quiet", "-c", "feature/duplicate-invoice")
    pr_on_github(200, "feature/duplicate-invoice")
    assert_equal :allowed, bash("git commit -m work")
  end

  def test_local_started_session_refuses_a_branch_that_has_a_pr
    @remote = nil
    git("switch", "--quiet", "-c", "claude/gallant-fermi")
    pr_on_github(200, "claude/gallant-fermi")
    say("start fix #192")
    assert_match(/claude\/gallant-fermi is PR #200's branch, and this session started new work. Make this work's own branch/,
                 bash("git commit -m fix"))

    git("switch", "--quiet", "-c", "fix/issue-192")
    assert_equal :allowed, bash("git commit -m fix")
  end

  def test_local_started_session_commits_only_on_its_first_commits_branch
    @remote = nil
    say("start fix #258")
    git("switch", "--quiet", "-c", "fix/issue-258")
    assert_equal :allowed, bash("git commit -m one")

    git("switch", "--quiet", "-c", "feature/other")
    assert_match(/This session commits on fix\/issue-258, but the folder is on feature\/other now: .*Tell the maintainer/,
                 bash("git commit -m two"))
    assert_equal :allowed, bash("git commit -m two", session: "another-session")
    git("switch", "--quiet", "fix/issue-258")
    assert_equal :allowed, bash("git commit -m two")
  end

  def test_local_started_session_refuses_its_first_commit_when_github_cant_answer
    @remote = nil
    say("start fix #354")
    git("switch", "--quiet", "-c", "fix/issue-354")
    github_unreachable!
    assert_match(/Couldn't check on GitHub whether fix\/issue-354 has a PR \(error connecting to api.github.com\)/,
                 bash("git commit -m fix"))
  end

  # --- starting and stopping a flow ----------------------------------------

  def test_no_changes_on_main_until_the_maintainer_starts_a_flow
    assert_match(/start feature #<issue>/, edit("app/models/part.rb"))
    assert_match(/no flow on branch 'main'/, say("hello"))
  end

  def test_start_feature_needs_its_issue
    assert_match(/needs its issue, as 'start feature #<issue>'/, say("start feature duplicate-invoice"))
    assert_equal "main", git("branch", "--show-current")
  end

  def test_start_feature_creates_branch_and_an_untracked_ledger
    assert_match(/Flow started by the maintainer. .*for issue #92/, start!)
    assert_equal "feature/duplicate-invoice", git("branch", "--show-current")
    assert_equal [92, true], ledger.values_at("issue", "active")
    assert_empty git("status", "--porcelain")
  end

  def test_start_on_a_session_branch_keeps_that_branch
    git("switch", "--quiet", "-c", "claude/session-123")
    say("start fix broken-upload")

    assert_equal "claude/session-123", git("branch", "--show-current")
    assert_equal ["fix", nil], ledger.values_at("mode", "issue")
    assert_equal :allowed, edit("app/models/part.rb", agent: "builder")
  end

  def test_a_feature_can_start_from_its_issue_number_alone
    assert_match(/Flow started by the maintainer. .*for issue #92/, say("start feature #92"))
    assert_equal "feature/issue-92", git("branch", "--show-current")
  end

  def test_any_typed_name_becomes_a_branch_safe_name
    say("start feature Show each project’s comment count! #92")
    assert_equal "feature/show-each-projects-comment-count", git("branch", "--show-current")
    assert_equal 92, ledger["issue"]
  end

  def test_a_start_with_no_name_or_issue_says_the_form
    assert_match(/Type 'start feature #<issue>' or 'start fix <name>'/, say("start fix"))
    assert_match(/Type 'start feature #<issue>'/, say("start fix !!"))
    assert_equal "main", git("branch", "--show-current")
  end

  def test_start_refused_with_uncommitted_changes
    write("app/models/part.rb", "changed\n")
    assert_match(/uncommitted changes/, say("start feature x #1"))
  end

  def test_a_ledger_from_another_branch_is_no_flow
    start!
    git("switch", "--quiet", "-c", "feature--duplicate-invoice")
    assert_match(/No active flow/, edit("app/models/part.rb", agent: "builder"))
    assert_match(/no flow on branch 'feature--duplicate-invoice'/, say("hello"))
  end

  def test_branches_without_a_ledger_are_locked
    git("switch", "--quiet", "-c", "sneaky")
    assert_match(/No active flow/, edit("app/models/part.rb", agent: "builder"))
    assert_match(/No active flow/, bash("git commit -m x"))
  end

  def test_stop_flow_locks_the_branch
    start!
    assert_match(/Flow stopped by the maintainer/, say("stop flow"))
    assert_match(/No active flow/, edit("app/models/part.rb"))
    assert_match(/is stopped/, say("hello"))
  end

  # --- approvals -----------------------------------------------------------

  def test_approvals_are_recorded_once_and_shown
    assert_match(/no active flow/, say("approve spec"))
    start!
    assert_match(/approve spec: not recorded \(needed only to write db\/migrate/, say("hello"))
    assert_match(/approve spec: recorded/, say("approve spec"))
    assert_match(/already recorded/, say("approve spec"))
    assert_match(/approve draft: recorded/, say("approve draft"))
    assert_equal %w[spec draft], ledger["approvals"].map { _1["name"] }
  end

  # --- file changes --------------------------------------------------------

  def test_app_and_test_files_change_freely_in_a_flow
    start!
    %w[app/models/part.rb test/models/part_test.rb test/system/part_test.rb docs/backlog.md].each do |path|
      assert_equal :allowed, edit(path), path
      assert_equal :allowed, edit(path, agent: "builder"), path
    end
  end

  def test_protected_paths_cant_be_changed
    start!
    %w[.git/config .claude/hooks/flow_gate.rb CLAUDE.md app/CLAUDE.md .github/workflows/ci.yml .env.local
       config/master.key config/credentials.yml.enc].each do |path|
      assert_match(/can't be changed by agents/, edit(path, agent: "builder"), path)
    end
    assert_match(/inside the repository/, edit("../elsewhere.rb"))
  end

  def test_migrations_and_adrs_wait_for_approve_spec
    start!
    %w[db/migrate/20261106_add_copy_to_invoices.rb docs/architecture/0001-invoices.md].each do |path|
      assert_match(/architecture check against the ADRs in docs\/architecture\/.*wait for the maintainer to type 'approve spec'/, edit(path, agent: "builder"), path)
    end
    say("approve spec")
    assert_equal :allowed, edit("db/migrate/20261106_add_copy_to_invoices.rb", agent: "builder")
    assert_equal :allowed, edit("docs/architecture/0001-invoices.md")
  end

  def test_a_commit_with_a_migration_or_adr_written_by_shell_waits_for_approve_spec
    start!
    %w[db/migrate/20261106_add_copy_to_invoices.rb docs/architecture/0001-invoices.md].each do |path|
      write(path, "# by shell\n")
      assert_match(/#{Regexp.escape(path)}.*architecture check against the ADRs in docs\/architecture\/.*'approve spec'/, bash("git add -A && git commit -m copy"), path)
      FileUtils.rm(File.join(@repo, path))
    end
    assert_equal :allowed, bash("git commit -m other")

    # A change to a migration already on the branch, and the only change.
    write("db/migrate/20261101_create_invoices.rb", "# first\n")
    git("add", "-A")
    git("commit", "--quiet", "-m", "an approved migration")
    write("db/migrate/20261101_create_invoices.rb", "# changed by shell\n")
    assert_match(%r{db/migrate/20261101_create_invoices\.rb .*'approve spec'}, bash("git commit -am change"))
    git("checkout", "--", "db/migrate/20261101_create_invoices.rb")

    write("db/migrate/20261106_add_copy_to_invoices.rb", "# by shell\n")
    say("approve spec")
    assert_equal :allowed, bash("git add -A && git commit -m copy")
  end

  def test_the_builder_writes_to_the_sessions_scratchpad
    start!
    ["#{scratchpad}/notes.md", "#{scratchpad(base: '/private/tmp')}/run/log.txt"].each do |path|
      assert_equal :allowed, write_file(path, agent: "builder"), path
    end
    ["#{scratchpad('another-session')}/notes.md", "#{scratchpad}/../../another-session/scratchpad/notes.md",
     "#{scratchpad}-old/notes.md", "/tmp/notes.md"].each do |path|
      assert_match(/inside the repository or the session's scratchpad/, write_file(path, agent: "builder"), path)
    end
    assert_match(/never changes files/, write_file("#{scratchpad}/notes.md", agent: "reviewer"))
  end

  def test_reviewer_never_changes_files
    start!
    assert_match(/never changes files/, edit("app/models/part.rb", agent: "reviewer"))
    assert_match(/Only the main session commits/, bash("git commit -m x", agent: "reviewer"))
    assert_equal :allowed, bash("bin/rails test", agent: "reviewer")
  end

  # --- shell ---------------------------------------------------------------

  def test_commits_need_only_the_main_session_and_a_flow_branch
    start!
    write("app/models/part.rb", "# unreviewed\n")
    commit!("Slice")
    assert_match(/Only the main session commits/, bash("git commit -m x", agent: "builder"))
  end

  def test_no_commits_or_pushes_on_or_to_main
    assert_match(/No commits on main/, bash("git commit -m x"))
    assert_match(/No pushes to main/, bash("git push"))
    start!
    ["git push origin HEAD:main", "git push origin main", "git -C . push -f origin +HEAD:refs/heads/master"].each do |command|
      assert_match(/No pushes to main or master/, bash(command), command)
    end
    ["git push", "git push -u origin feature/duplicate-invoice", "git push -u origin HEAD"].each do |command|
      assert_equal :allowed, bash(command), command
    end
  end

  # A bot-review run on a flow PR's branch, its ledger written by the workflow
  # before Claude starts, as agents can't start flows.
  def bot_review!
    git("switch", "--quiet", "-c", "feature/duplicate-invoice")
    push!
    path = File.join(@repo, ".claude/flow/ledgers/feature--duplicate-invoice.json")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, JSON.generate({
      "feature" => "pr-3", "mode" => "bot review", "branch" => "feature/duplicate-invoice", "issue" => nil, "active" => true,
      "approvals" => [], "verdicts" => [], "pending" => nil, "created_issues" => [], "reruns" => [], "log" => []
    }))
  end

  def test_a_bot_review_pushes_only_a_commit_a_ready_review_covers
    bot_review!
    write("app/models/part.rb", "class Part; def name; end; end\n")
    commit!("Fix")
    pushes = ["git push", "git push origin"]
    pushes.each { assert_match(/run the reviewer with the Agent tool on the committed fix, then push/, bash(_1), "no review: #{_1}") }

    write("app/models/part.rb", "class Part; def name; 1; end; end\n")
    review("ready", "slice")
    git("checkout", "--quiet", "--", ".")
    pushes.each { assert_match(/run the reviewer with the Agent tool/, bash(_1), "ready on another tree: #{_1}") }

    review("ready", "slice")
    pushes.each { assert_equal :allowed, bash(_1), "ready on HEAD: #{_1}" }

    review("fix first", "slice")
    pushes.each { assert_match(/run the reviewer with the Agent tool/, bash(_1), "fix first: #{_1}") }
  end

  def test_a_bot_review_pushes_only_head_to_its_own_branch
    bot_review!
    git("branch", "other")
    write("app/models/part.rb", "class Part; def name; end; end\n")
    commit!("Fix")
    review("ready", "slice")
    [
      "git push origin other:feature/duplicate-invoice",
      "git push origin HEAD~1:feature/duplicate-invoice",
      "git push origin HEAD:other",
      "git push --force",
      "git push -f origin",
      "git push -u origin HEAD",
      "git -c remote.origin.push=other:refs/heads/feature/duplicate-invoice push",
      "git --git-dir .git push origin other:feature/duplicate-invoice",
      "git -c alias.p='push origin other:feature/duplicate-invoice' p"
    ].each { assert_match(/push with a plain `git push`/, bash(_1), _1) }
    ["git push", "git push origin", "git -C . push"].each { assert_equal :allowed, bash(_1), _1 }
  end

  def test_a_feature_flow_pushes_its_branch_by_name
    start!
    assert_equal :allowed, bash("git push origin feature/duplicate-invoice")
  end

  def test_denied_commands
    start!
    assert_match(/kamal isn't allowed/, bash("bin/kamal deploy", agent: "builder"))
    assert_match(/production-console isn't allowed/, bash("FOO=1 bin/production-console"))
  end

  def test_everyday_commands_are_allowed
    start!
    [
      "bin/rails test",
      "bin/rails test test/models/part_test.rb 2>&1 | tail -20",
      "bundle exec rails test:system",
      "RAILS_ENV=test bin/rails db:prepare",
      "bin/rubocop app",
      "git status && git diff --stat",
      "git log --oneline -5",
      "grep -rn 'gh pr merge' app > /dev/null",
      "gh pr view 12",
      "gh issue view 92",
      "gh api repos/x/y",
      "bin/rails generate migration AddCopyToInvoices",
      "git log -1 && cat <<'EOF'\ngh pr merge 3\nEOF"
    ].each do |command|
      assert_equal :allowed, bash(command, agent: "builder"), command
    end
  end

  def test_commit_message_heredoc_is_allowed
    start!
    command = "git commit -m \"$(cat <<'EOF'\nAdd slice\n\nWith `code` and $(stuff) inside.\nEOF\n)\""
    assert_equal :allowed, bash(command)
  end

  def test_merging_nested_in_a_double_quoted_argument_is_refused
    start!
    [
      "gh issue comment 92 --body \"$(gh pr merge 3 --merge)\"",
      "gh issue comment 92 --body \"Don't $(gh pr merge 3)\"",
      "echo \"$(echo ')' ; gh pr merge 3)\"",
      "# don't\ngh issue comment 92 --body \"$(gh pr merge 3)\"",
      "# don't\necho \"$(gh pr merge 3)\"\n# '",
      "cat <<EOF\n'$(gh pr merge 3)'\n# $(gh pr merge 3)\nEOF",
      "cat <<'EOF' | cat; gh pr merge 3\nbody\nEOF",
      "# <<true\ngh pr merge 3\ntrue",
      "cat <<true\"X\"\ntrueX\ngh pr merge 3\ntrue",
      "echo foo\\ #$(gh pr merge 3)",
      "echo \"`echo \\`gh pr merge 3\\``\"",
      "echo \"$(echo \"$(echo \")\")\"; gh pr merge 3)\"",
      "(gh pr merge 3)",
      "cat <(gh pr merge 3)",
      "gh api repos/{owner}/{repo}/issues/92/comments -f body=\"`gh pr merge 3`\""
    ].each do |command|
      assert_match(/never do them/, bash(command), command)
    end
  end

  def test_pushing_to_main_nested_in_a_double_quoted_argument_is_refused
    start!
    ["echo \"$(git push origin HEAD:main)\"", "echo \"`git push origin HEAD:main`\""].each do |command|
      assert_match(/No pushes to main or master/, bash(command), command)
    end
  end

  def test_a_quoted_heredoc_body_mentioning_a_command_is_allowed
    start!
    [
      "gh issue comment 92 --body \"$(cat <<'EOF'\nDon't run gh pr merge 3 or `gh pr merge 3`.\nEOF\n)\"",
      "echo '$(gh pr merge 3)'",
      "cat <<'END-BODY'\n$(gh pr merge 3)\nEND-BODY",
      "cat <<'END BODY'\n$(gh pr merge 3)\nEND BODY",
      "echo ok # $(gh pr merge 3)"
    ].each do |command|
      assert_equal :allowed, bash(command), command
    end
  end

  # --- GitHub --------------------------------------------------------------

  def test_github_reads_are_allowed
    start!
    %w[get_pull_request list_commits search_code pull_request_read issue_read actions_list actions_get get_job_logs].each do |tool|
      assert_equal :allowed, github(tool, {}, agent: "builder"), tool
    end
  end

  def test_merging_and_approving_are_always_refused
    drafted!
    review("ready", "full diff")
    assert_match(/never do them/, github("merge_pull_request", { "pullNumber" => 3 }))
    assert_match(/never do them/, github("pull_request_review_write", { "event" => "APPROVE" }))
    assert_match(/never do them/, pre("mcp__linear__merge_issues", {}, agent: "builder"))
    assert_match(/never do them/, bash("gh -R owner/repo pr merge 3"))
    assert_match(/never do them/, bash("''gh pr merge 3"))
    assert_match(/never do them/, bash("gh pr review 3 --approve"))
  end

  def test_a_draft_pr_opens_without_a_review
    drafted!
    assert_equal :allowed, github("create_pull_request", { "title" => "Duplicate part", "draft" => true })
    assert_equal :allowed, bash("gh pr create --draft --fill")
    assert_equal :allowed, bash("gh pr create \\\n  --draft --title x")
    assert_equal :allowed, github("update_pull_request", { "pullNumber" => 3, "body" => "Criteria" })
    assert_equal :allowed, github("add_reply_to_pull_request_comment", { "pullNumber" => 3, "body" => "Fixed." })
    assert_match(/Only the main session writes to GitHub/, github("create_pull_request", { "draft" => true }, agent: "builder"))
  end

  def test_marking_ready_needs_a_ready_full_diff_review_of_the_pushed_commit
    drafted!
    ready = -> { github("update_pull_request", { "pullNumber" => 3, "draft" => false }) }
    assert_match(/needs a ready 'full diff' review/, ready.call)
    assert_match(/needs a ready 'full diff' review/, github("create_pull_request", { "title" => "x" }))
    assert_match(/needs a ready 'full diff' review/, bash("gh pr ready 3"))
    assert_match(/needs a ready 'full diff' review/, bash("gh pr create --fill"))

    review("ready", "slice")
    assert_match(/needs a ready 'full diff' review/, ready.call)

    write("app/models/part.rb", "# changed\n")
    review("ready", "full diff")
    assert_match(/needs a ready 'full diff' review/, ready.call, "not yet pushed")
    commit!("Fix")
    git("push", "--quiet")
    assert_equal :allowed, ready.call
    assert_equal :allowed, bash("gh pr ready 3")

    review("fix first", "full diff")
    assert_match(/needs a ready 'full diff' review/, ready.call, "a later fix first wins")
  end

  def test_comments_are_allowed_on_any_issue
    start!
    [92, 1, 93].each do |number|
      assert_equal :allowed, github("add_issue_comment", { "issue_number" => number, "body" => "Note" }), number
      assert_equal :allowed, bash("gh issue comment #{number} --body x"), number
    end
    assert_match(/Only the main session writes to GitHub/, github("add_issue_comment", { "issue_number" => 1 }, agent: "builder"))
  end

  def test_only_the_flows_own_issue_can_be_edited
    start!
    assert_equal :allowed, github("issue_write", { "method" => "update", "issue_number" => 92, "body" => "Answers" })
    assert_equal :allowed, bash("gh issue edit 92 --body-file body.md")
    assert_match(/Only issue #92 and issues this flow created can be edited/, github("issue_write", { "method" => "update", "issue_number" => 93 }))
    assert_match(/nothing else on GitHub/, bash("gh issue edit 93 --body x"))
  end

  def test_an_issue_the_flow_created_can_be_edited
    start!
    creates_issue(301)
    ran("Bash", { "command" => "gh issue create --title x --label ai-agent" },
        { "stdout" => "\nCreating issue in owner/repo\n\nhttps://github.com/owner/repo/issues/302\n", "stderr" => "" })
    [301, 302].each do |number|
      assert_equal :allowed, github("issue_write", { "method" => "update", "issue_number" => number, "body" => "Fixed count" }), number
      assert_equal :allowed, bash("gh issue edit #{number} --body x"), number
    end
    assert_equal [301, 302], ledger["created_issues"]
  end

  def test_only_a_lone_create_records_and_only_its_first_url
    start!
    ran("Bash", { "command" => "gh issue create --title x --label ai-agent && gh issue view 303 --json url --jq .url" },
        { "stdout" => "https://github.com/owner/repo/issues/310\nhttps://github.com/owner/repo/issues/303\n" })
    ran("Bash", { "command" => "gh issue create --title x --label ai-agent | cat" }, { "stdout" => "https://github.com/owner/repo/issues/311\n" })
    [303, 310, 311].each do |number|
      assert_match(/Only issue #92 and issues this flow created can be edited/, github("issue_write", { "method" => "update", "issue_number" => number }), number)
    end
    assert_empty ledger.fetch("created_issues", [])

    ran("Bash", { "command" => "gh issue create --title x --label ai-agent --body \"$(cat <<'EOF'\nSee #303.\nEOF\n)\"" },
        { "stdout" => "https://github.com/owner/repo/issues/312\nhttps://github.com/owner/repo/issues/303\n" })
    ran("mcp__github__issue_write", { "method" => "create", "title" => "Split off", "labels" => ["ai-agent"] },
        [{ "type" => "text", "text" => JSON.generate({ "url" => "https://github.com/owner/repo/issues/313", "body" => "https://github.com/owner/repo/issues/303" }) }])
    assert_equal [312, 313], ledger["created_issues"]
  end

  def test_issues_not_created_by_this_flow_stay_refused
    start!
    creates_issue(301)
    ran("Bash", { "command" => "echo https://github.com/owner/repo/issues/303" }, { "stdout" => "https://github.com/owner/repo/issues/303\n" })
    ran("Bash", { "command" => "gh issue view 304" }, { "stdout" => "View this issue on GitHub: https://github.com/owner/repo/issues/304\n" })
    ran("mcp__github__issue_write", { "method" => "update", "issue_number" => 305 }, "https://github.com/owner/repo/issues/305")
    [303, 304, 305].each do |number|
      assert_match(/Only issue #92 and issues this flow created can be edited/, github("issue_write", { "method" => "update", "issue_number" => number }), number)
    end

    git("switch", "--quiet", "main")
    say("start feature other-flow #93")
    assert_match(/Only issue #93 and issues this flow created can be edited/, github("issue_write", { "method" => "update", "issue_number" => 301 }), "another flow's issue")
    assert_match(/nothing else on GitHub/, bash("gh issue edit 301 --body x"))
  end

  def test_new_issues_need_the_ai_agent_label
    start!
    assert_equal :allowed, github("issue_write", { "method" => "create", "title" => "x", "labels" => ["ai-agent"] })
    assert_match(/needs the ai-agent label/, github("issue_write", { "method" => "create", "title" => "x" }))
    assert_match(/needs the ai-agent label/, github("issue_write", { "method" => "create", "title" => "x", "labels" => ["bug"] }))
    assert_equal :allowed, bash("gh issue create --title x --label ai-agent")
    assert_equal :allowed, bash("gh issue create --title x -l bug,ai-agent")
    assert_equal :allowed, bash(%(gh issue create --title "Split off" --label "ai-agent"))
    assert_equal :allowed, bash("gh issue create --title x -l 'bug,ai-agent'")
    assert_match(/needs the ai-agent label/, bash(%(gh issue create --title x --label "not ai-agent")))
    assert_match(/needs the ai-agent label/, bash("gh issue create --title x"))
    assert_match(/needs the ai-agent label/, bash("gh issue create --title x --label bug"))
  end

  def test_other_github_writes_are_refused
    start!
    %w[create_or_update_file push_files delete_branch create_issue].each do |tool|
      assert_match(/nothing else on GitHub/, github(tool), tool)
    end
  end

  def test_actions_runs_jobs_and_logs_can_be_read_for_any_branch
    start!
    [nil, "builder"].each do |agent|
      assert_equal :allowed, github("actions_list", { "method" => "list_workflow_runs", "workflow_runs_filter" => { "branch" => "feature/other" } }, agent: agent)
      assert_equal :allowed, github("actions_get", { "method" => "get_workflow_job", "resource_id" => "456" }, agent: agent)
      assert_equal :allowed, github("get_job_logs", { "run_id" => 123, "failed_only" => true }, agent: agent)
      ["gh run list --branch main", "gh run view 123", "gh run view 123 --log-failed", "gh run view --job 456 --log"].each do |command|
        assert_equal :allowed, bash(command, agent: agent), command
      end
    end
  end

  # --- re-running CI ------------------------------------------------------

  def test_the_flow_re_runs_the_failed_jobs_of_its_pushed_commit_once
    drafted!
    pushed = git("rev-parse", "HEAD")
    run_on_github(101, pushed)
    run_on_github(102, pushed)
    assert_match(/already re-run once.*the maintainer/, bash("gh run rerun 101 --failed && gh run rerun 102 --failed"), "two re-runs in one command")
    assert_empty ledger.fetch("reruns", [])
    assert_equal :allowed, rerun(101)
    assert_equal [pushed], ledger["reruns"]

    assert_match(/already re-run once.*the maintainer/, rerun(101))
    assert_match(/already re-run once.*the maintainer/, bash("gh run rerun 102 --failed"), "another run of the same commit")

    write("app/models/part.rb", "# fixed\n")
    commit!("Fix")
    git("push", "--quiet")
    run_on_github(103, git("rev-parse", "HEAD"))
    assert_equal :allowed, bash("gh run rerun 103 --failed")
    assert_match(/already re-run once.*the maintainer/, rerun(103))
  end

  def test_only_runs_of_the_pushed_commit_can_be_re_run
    drafted!
    run_on_github(201, git("rev-parse", "main"))
    assert_match(/not this branch's pushed commit/, rerun(201))
    assert_match(/not this branch's pushed commit/, bash("gh run rerun 201 --failed"))

    write("app/models/part.rb", "# not pushed\n")
    commit!("Unpushed")
    run_on_github(202, git("rev-parse", "HEAD"))
    assert_match(/not this branch's pushed commit/, rerun(202), "a commit not yet pushed")
    assert_empty ledger.fetch("reruns", [])
  end

  def test_only_the_flow_agent_re_runs
    drafted!
    run_on_github(101, git("rev-parse", "HEAD"))
    assert_match(/Only the main session writes to GitHub/, rerun(101, agent: "builder"))
    assert_match(/Only the main session writes to GitHub/, bash("gh run rerun 101 --failed", agent: "reviewer"))
    say("stop flow")
    assert_match(/No active flow/, rerun(101))
    assert_match(/No active flow/, bash("gh run rerun 101 --failed"))
  end

  def test_other_ways_to_trigger_a_run_stay_refused
    drafted!
    run_on_github(101, git("rev-parse", "HEAD"))
    %w[run_workflow rerun_workflow_run cancel_workflow_run delete_workflow_run_logs].each do |method|
      assert_match(/Only the failed jobs of the pushed commit can be re-run/, rerun(101, method: method), method)
    end
    ["gh run rerun 101", "gh run rerun 101 --job 5", "gh run rerun 101 --failed -j 5", "gh run rerun --failed",
     "gh run rerun 101 --failed --job=5", "gh run rerun 101 --failed --failed=false", "gh run ''rerun 101"].each do |command|
      assert_match(/Only the failed jobs of the pushed commit can be re-run/, bash(command), command)
    end
    assert_empty ledger.fetch("reruns", [])
  end

  def test_a_re_run_is_refused_when_github_cant_answer
    drafted!
    assert_match(/Couldn't check run 404 on GitHub \(gh: Not Found \(HTTP 404\)\)/, rerun(404))
    run_on_github(101, git("rev-parse", "HEAD"))
    github_unreachable!
    assert_match(/Couldn't check run 101 on GitHub \(error connecting to api.github.com\)/, rerun(101))
    assert_match(/Couldn't check run 101 on GitHub/, bash("gh run rerun 101 --failed"))
    assert_empty ledger.fetch("reruns", [])
  end

  # --- resolving review threads ---------------------------------------------

  def test_the_flow_resolves_a_thread_it_answered_with_the_fixing_commit
    drafted!
    fix = git("rev-parse", "HEAD")
    thread_on_github("PRRT_short", [["flow-bot", "Fixed in #{fix[0, 7]}."]])
    thread_on_github("PRRT_url", [["coderabbitai", "Still there?"], ["flow-bot", "Done: https://github.com/owner/repo/commit/#{fix}"]])
    assert_equal :allowed, resolve("PRRT_short")
    assert_equal :allowed, resolve("PRRT_url")
  end

  def test_a_thread_without_a_reply_naming_a_commit_on_the_pr_stays_unresolvable
    drafted!
    fix = git("rev-parse", "HEAD")
    write("app/models/part.rb", "# not pushed\n")
    commit!("Unpushed")
    {
      "PRRT_none" => [],
      "PRRT_words" => [["flow-bot", "Won't fix: the copy keeps its name."]],
      "PRRT_other_account" => [["maintainer", "Fixed in #{fix[0, 7]}."]],
      "PRRT_main" => [["flow-bot", "Fixed in #{git('rev-parse', '--short', 'main')}."]],
      "PRRT_unpushed" => [["flow-bot", "Fixed in #{git('rev-parse', '--short', 'HEAD')}."]],
      "PRRT_unknown" => [["flow-bot", "Fixed in deadbee."]]
    }.each do |thread, replies|
      thread_on_github(thread, replies)
      assert_match(/no reply from flow-bot naming a commit on this PR's pushed branch.*Reply on the thread with the commit that fixes it/,
                   resolve(thread), thread)
    end
  end

  def test_only_threads_on_the_flows_pr_are_resolved_by_the_flow_agent
    drafted!
    reply = [["flow-bot", "Fixed in #{git('rev-parse', '--short', 'HEAD')}."]]
    thread_on_github("PRRT_elsewhere", reply, branch: "feature/other")
    assert_match(/isn't on this branch's PR/, resolve("PRRT_elsewhere"))

    thread_on_github("PRRT_fixed", reply)
    assert_match(/Only the main session writes to GitHub/, resolve("PRRT_fixed", agent: "builder"))
    assert_match(/never do them/, github("unresolve_review_thread", { "threadID" => "PRRT_fixed" }))
  end

  # GitHub's own MCP server (as in the bot-review workflow) resolves threads with
  # pull_request_review_write, method resolve_thread; its other methods review.
  def test_github_mcp_resolve_thread_is_checked_as_resolving_is
    drafted!
    thread_on_github("PRRT_fixed", [["flow-bot", "Fixed in #{git('rev-parse', '--short', 'HEAD')}."]])
    thread_on_github("PRRT_none")
    review_write = lambda do |method, thread, agent: nil|
      github("pull_request_review_write", { "method" => method, "threadId" => thread, "owner" => "owner", "repo" => "repo",
                                            "pullNumber" => 3, "event" => "APPROVE" }, agent: agent)
    end
    assert_equal :allowed, review_write.("resolve_thread", "PRRT_fixed")
    assert_match(/no reply from flow-bot naming a commit on this PR's pushed branch/, review_write.("resolve_thread", "PRRT_none"))
    assert_match(/Only the main session writes to GitHub/, review_write.("resolve_thread", "PRRT_fixed", agent: "builder"))
    %w[create submit_pending delete_pending unresolve_thread].each do |method|
      assert_match(/never do them/, review_write.(method, "PRRT_fixed"), method)
    end
  end

  def test_resolving_is_refused_when_github_cant_answer
    drafted!
    assert_match(/Couldn't check thread PRRT_missing on GitHub \(gh: Could not resolve/, resolve("PRRT_missing"))
    thread_on_github("PRRT_fixed", [["flow-bot", "Fixed in #{git('rev-parse', '--short', 'HEAD')}."]])
    github_unreachable!
    assert_match(/Couldn't check thread PRRT_fixed on GitHub \(error connecting to api.github.com\)/, resolve("PRRT_fixed"))
    assert_match(/if it has none yet, and leave it for the maintainer to resolve/, resolve("PRRT_fixed"))
  end

  # --- gh api ---------------------------------------------------------------

  def test_gh_api_writes_are_refused_and_name_the_checked_ways
    start!
    [
      "gh api -X POST repos/{owner}/{repo}/actions/runs/101/rerun-failed-jobs",
      "gh api repos/{owner}/{repo}/actions/runs/101/rerun -X post",
      "gh api --method PATCH repos/{owner}/{repo}/pulls/3 -f draft=false",
      "gh api --method=PUT repos/{owner}/{repo}/pulls/3/merge",
      "gh --method=PUT api repos/owner/repo/pulls/3/merge",
      "gh -X PUT api repos/owner/repo/pulls/3/merge",
      "gh api -XDELETE repos/{owner}/{repo}/git/refs/heads/main",
      "gh api -H'Accept: application/json' -X PUT repos/{owner}/{repo}/pulls/3/merge",
      "gh api repos/{owner}/{repo}/pulls/3/merge \\\n  -X PUT",
      "gh api -iX PUT repos/{owner}/{repo}/pulls/3/merge",
      "gh api -iXPUT repos/{owner}/{repo}/pulls/3/merge",
      "gh api repos/{owner}/{repo}/issues/92/comments -F 'body=two words'",
      "gh api -if body=x repos/{owner}/{repo}/issues/3/comments",
      "gh api -iFbody=x repos/{owner}/{repo}/issues/3/comments",
      "gh api \"--method=PUT\" repos/{owner}/{repo}/pulls/3/merge",
      "gh api repos/{owner}/{repo}/pulls/3/merge ''-XPUT",
      "gh api repos/{owner}/{repo}/pulls/3/merge \\-XPUT",
      "gh ''api -X PUT repos/owner/repo/pulls/3/merge",
      "gh ''--method=PUT api repos/owner/repo/pulls/3/merge",
      "gh api '--method=PUT' repos/{owner}/{repo}/pulls/3/merge",
      "gh api \"--field=body=two words\" repos/{owner}/{repo}/issues/3/comments",
      "gh api \"--input=review.json\" repos/{owner}/{repo}/pulls/3/reviews",
      "gh api repos/{owner}/{repo}/pulls/3/reviews --input review.json",
      "gh api graphql -f query='mutation { resolveReviewThread(input: {threadId: \"PRRT_1\"}) { thread { id } } }'",
      "gh api -X PATCH repos/{owner}/{repo}/pulls/3 -f state=closed",
      "gh api -X PATCH repos/{owner}/{repo}/issues/92 -f state=closed",
      "gh api -X PUT repos/{owner}/{repo}/pulls/3 -f body=x",
      "gh api -X DELETE repos/{owner}/{repo}/issues/comments/7",
      "gh api repos/{owner}/{repo}/pulls -f 'title=two words' -F draft=true",
      "gh api repos/{owner}/{repo}/pulls -f title=x -F draft=true --input pr.json",
      "gh api repos/{owner}/{repo}/issues/3/comments -f body=x extra",
      "gh api repos/{owner}/{repo}/pulls/3/comments/7/replies -f body=Fixed -f in_reply_to=8",
      "gh api -X PATCH repos/{owner}/{repo}/pulls/comments/7 -f body=x",
      "gh api -X DELETE repos/{owner}/{repo}/pulls/comments/7"
    ].each do |command|
      [nil, "builder"].each do |agent|
        assert_match(/gh api write is refused.*GitHub MCP tools or gh subcommands/, bash(command, agent: agent), command)
      end
    end
  end

  # Cloud sessions have no GraphQL, so gh pr and gh issue writes fail there.
  def test_gh_api_makes_the_pr_and_issue_writes_gh_pr_and_gh_issue_would
    drafted!
    creates_issue(301)
    [
      "gh api repos/{owner}/{repo}/pulls -f title=x -f head=feature/duplicate-invoice -f base=main -F body=@/tmp/body.md -F draft=true",
      "gh api -X POST /repos/{owner}/{repo}/pulls -f title=\"Duplicate part\" -F 'draft=true'",
      "gh api --method PATCH repos/{owner}/{repo}/pulls/3 -F body=@body.md",
      "gh api -XPATCH repos/{owner}/{repo}/pulls/3 -f title='Two words' -f body=\"$(cat <<'EOF'\nCriteria\nEOF\n)\"",
      "gh api repos/{owner}/{repo}/issues -f title=x -f 'labels[]=ai-agent' -f 'labels[]=testing'",
      "gh api -X PATCH repos/{owner}/{repo}/issues/92 -f body=Answers",
      "gh api --method=PATCH repos/{owner}/{repo}/issues/301 -f body=x",
      "gh api repos/{owner}/{repo}/issues/93/comments -fbody=XGET",
      "gh api repos/{owner}/{repo}/issues/3/comments -f body=x --jq .html_url",
      "gh api repos/{owner}/{repo}/pulls/3/comments/4752505422/replies -f body=\"Fixed in 84be26b.\"",
      "gh api \"--field=body=x\" repos/{owner}/{repo}/issues/3/comments"
    ].each do |command|
      assert_equal :allowed, bash(command), command
      assert_match(/Only the main session writes to GitHub/, bash(command, agent: "builder"), command)
    end
  end

  def test_gh_api_pr_and_issue_writes_keep_the_gh_pr_and_gh_issue_checks
    drafted!
    ["gh api repos/{owner}/{repo}/pulls -f title=x -f head=b -f base=main",
     "gh api repos/{owner}/{repo}/pulls -f title=x -F draft=false",
     "gh api repos/{owner}/{repo}/pulls -F draft=true -F draft=false"].each do |command|
      assert_match(/needs a ready 'full diff' review/, bash(command), command)
    end
    assert_match(/A new issue needs the ai-agent label/, bash("gh api repos/{owner}/{repo}/issues --raw-field title=x"))
    assert_match(/A new issue needs the ai-agent label/, bash("git status && gh api -X POST repos/{owner}/{repo}/issues -f title=x -f labels[]=bug"))
    assert_match(/Only issue #92 and issues this flow created can be edited/, bash("gh api -X PATCH repos/{owner}/{repo}/issues/93 -f body=x"))
  end

  def test_an_issue_gh_api_created_can_be_edited
    start!
    ran("Bash", { "command" => "gh api repos/{owner}/{repo}/issues -f title=x -f 'labels[]=ai-agent'" },
        { "stdout" => JSON.generate({ "url" => "https://api.github.com/repos/owner/repo/issues/320",
                                      "html_url" => "https://github.com/owner/repo/issues/320", "number" => 320,
                                      "body" => "See https://github.com/owner/repo/issues/303" }), "stderr" => "" })
    ran("Bash", { "command" => "gh api repos/{owner}/{repo}/issues --jq '.[].html_url'" },
        { "stdout" => "https://github.com/owner/repo/issues/321\n", "stderr" => "" })
    ran("Bash", { "command" => "gh api repos/{owner}/{repo}/issues --template '-fhttps://github.com/owner/repo/issues/93'" },
        { "stdout" => "-fhttps://github.com/owner/repo/issues/93", "stderr" => "" })
    # Filtered output isn't the created issue, even when it looks like one.
    ran("Bash", { "command" => "gh api repos/{owner}/{repo}/issues -f title=x -f 'labels[]=ai-agent' -f body=https://github.com/owner/repo/issues/303 --jq .body" },
        { "stdout" => "https://github.com/owner/repo/issues/303\n", "stderr" => "" })
    ran("Bash", { "command" => "gh api repos/{owner}/{repo}/issues -f title=x -f 'labels[]=ai-agent' --jq '{number: 304}'" },
        { "stdout" => "{\"number\":304}\n", "stderr" => "" })
    ran("Bash", { "command" => "gh api -H 'Accept: application/vnd.github+json' repos/{owner}/{repo}/issues -f title=x -f 'labels[]=ai-agent'" },
        { "stdout" => JSON.generate({ "number" => 322 }), "stderr" => "" })
    assert_equal [320, 322], ledger["created_issues"]
    assert_equal :allowed, bash("gh api -X PATCH repos/{owner}/{repo}/issues/320 -f body=x")
  end

  # Every issue create the gate allows is one the hook can record.
  def test_gh_api_issue_create_takes_no_read_flag_but_a_header
    start!
    ["gh api -i repos/{owner}/{repo}/issues -f title=x -f 'labels[]=ai-agent'",
     "gh api repos/{owner}/{repo}/issues -f title=x -f 'labels[]=ai-agent' --jq .number",
     "gh api repos/{owner}/{repo}/issues -f title=x -f 'labels[]=ai-agent' --template '{{.number}}'"].each do |command|
      assert_match(/gh api write is refused/, bash(command), command)
    end
    assert_equal :allowed, bash("gh api -H 'Accept: application/vnd.github+json' repos/{owner}/{repo}/issues -f title=x -f 'labels[]=ai-agent'")
  end

  # An issue number means this repository's issue, so writes go only there.
  def test_gh_api_writes_go_only_to_this_repository
    start!
    creates_issue(301)
    ["gh api -X PATCH repos/owner/other/issues/301 -f body=x",
     "gh api -X PATCH repos/owner/repo/issues/92 -f body=x",
     "gh api repos/owner/repo/pulls -f title=x -F draft=true",
     "gh api repos/{owner}/other/issues/3/comments -f body=x"].each do |command|
      assert_match(/gh api write is refused.*\{owner\}\/\{repo\} placeholders/, bash(command), command)
    end
  end

  def test_gh_api_issue_create_cant_clear_the_ai_agent_label
    start!
    ["gh api repos/{owner}/{repo}/issues -f title=x -f 'labels[]=ai-agent' -F 'labels[]=null'",
     "gh api repos/{owner}/{repo}/issues -f title=x -f 'labels[]=ai-agent' -f labels[]"].each do |command|
      assert_match(/A new issue needs the ai-agent label/, bash(command), command)
    end
    assert_equal :allowed, bash("gh api repos/{owner}/{repo}/issues -f title=x -f labels[]=ai-agent -f labels[]=bug")
  end

  def test_gh_api_reads_stay_allowed
    start!
    ["gh api repos/{owner}/{repo}/pulls/3/comments --paginate --jq '.[].body'",
     "gh api repos/{owner}/{repo}/pulls/3 -q.head.ref",
     "gh api repos/{owner}/{repo}/pulls/3 --jq .head.ref",
     "gh api -i repos/{owner}/{repo}/pulls/3 -t '{{.head.ref}}'",
     "gh api -H 'Accept: application/vnd.github+json' repos/{owner}/{repo}/commits/abc1234"].each do |command|
      assert_equal :allowed, bash(command, agent: "builder"), command
    end
  end

  def test_gh_reads_are_allowed_in_any_group
    start!
    ["gh run view 5 --log-failed", "gh run list --branch main", "gh run watch 5", "gh run download 5",
     "gh repo view", "gh auth status", "gh workflow list", "gh workflow view ci.yml", "gh release view",
     "gh release list", "gh label list", "gh pr checks 3", "gh pr status"].each do |command|
      [nil, "builder"].each { |agent| assert_equal :allowed, bash(command, agent: agent), "#{command} (#{agent || 'main'})" }
    end
  end

  def test_gh_writes_the_gate_doesnt_check_are_refused_and_name_what_agents_may_do
    drafted!
    ["gh workflow run ci.yml --ref main", "gh run cancel 101", "gh run delete 101", "gh release create v1",
     "gh label create bug", "gh repo edit --visibility public", "gh workflow enable ci.yml",
     "gh alias set m 'api -X PUT repos/o/r/pulls/3/merge'", "gh m"].each do |command|
      [nil, "builder"].each { |agent| assert_match(/nothing else on GitHub/, bash(command, agent: agent), "#{command} (#{agent || 'main'})") }
    end
    assert_match(/view, list, status.*gh issue list --search, gh pr list --search or gh api search/, bash("gh search issues flaky", agent: "builder"))
  end

  def test_gh_options_go_after_the_subcommand_except_repo_before_pr_and_issue
    start!
    assert_equal :allowed, bash("gh -R owner/repo pr view 3", agent: "builder")
    assert_equal :allowed, bash("gh --repo owner/repo issue view 92", agent: "builder")
    assert_equal :allowed, bash("gh --version", agent: "builder")
    assert_match(/gh options go after the subcommand/, bash("gh -R owner/repo run view 101", agent: "builder"))
    assert_match(/gh options go after the subcommand/, bash("gh run -R owner/repo view 101", agent: "builder"))
    assert_match(/gh options go after the subcommand/, bash("gh -R owner/repo run rerun 101 --failed"))
    assert_match(/gh options go after the subcommand/, bash("gh run -R owner/repo rerun 101"))
    assert_match(/gh options go after the subcommand/, bash("gh run --repo owner/repo rerun 101 --failed"))
    assert_match(/gh options go after the subcommand/, bash("gh run ''--repo owner/repo rerun 101"))
    assert_match(/gh options go after the subcommand/, bash("gh workflow -R owner/repo view ci.yml", agent: "builder"))
  end

  def test_post_tool_use_runs_for_bash_and_github_tools
    matcher = JSON.parse(File.read(File.join(SOURCE, "settings.json")))["hooks"]["PostToolUse"]
                  .find { |entry| entry["hooks"].any? { _1["command"].include?("flow_hook.sh") } }["matcher"]
    %w[Agent Bash mcp__github__issue_write].each do |tool|
      assert_match(/\A(?:#{matcher})\z/, tool)
    end
  end

  # --- verdicts ------------------------------------------------------------

  def test_copied_template_line_is_not_a_verdict
    start!
    returns("reviewer", "Verdict: ready | fix first | needs the maintainer\nChecked: slice")
    assert_equal "unreadable", ledger["verdicts"].last["verdict"]
  end

  def test_a_verdict_is_read_from_an_object_with_a_content_list
    start!
    returns("reviewer", { "status" => "completed",
                          "content" => [{ "type" => "text", "text" => "Verdict: ready" },
                                        { "type" => "text", "text" => "Checked: interaction" }] })
    assert_equal %w[ready interaction], ledger["verdicts"].last.values_at("verdict", "checked")
  end

  def test_a_verdict_is_read_from_whichever_key_holds_it
    start!
    notice = "The report was delivered as a message."
    {
      "content" => { "content" => [{ "type" => "text", "text" => "Verdict: ready\nChecked: slice" }] },
      "handbackReport" => { "content" => [{ "type" => "text", "text" => notice }],
                            "handbackReport" => "Verdict: fix first\nChecked: slice", "handback" => "Done." },
      "handback" => { "content" => notice, "handbackReport" => { "summary" => "Done." },
                      "handback" => [{ "report" => "Verdict: needs the maintainer" }, { "text" => "Checked: slice" }] }
    }.each do |key, response|
      returns("reviewer", response)
      assert_equal key, ledger["verdicts"].last["source"], key
    end
    assert_equal [["ready", "slice"], ["fix first", "slice"], ["needs the maintainer", "slice"]],
                 ledger["verdicts"].map { _1.values_at("verdict", "checked") }
  end

  def test_an_unreadable_verdict_records_what_was_received
    start!
    returns("reviewer", "x" * 400)
    path = ledger["verdicts"].last["received"].delete_prefix("see ")
    assert_match(/^class: String\nkeys: none\nstart: #{Regexp.escape(("x" * 300).inspect)}$/, File.read(path))
    refute_includes JSON.generate(ledger), "x" * 300
    FileUtils.rm_f(path)
  end

  def test_a_background_review_is_read_from_its_output_file_when_finished
    drafted!
    launch_reviewer
    tree = ledger.dig("pending", "tree")
    assert_match(/hasn't finished/, github("update_pull_request", { "draft" => false }))

    reviewer_runs("Verdict: ready\nChecked: full diff\n\nFindings:\n1. none")
    say("hello")
    assert_equal ["ready", "full diff", "outputFile", tree], ledger["verdicts"].last.values_at("verdict", "checked", "source", "tree")
    assert_nil ledger["pending"]
    assert_equal :allowed, github("update_pull_request", { "draft" => false })
  end

  def test_a_background_review_that_ends_with_plain_text_is_read_from_its_output_file
    drafted!
    launch_reviewer
    tree = ledger.dig("pending", "tree")

    reviewer_answers("Verdict: ready\nChecked: full diff\n\nFindings:\n1. none")
    say("hello")
    assert_equal ["ready", "full diff", "outputFile", tree], ledger["verdicts"].last.values_at("verdict", "checked", "source", "tree")
    assert_nil ledger["pending"]
    assert_equal :allowed, github("update_pull_request", { "draft" => false })
  end

  def test_a_background_review_that_ends_without_a_verdict_is_recorded_unreadable
    start!
    launch_reviewer
    reviewer_answers("Looks fine to me.")
    say("hello")
    assert_equal "unreadable", ledger["verdicts"].last["verdict"]
    assert_nil ledger["pending"]
    FileUtils.rm_f(ledger["verdicts"].last["received"].delete_prefix("see "))
  end

  def test_a_background_review_still_working_stays_pending
    start!
    launch_reviewer
    verdicts = ledger["verdicts"]

    reviewer_runs
    say("hello")
    # A draft verdict written ahead of a last check, before and after the tool call's line.
    reviewer_answers("Verdict: ready\nChecked: slice", stop_reason: "tool_use")
    say("hello")
    transcript(File.readlines(@output).map { JSON.parse(_1) } + [tool_use("t2", "Grep", { "pattern" => "Part" })])
    say("hello")
    assert_equal "a1", ledger.dig("pending", "agent_id")
    assert_equal verdicts, ledger["verdicts"]
  end

  def test_a_new_review_supersedes_a_pending_one
    start!
    launch_reviewer("a1")
    launch_reviewer("a2")
    assert_equal "a2", ledger.dig("pending", "agent_id")
    review("fix first", "slice")
    assert_nil ledger["pending"]
  end

  def test_other_agents_are_not_checked
    start!
    before = ledger
    assert_empty returns("Explore", "Verdict: ready\nChecked: full diff")
    assert_empty returns("builder", "Verdict: ready\nChecked: full diff")
    assert_equal before, ledger
  end

  # --- Slack ping ----------------------------------------------------------

  def slack_marker = File.join("/tmp/flow-gate", "slack-#{Digest::SHA1.hexdigest(@repo)}")

  # Runs the Stop hook against a local server; returns the posted text, or nil.
  def stop(url: :server, status: "200 OK")
    server = TCPServer.new("127.0.0.1", 0)
    received = Thread.new do
      client = server.accept
      headers = client.gets("\r\n\r\n")
      body = client.read(headers[/content-length: (\d+)/i, 1].to_i)
      client.write("HTTP/1.1 #{status}\r\nContent-Length: 0\r\n\r\n")
      client.close
      JSON.parse(body)["text"]
    end
    url = "http://127.0.0.1:#{server.addr[1]}/hook" if url == :server
    output = hook("Stop", {}, { "SLACK_WEBHOOK_URL" => url })
    assert_equal({}, output)
    received.join(1)&.value
  ensure
    received&.kill
    server&.close
  end

  def test_slack_ping_names_the_feature_issue_and_phase
    start!
    assert_equal "duplicate-invoice #92 · draft: needs a reply", stop
    say("approve draft")
    FileUtils.rm_f(slack_marker)
    assert_equal "duplicate-invoice #92 · interaction: needs a reply", stop
  end

  def test_slack_ping_with_no_flow_needs_a_reply
    assert_equal "main: needs a reply", stop
  end

  def test_slack_ping_for_a_stopped_flow_is_no_active_flow
    start!
    say("stop flow")
    assert_equal "feature/duplicate-invoice: needs a reply", stop
  end

  def test_no_slack_ping_without_a_webhook_or_outside_the_cloud
    assert_nil stop(url: nil)
    @remote = nil
    assert_nil stop
  end

  def test_a_second_stop_within_90_seconds_is_not_pinged
    refute_nil stop
    assert_nil stop
    File.utime(Time.now - 91, Time.now - 91, slack_marker)
    refute_nil stop
  end

  def test_a_failing_slack_request_is_silent
    port = TCPServer.new("127.0.0.1", 0).then { |s| s.addr[1].tap { s.close } }
    assert_nil stop(url: "http://127.0.0.1:#{port}/hook")
    assert_nil stop(url: "not a url")
    refute_nil stop(status: "500 Internal Server Error")
    refute File.exist?(slack_marker), "only a delivered ping starts the 90 seconds"
    refute_nil stop
  end

  # --- protected files -----------------------------------------------------

  BLOCKED = [[2, "Protected files changed. Tell the maintainer."]].freeze
  BLOCKING_EVENTS = %w[SessionStart PreToolUse PostToolUse].freeze

  # Runs the settings.json flow-gate hook commands for the events; returns their distinct results.
  def run_hook_commands(events = BLOCKING_EVENTS)
    settings = JSON.parse(File.read(File.join(SOURCE, "settings.json")))
    env = { "CLAUDE_PROJECT_DIR" => @repo, "CLAUDE_CODE_REMOTE" => "true" }
    events.flat_map do |event|
      settings["hooks"].fetch(event).flat_map { _1["hooks"] }.select { _1["command"].include?("flow_hook.sh") }.map do |hook|
        input = JSON.generate({ "hook_event_name" => event })
        _, err, status = Open3.capture3(env, "sh", "-c", hook["command"], chdir: @repo, stdin_data: input)
        [status.exitstatus, err.strip]
      end
    end.uniq
  end

  # Commits the hooks, CLAUDE.md and a workflow, and pushes them to a new origin.
  def with_origin
    commit_hooks
    push_to_new_origin
  end

  def commit_hooks
    FileUtils.mkdir_p(File.join(@repo, ".claude/hooks"))
    FileUtils.cp([SCRIPT, File.join(SOURCE, "hooks/sync_main.sh"), File.join(SOURCE, "hooks/flow_hook.sh")], File.join(@repo, ".claude/hooks"))
    write("CLAUDE.md", "# Rules\n")
    write(".github/workflows/ci.yml", "on: push\n")
    write(".claude/hooks/cloud_services.sh", "echo ran >> \"$CLAUDE_PROJECT_DIR/.git/services-ran\"\n")
    git("add", "-A")
    git("commit", "--quiet", "-m", "Hooks")
  end

  def push_to_new_origin
    @origin = Dir.mktmpdir("flow-origin")
    Open3.capture2e("git", "init", "--quiet", "--bare", @origin)
    git("remote", "add", "origin", @origin)
    git("push", "--quiet", "origin", "main")
  end

  def test_hooks_refuse_to_run_when_protected_files_differ_from_main
    commit_hooks
    assert_equal BLOCKED, run_hook_commands, "no origin"
    push_to_new_origin
    assert_equal [[0, ""]], run_hook_commands

    write(".claude/flow/ledgers/feature--other.json", "{}")
    assert_equal [[0, ""]], run_hook_commands, "ledgers are exempt"

    write("CLAUDE.md", "# Rules, loosened\n")
    assert_equal BLOCKED, run_hook_commands, "working tree"
    git("commit", "--quiet", "-am", "Loosen")
    assert_equal BLOCKED, run_hook_commands, "committed"
    git("reset", "--quiet", "--hard", "origin/main")

    write(".github/workflows/ci.yml", "on: [push, pull_request]\n")
    assert_equal BLOCKED, run_hook_commands, ".github"
    git("checkout", "--quiet", "--", ".github")

    write(".claude/skills/new/SKILL.md", "# New\n")
    assert_equal BLOCKED, run_hook_commands, "untracked"
  end

  def test_an_unfinished_merge_of_main_is_not_blocked
    with_origin
    main_moves_on!("CLAUDE.md", "# Rules, from main\n")
    git("merge", "--quiet", "--no-commit", "--no-ff", "origin/main")
    assert_equal [[0, ""]], run_hook_commands
  end

  def test_an_unfinished_merge_of_another_branch_is_blocked
    with_origin
    git("checkout", "--quiet", "-b", "loosen")
    write("CLAUDE.md", "# Rules, loosened\n")
    git("commit", "--quiet", "-am", "Loosen")
    git("checkout", "--quiet", "main")
    git("merge", "--quiet", "--no-commit", "--no-ff", "loosen")
    assert_equal BLOCKED, run_hook_commands
    git("update-ref", "refs/remotes/origin/main", "loosen")
    assert_equal BLOCKED, run_hook_commands, "a moved origin/main is fetched again"
  end

  def test_a_prompt_with_protected_files_changed_is_warned_not_blocked
    with_origin
    write("CLAUDE.md", "# Rules, loosened\n")
    hook = JSON.parse(File.read(File.join(SOURCE, "settings.json")))["hooks"]["UserPromptSubmit"].first["hooks"].first
    env = { "CLAUDE_PROJECT_DIR" => @repo, "CLAUDE_CODE_REMOTE" => "true" }
    out, err, status = Open3.capture3(env, "sh", "-c", hook["command"], chdir: @repo,
                                      stdin_data: JSON.generate({ "hook_event_name" => "UserPromptSubmit" }))
    assert_equal [0, "Protected files changed. Tell the maintainer.", ""], [status.exitstatus, out.strip, err.strip]
  end

  # Pushes a change to main and leaves the session's branch one commit behind it.
  def main_moves_on!(path = ".claude/flow/config.json", content = nil)
    write(path, content || "#{File.read(File.join(@repo, path))}\n")
    git("commit", "--quiet", "-am", "Main moves on")
    git("push", "--quiet", "origin", "main")
    git("reset", "--quiet", "--hard", "HEAD~1")
  end

  def behind_main? = !system("git", "-C", @repo, "merge-base", "--is-ancestor", "origin/main", "HEAD")

  def test_main_moving_on_is_merged_in_at_session_start_and_prompts_only
    with_origin
    %w[SessionStart UserPromptSubmit].each do |event|
      main_moves_on!
      assert_equal [[0, ""]], run_hook_commands(%w[PreToolUse PostToolUse])
      assert behind_main?, "merged mid-task"
      assert_equal [[0, ""]], run_hook_commands([event])
      refute behind_main?, event
    end
  end

  def test_main_is_not_merged_over_uncommitted_changes
    with_origin
    main_moves_on!
    write("app/models/part.rb", "class Part; def dup; end; end\n")
    assert_equal [[0, ""]], run_hook_commands(%w[UserPromptSubmit])
    assert behind_main?
    assert_includes File.read(File.join(@repo, "app/models/part.rb")), "def dup"
  end

  def test_main_is_not_merged_over_untracked_files
    with_origin
    main_moves_on!
    write("app/models/variant.rb", "class Variant; end\n")
    assert_equal [[0, ""]], run_hook_commands(%w[UserPromptSubmit])
    assert behind_main?
  end

  # What the flow-gate hook command for the event adds to the session's context.
  def session_told(event)
    settings = JSON.parse(File.read(File.join(SOURCE, "settings.json")))
    hook = settings["hooks"].fetch(event).flat_map { _1["hooks"] }.find { _1["command"].include?("flow_hook.sh") }
    env = { "CLAUDE_PROJECT_DIR" => @repo, "CLAUDE_CODE_REMOTE" => "true" }
    out, = Open3.capture3(env, "sh", "-c", hook["command"], chdir: @repo,
                          stdin_data: JSON.generate({ "hook_event_name" => event }))
    JSON.parse(out).dig("hookSpecificOutput", "additionalContext")
  end

  MERGED = "Merged origin/main into this branch"

  def test_a_merge_prepares_the_app_and_tells_the_session
    with_origin
    ran = File.join(@repo, ".git/services-ran")
    %w[UserPromptSubmit SessionStart].each do |event|
      main_moves_on!
      FileUtils.rm_f(ran)
      context = session_told(event)
      assert_includes context, "Flow: no flow", "#{event}: status line lost"
      assert_includes context, MERGED, event
      assert File.exist?(ran), "#{event}: app not prepared after the merge"
      assert_equal 1, File.readlines(ran).size, "#{event}: app prepared more than once"
    end

    FileUtils.rm_f(ran)
    refute_includes session_told("UserPromptSubmit"), MERGED, "told with nothing merged"
    refute File.exist?(ran), "prepared with nothing merged"
  end

  def test_a_conflicting_merge_is_backed_out
    with_origin
    main_moves_on!("app/models/part.rb", "class Part; def main; end; end\n")
    write("app/models/part.rb", "class Part; def session; end; end\n")
    git("commit", "--quiet", "-am", "Session work")
    assert_equal [[0, ""]], run_hook_commands(%w[UserPromptSubmit])
    assert behind_main?
    assert_empty git("status", "--porcelain", "--untracked-files=no")
    refute File.exist?(File.join(@repo, ".git/MERGE_HEAD"))
  end

  def test_session_start_runs_cloud_services_only_after_the_check_passes
    with_origin
    ran = File.join(@repo, ".git/services-ran")
    write("CLAUDE.md", "# Rules, loosened\n")
    assert_equal BLOCKED, run_hook_commands(%w[SessionStart])
    refute File.exist?(ran), "ran despite the failed check"

    git("checkout", "--quiet", "--", "CLAUDE.md")
    assert_equal [[0, ""]], run_hook_commands(%w[SessionStart])
    assert File.exist?(ran)
  end

  def test_cloud_services_prepares_the_test_database
    stubs = File.join(@repo, "stubs")
    write("stubs/service", "exit 0\n")
    write("stubs/bundle", "exit 0\n")
    write("bin/rails", "echo \"$RAILS_ENV $*\" >> rails.log\n")
    FileUtils.chmod("+x", Dir[File.join(@repo, "{stubs/*,bin/rails}")])
    env = { "CLAUDE_PROJECT_DIR" => @repo, "CLAUDE_CODE_REMOTE" => "true", "PATH" => "#{stubs}:#{ENV['PATH']}" }
    Open3.capture2e(env, "bash", File.join(SOURCE, "hooks/cloud_services.sh"))
    assert_includes File.read(File.join(@repo, "rails.log")), "test db:prepare"
  end

  # --- logging and failure -------------------------------------------------

  def test_blocked_actions_are_logged_for_the_reviewer
    start!
    reason = bash("bin/kamal deploy", agent: "builder")
    assert_match(/If a block names a way forward, take it and note the block in the PR notes/, reason)
    entry = ledger["log"].last
    assert_equal "blocked", entry["event"]
    assert_equal "builder", entry["agent"]
  end

  def test_non_ascii_input_is_read_as_utf8_whatever_the_locale
    output = hook("PreToolUse", { "tool_name" => "Bash", "tool_input" => { "command" => "bin/kamal deploy “—”" } },
                  { "LANG" => "C", "LC_ALL" => "C" })
    assert_equal "deny", output.dig("hookSpecificOutput", "permissionDecision")
  end

  def test_a_broken_ledger_fails_closed
    start!
    File.write(Dir[File.join(@repo, ".claude/flow/ledgers/feature--*.json")].first, "{ not json")
    assert_match(/flow hook failed/, edit("app/models/part.rb", agent: "builder"))
  end
end
