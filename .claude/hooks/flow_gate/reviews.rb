# frozen_string_literal: true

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
