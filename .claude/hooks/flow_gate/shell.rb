# frozen_string_literal: true

# Splits a shell line into commands, well enough to catch an agent's mistakes.
# It isn't a shell: a command inside a double-quoted $(…) or a heredoc is
# missed. GitHub's rule on main stops direct pushes to it, however written.
module Shell
  module_function

  def lone_issue_create?(command)
    words, *rest = commands(command)
    rest.empty? && words && File.basename(words.first) == "gh" && skip_options(words.drop(1), %w[-R --repo]).first(2) == %w[issue create]
  end

  # A lone gh api POST with fields to repos/{owner}/{repo}/issues and no read
  # flag but -H, so what it prints is the created issue's JSON, unfiltered.
  def lone_api_issue_create?(command)
    words, *rest = commands(command)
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

  HEREDOC = /(?<!<)<<-?[ \t]*(['"]?)([\w-]+)\1([^\n]*)\n.*?^[ \t]*\2[ \t]*$/m
  COMMENT_ESCAPE_OR_QUOTED = /(?<!\S)#[^\n]*|\\.|'[^']*'|"(?:\\.|[^"\\])*"/m
  PLAIN_WORD = %r{\A[\w.,/=@{}\[\]:-]+\z}

  # Each command in a shell line, as its words. Heredoc bodies and comments are
  # dropped. A quoted plain word loses its quotes; other quoted text becomes _,
  # keeping a leading flag, as in "--field=body=two words".
  def commands(command)
    text = command.gsub(HEREDOC, '\3').gsub("\\\n", " ").gsub(COMMENT_ESCAPE_OR_QUOTED) do |part|
      next "" if part.start_with?("#")
      next part[1..] if part.start_with?("\\")

      quoted = part[1...-1]
      quoted.match?(PLAIN_WORD) ? quoted : "#{quoted[/\A-[\w-]*=?/]}_"
    end
    text.split(/&&|\|\||[;|\n&()`]/).map { unwrap(_1.split) }.reject(&:empty?)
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
