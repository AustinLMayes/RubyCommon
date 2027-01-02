# frozen_string_literal: true

require 'shellwords'
require_relative 'git'
require_relative 'paths'

class ShellCommand
  # A heredoc body is data only if its consumer can't execute it — `bash <<'SH'` hides a real commit.
  INTERPRETERS = %w[
    bash sh zsh ksh dash csh tcsh fish
    python python2 python3 perl ruby node php lua
    ssh sshpass xargs eval exec sudo su env nohup timeout
    docker podman kubectl oc expect make rake gradle
  ].freeze
  LANGUAGES = %w[python python2 python3 perl ruby node php lua].freeze
  SEGMENT_BREAK = /&&|\|\||\|&?|(?<![<>])&(?!>)|[;()`]/.freeze

  OPENER = /(?<!<)<<(-?)[ \t]*(?:'([^']+)'|"([^"]+)"|([A-Za-z0-9_][A-Za-z0-9_.\-]*))/.freeze

  SEPARATORS = [';', '&&', '||', '|', '&', "\n"].freeze

  # `g` is the zsh alias for git that the Bash tool's shell carries
  GIT_WORDS = %w[git g].freeze

  ENV_ASSIGN = /\A\w+(?:\[.*?\])?\+?=/m.freeze
  XARGS = %w[xargs gxargs parallel].freeze
  XARGS_SWITCHES = '[0oprtx]*'
  WRAPPERS = (%w[env sudo doas nohup timeout command stdbuf nice ionice time noglob exec caffeinate builtin coproc nocorrect] +
              XARGS).freeze
  WRAPPER_VALUE_FLAGS = {
    'env' => %w[-u --unset -C --chdir -P], 'timeout' => %w[-s --signal -k --kill-after],
    'sudo' => %w[-u -g -C -h -p -U -r -t -D], 'doas' => %w[-u -C], 'exec' => %w[-a], 'nice' => %w[-n],
    'ionice' => %w[-c -n -p], 'stdbuf' => %w[-i -o -e], 'xargs' => %w[-I -n -P -L -d -s -E -J -R -S],
    'gxargs' => %w[-I -n -P -L -d -s -E -a --arg-file], 'parallel' => %w[-I -j -P -n -N -d -E -S -a --jobs --sshlogin],
    'caffeinate' => %w[-t -w]
  }.freeze
  GLOB = /[*?\[]|\{[^{}]*(?:,|\.\.)[^{}]*\}/.freeze
  DURATION = /\A\d+(\.\d+)?[smhd]?\z/.freeze
  KEYWORDS = %w[if then elif else do while until !].freeze
  SHELLS = %w[bash sh zsh ksh dash csh tcsh fish].freeze
  PIPE_SHELLS = (SHELLS + %w[ssh sshpass]).freeze
  REDIRECT = /\A\d*(?:[<>]+&?|&>)\S/.freeze
  REDIRECT_OP = /\A(?:\d*(?:<<-|[<>]+&?)|&>>?)[|!]?/.freeze
  PROCESS_SUB = /\A[<>]\(/.freeze
  ANSI = /\$'((?:\\.|[^'\\])*)'/m.freeze
  ANSI_ESCAPES = { 'n' => "\n", 't' => "\t", 'r' => "\r", 'e' => "\e", 'a' => "\a", 'b' => "\b", 'f' => "\f", 'v' => "\v" }.freeze
  INLINE_CODE_FLAG = /\A-{1,2}(c|e|E|eval|command)\z/.freeze
  SHELL_CODE_FLAG = /\A-[a-zA-Z]*c[a-zA-Z]*\z/.freeze
  LIST_OPEN = %w[for foreach select].freeze
  NEST_OPEN = (%w[if while until case repeat] + LIST_OPEN).freeze
  NEST_CLOSE = %w[fi done esac end].freeze
  GROUP_OPEN = /\A(?:\(|\{(?![^{}\s]*(?:,|\.\.)[^{}\s]*\}))+/.freeze
  VAR_ASSIGN = /\A(?<name>[A-Za-z_]\w*)=(?<value>.*)\z/m.freeze
  VAR_REF = /\A\$(?:\{(?<braced>[A-Za-z_]\w*)\}|(?<bare>[A-Za-z_]\w*)(?![\w\[:]))/.freeze
  SPECIAL_VARS = %w[PWD OLDPWD RANDOM SRANDOM SECONDS EPOCHSECONDS EPOCHREALTIME LINENO HISTCMD BASHPID PPID
                    status pipestatus argv ERRNO ZSH_SUBSHELL ZSH_ARGZERO TTYIDLE].freeze
  SOURCING = %w[eval source . exec].freeze

  GIT_OPTIONS = {
    '-C' => :dir, '-c' => :override, '--exec-path' => :value, '--config-env' => :value, '--super-prefix' => :value,
    '--attr-source' => :value,
    '--git-dir' => :mover, '--work-tree' => :mover, '--namespace' => :mover
  }.freeze
  REPO_ENV = /\AGIT_(DIR|WORK_TREE|COMMON_DIR|NAMESPACE|CONFIG\w*)=/.freeze

  Heredoc = Struct.new(:delim, :dash, :owner, :reader, :body, :executable, :quoted, :shell, keyword_init: true) do
    def executable?
      executable
    end

    def shell?
      shell
    end
  end

  GitInvocation = Struct.new(:sub, :args, :raw_args, :dir, :overrides, :unresolved, :segment, :at, :cwd, :nested,
                             keyword_init: true)

  CLOSING_BRACE = /\A\}+\)*\z/.freeze
  CLOSING = /\A[)}]+\z/.freeze
  ARRAY_NAME = /\A[({]*[A-Za-z_]\w*(?:\[.*?\])?\+?=/m.freeze
  ARRAY_OPEN = /#{ARRAY_NAME}\(/.freeze
  DECLARE = /\A(?:.*[({)])?(?:typeset|declare|local|export|readonly)\z/m.freeze
  FUNCTION_NAME =/\A[\w.:@+-]+\z/.freeze
  FUNCTION_MARK = /\A([\w.:@+-]*)\(\)(.*)\z/m.freeze
  Function = Struct.new(:text, :called, :running)
  Arm = Struct.new(:dir, :moved, :level)

  attr_reader :raw, :heredocs

  def self.basename(tok)
    tok.to_s.split('/').last.to_s
  end

  def self.command_name(tok)
    basename(tok.to_s.delete('\\').delete_prefix('=').sub(/\A[({]+/, ''))
  end

  def self.xargs_marker(flags, parallel: false)
    i = flags.index { |t| t.match?(/\A-#{XARGS_SWITCHES}[IJ]\z/) }
    return flags[i + 1] if i
    return '{}' if flags.any? { |t| t.match?(/\A(?:-#{XARGS_SWITCHES}i|--replace)\z/) }

    found = flags.filter_map { |t| t[/\A(?:-#{XARGS_SWITCHES}[IJi]|--replace=)(.+)/m, 1] }.first
    found || ('{' if parallel)
  end

  def self.takes_value?(wrapper, flag)
    flag = flag.sub(/\A-#{XARGS_SWITCHES}(?=.\z)/, '-') if XARGS.include?(wrapper)
    WRAPPER_VALUE_FLAGS.fetch(wrapper, []).include?(flag)
  end

  def self.strip_prefix(tokens, flags: true)
    wrapper = nil
    i = 0
    while i < tokens.length
      t = tokens[i]
      if WRAPPERS.include?(command_name(t)) then wrapper = command_name(t)
      elsif flags && t.start_with?('-') then i += 1 if takes_value?(wrapper, t)
      elsif !t.match?(ENV_ASSIGN) && !t.match?(DURATION) then break
      end
      i += 1
    end
    tokens[i..] || []
  end

  def self.inline_code(tokens, flag = INLINE_CODE_FLAG)
    tokens.each_with_index do |tok, i|
      return tokens[i + 1] if tok.match?(flag) && tokens[i + 1]
    end
    nil
  end

  # Say when <text> is whole code - `(#i)a` is a glob as a word, but as code it's a subshell that opens with a comment. false is for words we split ourselves.
  def self.substitutions(text, heredoc: false, code: nil, zsh: false)
    encoding = text.encoding
    text = text.b
    found = []
    comments = nil
    single = double = false
    i = 0
    while i < text.length
      c = text[i]
      if single then single = c != "'"
      elsif c == '\\' then i += 1
      elsif heredoc && c != '`' && text[i, 2] != '$(' then nil
      elsif c == '$' && text[i + 1] == "'" && !double then i = ansi_end(text, i + 2)
      elsif c == "'" && !double then single = true
      elsif c == '"' then double = !double
      elsif c == '#' && !double && code != false && (code || i.zero? || text[i - 1].match?(/\s/)) && (comments ||= Tokenizer.new(text).comment_starts).include?(i)
        i = text.index("\n", i) || text.length
      elsif c == '`'
        stop = text.index(/(?<!\\)`/, i + 1) || text.length
        found << text[(i + 1)...stop]
        i = stop
      elsif text[i, 2].match?(/\A[$<>]\(/) || (text[i, 2] == '=(' && (i.zero? || !text[i - 1].match?(/[\w\]+]/)))
        tokenizer = Tokenizer.new(text, i, zsh: zsh)
        stop = tokenizer.subshell_end
        inner = text[(i + 2)...stop]
        hides = tokenizer.math_at == i && inner.include?('#') && Tokenizer.new(inner).comment_starts.any?
        found.concat(hides ? substitutions(inner, heredoc: true) : [inner])
        i = stop
      end
      i += 1
    end
    found.map { |code| code.force_encoding(encoding) }
  end

  def self.ansi_decode(text)
    bytes = text.b.gsub(/\\(x\h{1,2}|u\h{1,4}|U\h{1,8}|[0-7]{1,3}|.)/mn) do
      e = Regexp.last_match(1)
      if e.match?(/\A[uU]\h/) then [e[1..].hex.clamp(0, 0x10FFFF)].pack('U').b
      elsif e.match?(/\Ax\h/) then e[1..].hex.chr.b
      elsif e.match?(/\A[0-7]/) then (e.oct & 255).chr.b
      else ANSI_ESCAPES.fetch(e, e).b
      end
    end
    bytes.force_encoding(Encoding::UTF_8).scrub('?')
  end

  def self.trailing_closes(tok) = tok.end_with?(')') ? Tokenizer.new(tok).trailing_closes : 0

  def self.glob_hash?(line, at)
    at.positive? && ['(', '|'].include?(line[at - 1]) && line[0...at].count('`').even? && !Tokenizer.new(line).comment_starts.include?(line[0...at].bytesize)
  end

  def self.heredoc_scan_text(line)
    out = +''
    stack = []
    i = 0
    while i < line.length
      c = line[i]
      top = stack.last
      if top == :single
        stack.pop if c == "'"
        c = ' '
      elsif c == '\\'
        c = '  '
        i += 1
      elsif top == :double && line[i, 2] != '$('
        stack.pop if c == '"'
        c = ' '
      elsif (heredoc = line[i..][/\A<<-?[ \t]*(?:'[^']*'|"[^"]*")/])
        c = heredoc
        i += heredoc.length - 1
      elsif line[i, 3] == '$((' || line[i, 2] == '$[' || (line[i, 2] == '((' && stack.empty?)
        close = line[i, 2] == '$[' ? ']' : '))'
        stop = (line.index(close, i + 2) || line.length) + close.length
        c = ' ' * (stop - i)
        i = stop - 1
      elsif c == '#' && (i.zero? || line[i - 1].match?(/[ \t;&|()]/)) && !(stack.empty? && glob_hash?(line, i)) then break
      elsif c == "'" then stack << :single
      elsif c == '"' then stack << :double
      elsif c == '$' && line[i + 1] == "'"
        stop = ansi_end(line, i + 2)
        c = ' ' * (stop - i + 1)
        i = stop
      elsif line[i, 2].match?(/\A[$<>]\(/)
        stack << :sub
        c = line[i, 2]
        i += 1
      elsif c == '(' && top == :sub then stack << :sub
      elsif c == ')' && top == :sub then stack.pop
      end
      out << c
      i += 1
    end
    out
  end

  def self.ansi_end(text, from)
    i = from
    i += text[i] == '\\' ? 2 : 1 while i < text.length && text[i] != "'"
    i
  end

  def self.git_builtin?(sub)
    @git_builtins ||= Git.out(nil, '--list-cmds=builtins').to_s.split("\n")
    @git_builtins.include?(sub)
  end

  def self.git_aliases(dir, overrides = [])
    Git.aliases(dir: dir, overrides: overrides)
  end

  # <rest> must already be unquoted - a `!` alias re-quotes it into the shell code git runs
  def self.expand_git_alias(sub, rest, dir: nil, overrides: [])
    body = git_aliases(dir, overrides)[sub.to_s.downcase]
    return nil if body.nil?
    return [:shell, [body[1..], *rest.map { |a| Shellwords.escape(a) }].join(' ')] if body.start_with?('!')

    [:git, Shellwords.split(body) + rest]
  end

  def initialize(raw, zsh: false)
    @raw = raw.to_s
    @zsh = zsh
    @heredocs = []
    @unterminated = false
    @functions = {}
    @code = build_code
  end

  def unterminated?
    @unterminated
  end

  # Falls back to the raw string when parsing gave up, so we never parse our way into an allow.
  def code
    @unterminated ? @raw : @code
  end

  def git_commit?
    commands.any? do |tokens|
      words = tokens.reject { |t| t.start_with?('-') }
      GIT_WORDS.include?(words[0]) && words[1] == 'commit'
    end
  end

  def commands
    result = [[]]
    tokens.each do |tok|
      if SEPARATORS.include?(tok)
        result << [] unless result.last.empty?
      else
        result.last << tok
      end
    end
    result.reject(&:empty?)
  end

  def tokens
    @tokens ||= join_patterns(tokenizer.tokens)
  end

  def comments
    tokens.each_cons(2).filter_map { |a, b| b if a == '#' && !SEPARATORS.include?(b) }
  end

  def flag_values(*names)
    out = []
    commands.each do |toks|
      toks.each_with_index do |tok, i|
        if names.include?(tok)
          out << unquote(toks[i + 1]) if toks[i + 1]
        elsif (name = names.find { |n| tok.start_with?("#{n}=") })
          out << unquote(tok[(name.length + 1)..])
        end
      end
    end
    out
  end

  def flag?(*names)
    tokens.any? { |t| names.include?(t) || names.any? { |n| t.start_with?("#{n}=") } }
  end

  def commit_heredoc
    heredocs.find { |h| GIT_WORDS.include?(h.owner) }
  end

  def data_heredocs
    heredocs.reject(&:executable?)
  end

  def unquote(str)
    s = str.to_s
    s = s.gsub(ANSI) { "'#{ShellCommand.ansi_decode(Regexp.last_match(1)).gsub("'", %q('\\\\''))}'" } if s.include?("$'")
    return s[1..-2].to_s if s.length >= 2 && s[0] == "'" && s[-1] == "'" && !s[1..-2].include?("'")
    return s[1..-2].to_s.gsub(/\\(.)/, '\1') if s.length >= 2 && s[0] == '"' && s[-1] == '"'
    return s unless s.match?(/['"\\]/)

    words = Shellwords.split(s)
    words.length == 1 ? words.first : s
  rescue ArgumentError
    s
  end

  def git_invocations(dir:, hops: 5, walk: false, substitutions: false, &other)
    return walk_git(dir, hops: hops, walk: walk, depth: 0, subs: substitutions, &other) unless two_readings?

    calls = []
    again = []
    found = walk_git(dir, hops: hops, walk: walk, depth: 0, subs: substitutions) { |*call| calls << call }
    zsh = ShellCommand.new(raw, zsh: true).walk_git(dir, hops: hops, walk: walk, depth: 0, subs: substitutions) { |*call| again << call }
    (calls + added(again, calls)).each { |call| other&.call(*call) }
    found + added(zsh, found)
  end

  def added(again, before)
    left = before.tally
    again.reject { |call| left.fetch(call, 0).positive? && left[call] -= 1 }
  end

  # Right after an array's ) or a { zsh starts a new word, or a comment, where bash carries on with the same one, and !(a) is a glob in zsh but a subshell in bash.
  # Where an arm starts, bash reads `})` as a pattern and zsh as the end of the case.
  def two_readings?
    tokens
    tokenizer.two_ways || code.match?(/=\([^()]*\)[^\s;&|()<>}"']|(?<!\$)\{#|!\([^#]*\)#/)
  end

  def moves?
    commands.any? { |c| %w[cd pushd popd].include?(typed_name(c)) }
  end

  def wrapper_options(toks)
    wrapper = nil
    chdir = nil
    i = 0
    while i < toks.length
      t = unquote(toks[i])
      if WRAPPERS.include?(ShellCommand.command_name(t)) then wrapper = ShellCommand.command_name(t)
      elsif t.match?(ENV_ASSIGN) || t.match?(DURATION) then nil
      elsif !t.start_with?('-') || wrapper.nil? then break
      elsif wrapper == 'env' && (t == '--split-string' || t.match?(/\A-[a-zA-Z]*S\z/)) then return [toks[i + 1], chdir]
      elsif wrapper == 'env' && t.start_with?('--split-string=') then return [t.delete_prefix('--split-string='), chdir]
      elsif wrapper == 'env' && t.match?(/\A-[a-zA-Z]*S./) then return [t.sub(/\A-[a-zA-Z]*?S/, ''), chdir]
      elsif t.start_with?('--chdir=') then chdir = t.delete_prefix('--chdir=')
      elsif { 'env' => %w[-C --chdir], 'sudo' => %w[-D --chdir] }.fetch(wrapper, []).include?(t)
        chdir = unquote(toks[i + 1].to_s)
        i += 1
      elsif wrapper == 'env' && t.match?(/\A-C./) then chdir = t[2..]
      elsif ShellCommand.takes_value?(wrapper, t) then i += 1
      end
      i += 1
    end
    [nil, chdir]
  end

  protected

  attr_reader :left_in
  attr_writer :functions

  def walk_git(dir, hops:, walk:, depth:, subs: false, &other)
    start = dir
    subshells = []
    pushed = []
    vars = {}
    nest = words_open = 0
    arms = []
    defined, steps = lift_functions
    tracking = @functions.empty?
    found = segments(steps).flat_map do |all_tokens, before, after|
      typed_tokens = all_tokens.take_while { |t| t != '#' }
      next [] if typed_tokens.empty?

      raw_tokens, cases, pattern = words_open.positive? && typed_tokens.first != ')' ? [typed_tokens, 0, false] : without_header(typed_tokens)
      lone = words_open.zero? && arms.any? && subshells.length == arms.last.level && typed_tokens.one? &&
             typed_tokens.first.match?(before == ';;' ? /\)\z/ : /\A[^(].*\)\z/m) && !typed_tokens.first.start_with?('esac')
      raw_tokens = [] if lone
      pattern ||= lone
      ends = typed_tokens.first.match?(/\Aesac\)*\z/)
      if arms.any? && (pattern || ends)
        arms.last.moved ||= dir != arms.last.dir
        dir = arms.last.dir
        subshells.pop while subshells.length > arms.last.level
        dir = nil if ends && arms.pop.moved
      end
      nested = subs ? substituted(typed_tokens.join(' '), typed_tokens, dir, hops: hops, walk: walk, depth: depth, &other) : []
      around = typed_tokens.take_while { |t| t != 'case' }.grep(/\A[({]+\z/).join.count('(')
      cases.times { arms << Arm.new(dir, false, subshells.length + around) }
      nest += cases
      next nested if raw_tokens.empty?

      lead = first_word(raw_tokens) || (raw_tokens.length - 1)
      lead += 1 + (first_word(raw_tokens.drop(lead + 1)) || 0) if raw_tokens[lead] == 'coproc' && raw_tokens[lead + 1]&.start_with?('(')
      raw_tokens.take(lead + 1).sum { |t| t[/\A[({]*/].count('(') }.times { subshells << dir } if words_open.zero?
      opened = raw_tokens.first[GROUP_OPEN] || raw_tokens != typed_tokens
      closers = closers_in(raw_tokens)
      words_open, closes = paren_depth(words_open.zero? ? raw_tokens.drop(lead) : typed_tokens, words_open)
      grouped = nest.positive? || subshells.any? || opened || closes.positive? || KEYWORDS.include?(raw_tokens.first)
      nest = [nest + nesting(raw_tokens), 0].max
      known = vars.dup
      track_vars(vars, raw_tokens, tracking && !grouped && [nil, ';', "\n"].include?(before) && [nil, ';', "\n"].include?(after))
      toks = raw_tokens.dup
      (0..lead).each { |i| toks[i] = toks[i].sub(GROUP_OPEN, '') }
      closers.each { |i, count| toks[i] = toks[i][0, toks[i].length - count] }
      (((last_word(raw_tokens) || -1) + 1)...toks.length).each { |i| toks[i] = '' if toks[i].match?(CLOSING_BRACE) }
      toks = toks.reject(&:empty?).drop_while { |t| KEYWORDS.include?(t) }
      indexes = word_indexes(toks)
      bare = toks.values_at(*indexes)
      bare_words = ShellCommand.strip_prefix(bare)
      word_at = indexes[bare.length - bare_words.length] || toks.length
      words = toks[word_at..]
      split, chdir = wrapper_options(bare)
      if words.empty? && split.nil?
        closes.times { dir = subshells.pop if subshells.any? }
        next nested
      end

      name = ShellCommand.command_name(unquote(words.first.to_s))
      shell_at = bare_words.index { |w| SHELLS.include?(ShellCommand.command_name(unquote(w))) }
      code = shell_at && ShellCommand.inline_code(bare_words[shell_at..], SHELL_CODE_FLAG)
      code ||= split
      here = chdir ? moved_dir(chdir, dir, walk) : dir
      unsure = %w[| &].include?(after) || %w[| ||].include?(before) || (before == '&&' && after != '&&')
      result = nested + if %w[cd pushd popd].include?(name)
                 pushed << dir if name == 'pushd'
                 target = name == 'popd' ? pushed.pop : cd_target(bare_words, dir, walk, known)
                 dir = unsure ? nil : target
                 []
               elsif (name == 'eval' || code || callable?(words.first)) && depth >= hops
                 [too_deep(toks, here)]
               elsif callable?(words.first)
                 other&.call(words.map { |t| unquote(t) }, here, toks.map { |t| unquote(t) }, words)
                 found_inner, left = run_function(@functions[words.first], here, hops: hops, walk: walk, depth: depth, subs: subs, &other)
                 dir = unsure && left != dir ? nil : left
                 found_inner
               elsif GIT_WORDS.include?(name)
                 moved = toks[0, word_at].any? { |t| t.match?(REPO_ENV) }
                 unresolved = 'a GIT_DIR / GIT_CONFIG style variable moves the repository this guard would read' if moved
                 unresolved ||= xargs_fed(toks[0, word_at], words)
                 site = { segment: toks, cwd: here, at: word_at + 1, nested: depth.positive? }
                 resolve_git(words[1..], here, [], unresolved, hops: hops, walk: walk, depth: depth, site: site, typed: true,
                                                               subs: subs, vars: known, &other)
               elsif name == 'eval'
                 inner = reader(words[1..].map { |t| unquote(t) }.join(' '))
                 found_inner = inner.walk_git(here, hops: hops, walk: walk, depth: depth + 1, subs: subs, &other)
                 dir = nil if inner.moves?
                 found_inner
               elsif code
                 other&.call(words.map { |t| unquote(t) }, here, toks.map { |t| unquote(t) }, words) if shell_at&.positive?
                 fed = xargs_feeding(toks[0, word_at + shell_at.to_i], other)
                 reader(unquote(code)).walk_git(here, hops: hops, walk: walk, depth: depth + 1, subs: subs, &fed)
               else
                 other&.call(words.map { |t| unquote(t) }, here, toks.map { |t| unquote(t) }, words)
                 []
               end
      closes.times { dir = subshells.pop if subshells.any? }
      result
    end
    @left_in = dir
    unsure_of = dir != start || steps.any? { |t| %w[cd pushd popd].include?(t.sub(/\A[({]+/, '')) } ? nil : start
    defined.reject(&:called).each do |function|
      found += run_function(function, unsure_of, hops: hops, walk: walk, depth: depth, subs: subs, &other).first
    end
    return found unless subs

    docs = heredocs.reject { |h| h.quoted || h.shell? }.map(&:body).join("\n")
    found + substituted(docs, [], dir == start ? start : nil, hops: hops, walk: walk, depth: depth, heredoc: true, &other)
  end

  def join_patterns(toks)
    return toks unless toks.any? { |t| t.end_with?('case') }

    out = []
    starts = true
    arm = false
    i = 0
    while i < toks.length
      tok = toks[i]
      size = 1
      pattern = nil
      if tok == '#' then size = toks[i + 1] == "\n" ? 1 : 2
      elsif arm && ["\n", '&', '|'].include?(tok) then nil
      elsif arm
        size = pattern_size(toks, i)
        pattern = toks[i, size].join
        starts = Tokenizer.new(pattern).pattern_close == pattern.length
        arm = false
      elsif SEPARATORS.include?(tok)
        arm = out.last == ';' && [';', '&', '|'].include?(tok)
        starts = true
      elsif starts && tok.match?(/\A[({]*case\z/) && toks[i + 2] == 'in'
        size = 3
        arm = true
      else starts &&= KEYWORDS.include?(tok) || tok.match?(/\A[({]+\z/)
      end
      out.concat(pattern ? [pattern] : toks[i, size])
      i += size
    end
    out
  end

  def pattern_size(toks, from)
    return 1 if toks[from].match?(/\Aesac[)}]*\z/)

    stop = (from...toks.length).find { |i| toks[i] != '|' && SEPARATORS.include?(toks[i]) } || toks.length
    text = toks[from...stop].join
    [Tokenizer.new(text).pattern_close, Tokenizer.new(text).first_close].compact.uniq.each do |close|
      read = 0
      words = toks[from...stop].take_while { |t| (read += t.length) - t.length < close }
      return words.length if words.each_cons(2).all? { |a, b| [a, b].include?('|') || a == '(' || b.start_with?(')') }
    end
    1
  end

  def moved_dir(target, dir, walk)
    target.match?(Paths::UNKNOWABLE) || dir.nil? ? nil : Paths.canonical(target, base: dir, walk: walk)
  end

  def first_word(toks) = toks.index { |t| !KEYWORDS.include?(t) && !t.match?(/\A[({]+\z/) }

  def without_header(toks)
    lead = first_word(toks) or return [toks, 0, false]

    head = toks.take(lead)
    rest = toks.drop(lead)
    opens = rest.first[/\A[({]+(?=case\z)/]
    head, rest = [*head, opens], [rest.first.delete_prefix(opens), *rest.drop(1)] if opens
    name, second, third = rest
    if name == 'case' && third == 'in'
      arm = rest.drop(3)
      arm = [] if arm.one? && Tokenizer.new(arm.first).pattern_close == arm.first.length
      inner, cases, = without_header(arm)
      return [head + inner, 1 + cases, false]
    end

    cut = Tokenizer.new(name).pattern_close unless name.match?(ARRAY_OPEN)
    body = if name == 'function' || second == '()' then rest.drop(2)
           elsif second == ')' && last_word(rest.drop(2)) then rest.drop(2)
           elsif second&.match?(/\A\)(?!\d+\z)[^)}]/) then [second.delete_prefix(')'), *rest.drop(2)]
           elsif cut && cut < name.length && name[cut] != ')' then [name[cut..], *rest.drop(1)]
           elsif cut == name.length && last_word(rest.drop(1)) then rest.drop(1)
           else return [head + rest, 0, false]
           end
    inner, cases, = without_header(body)
    [head + inner, cases, true]
  end

  def last_word(toks) = word_indexes(toks).reverse.find { |i| !toks[i].match?(CLOSING) }

  def closers_in(toks)
    return {} if LIST_OPEN.include?(toks[first_word(toks) || 0]) && toks.last.start_with?('(')

    ((last_word(toks) || 0)...toks.length).to_h { |i| [i, ShellCommand.trailing_closes(toks[i])] }.select { |_, count| count.positive? }
  end

  def xargs_marker_in(prefix)
    at = prefix.index { |t| XARGS.include?(ShellCommand.command_name(unquote(t))) } or return
    parallel = ShellCommand.command_name(unquote(prefix[at])) == 'parallel'
    [parallel, ShellCommand.xargs_marker(prefix[(at + 1)..].map { |t| unquote(t) }, parallel: parallel)]
  end

  def xargs_fed(prefix, words)
    parallel, marker = xargs_marker_in(prefix) || return
    'xargs adds arguments to it from stdin' if parallel || marker.nil? || words.any? { |w| unquote(w).include?(marker) }
  end

  def xargs_feeding(prefix, other)
    _, marker = xargs_marker_in(prefix)
    return other unless marker && other

    proc { |words, dir, segment, typed, inner| other.call(words, dir, segment, typed, inner || marker) }
  end

  def segments(toks)
    out = []
    current = []
    before = nil
    toks.each do |tok|
      if !SEPARATORS.include?(tok)
        current << tok
      elsif current.any?
        out << [current, before, tok]
        current = []
        before = tok
      elsif tok != "\n"
        before = [';', ';;'].include?(before) ? ';;' : tok
      end
    end
    out << [current, before, nil] if current.any?
    out
  end

  # A glob's or an array's ) can be segments away from its (, so this is how many of them are still open, and how many )s end a subshell
  def paren_depth(toks, open)
    over = 0
    toks.each_with_index do |tok, i|
      tok = tok.sub(/\A[({]+/, '') if i.zero? && open.zero?
      Tokenizer.new(tok).pieces.each do |piece|
        if piece == '(' then open += 1
        elsif piece == ')' then open.zero? ? over += 1 : open -= 1
        end
      end
    end
    [open, over]
  end

  def substituted(text, segment, dir, hops:, walk:, depth:, heredoc: false, &other)
    codes = ShellCommand.substitutions(text, heredoc: heredoc, code: false, zsh: @zsh)
    codes |= ShellCommand.substitutions(text, heredoc: true, zsh: @zsh) if text.match?(/\A[({]*\(\(.*'/m)
    codes.flat_map do |code|
      next [too_deep(segment, dir)] if depth >= hops

      reader(code).walk_git(dir, hops: hops, walk: walk, depth: depth + 1, subs: true, &other)
    end
  end

  def tokenizer = @tokenizer ||= Tokenizer.new(code, zsh: @zsh)

  def reader(code)
    ShellCommand.new(code, zsh: @zsh).tap { |inner| inner.functions = @functions }
  end

  def callable?(word) = @functions.key?(word) && !@functions[word].running

  def run_function(function, dir, hops:, walk:, depth:, subs:, &other)
    function.called = function.running = true
    inner = reader(function.text)
    [inner.walk_git(dir, hops: hops, walk: walk, depth: depth + 1, subs: subs, &other), inner.left_in]
  ensure
    function.running = false
  end

  def lift_functions
    return [[], tokens] if tokens.none? { |t| t == 'function' || t.include?('()') }

    defined = []
    left = []
    toks = tokens.dup
    i = 0
    while i < toks.length
      starts = left.empty? || SEPARATORS.include?(left.last)
      lead, names, rest, from = (function_header(toks, i) if starts)
      next left << toks[(i += 1) - 1] unless names

      rest.empty? ? from += 1 : toks[from] = rest
      from += 1 while toks[from] == "\n"
      body, over = function_body(toks, from)
      defined << function = Function.new(body.join(' '))
      names.each { |name| @functions[name] = function }
      left.concat(lead)
      left << ')' * over if over.positive?
      i = from + body.length
    end
    [defined, left]
  end

  def line_end(toks, at) = (at...toks.length).find { |i| SEPARATORS.include?(toks[i]) } || toks.length

  def function_header(toks, at)
    line = toks[at...line_end(toks, at)]
    lead = first_word(line) or return
    opens = line[lead][/\A\(*/]
    words = [line[lead].delete_prefix(opens), *line.drop(lead + 1)]
    mark = words.index { |t| t.match?(FUNCTION_MARK) }
    keyword = words.first == 'function'
    mark ||= words.index('{') if keyword
    return unless mark

    name, rest = words[mark] == '{' ? ['', '{'] : words[mark].match(FUNCTION_MARK).captures
    names = [*words.take(mark).drop(keyword ? 1 : 0), name].reject(&:empty?)
    return if names.empty? || !names.all? { |t| t.match?(FUNCTION_NAME) }

    [line.take(lead) + (opens.empty? ? [] : [opens]), names, rest, at + lead + mark]
  end

  def function_body(toks, from)
    braces = toks[from].to_s.start_with?('{')
    return [toks[from...line_end(toks, from)], 0] unless braces || toks[from].to_s.start_with?('(')

    depth = cases = 0
    stop = (from...toks.length).find do |i|
      next if i > from && toks[i - 1] == '#'

      cases += 1 if toks[i].match?(/\A[({]*case\z/) && toks[i + 2] == 'in'
      cases -= 1 if cases.positive? && toks[i].match?(/\Aesac(?!\w)/)
      next if !braces && cases.positive? && arm_start?(toks, i)

      depth += braces ? brace_change(toks[i]) : toks[i][/\A\(*/].length - ShellCommand.trailing_closes(toks[i])
      depth <= 0
    end
    return [toks.drop(from), 0] unless stop

    body = toks[from..stop]
    over = braces ? body.last[/\)*\z/].length : -depth
    body[-1] = body.last[0, body.last.length - over]
    [body, over]
  end

  def arm_start?(toks, at)
    before = toks[0...at].reverse_each.lazy.reject { |t| t == "\n" }.first(2)
    before.first == 'in' || (before.last == ';' && [';', '&', '|'].include?(before.first))
  end

  def brace_change(tok) = tok.match?(/\A[({]+\z/) ? tok.count('{') : -tok[/\A\}*(?=\)*\z)/].to_s.length

  def resolve_git(args, dir, overrides, unresolved, hops:, walk:, depth:, site:, typed: false, subs: false, vars: {}, &other)
    indexes = typed ? word_indexes(args) : args.each_index.to_a
    words = args.values_at(*indexes)
    i = 0
    while i < words.length
      tok = unquote(words[i])
      opt, inline = tok.start_with?('--') ? tok.split('=', 2) : [tok, nil]
      kind = GIT_OPTIONS[opt]
      break if kind.nil? && !tok.start_with?('-')

      value = inline || unquote(words[i + 1])
      case kind
      when :dir then dir = dir && Paths.canonical(inline || unquote(expand(words[i + 1], vars)), base: dir, walk: walk)
      when :override then overrides += [value]
      when :mover then unresolved ||= "`git #{tok}` moves the repository this guard would read"
      end
      i += kind.nil? || inline ? 1 : 2
    end
    sub = words[i] && unquote(words[i])
    sub_at = indexes[i] || args.length
    site = site.merge(at: site[:at] + sub_at) if typed
    rest = args[(sub_at + 1)..] || []
    site = site.merge(typed: typed)
    if sub&.match?(/[$`*?\[]/)
      return [invocation(sub, rest, dir, overrides, unresolved || 'its git subcommand is only known when it runs', site)]
    end

    body = sub && Git.aliases(dir: dir, overrides: overrides)[sub.downcase]
    return [invocation(sub, rest, dir, overrides, unresolved, site)] if body.nil? || ShellCommand.git_builtin?(sub)

    too_deep = "git alias `#{sub}` nests too deep to follow"
    return [invocation(sub, rest, dir, overrides, unresolved || too_deep, site)] if depth >= hops

    plain = (typed ? without_redirects(rest) : rest).map { |a| unquote(a) }
    if body.start_with?('!')
      shell = [body[1..], *plain.map { |a| Shellwords.escape(a) }].join(' ')
      return ShellCommand.new(shell).walk_git(dir, hops: hops, walk: walk, depth: depth + 1, subs: subs, &other)
    end

    begin
      expanded = Shellwords.split(body)
    rescue ArgumentError => e
      return [invocation(sub, rest, dir, overrides, unresolved || "git alias `#{sub}` could not be split: #{e.message}", site)]
    end
    resolve_git(expanded + plain, dir, overrides, unresolved, hops: hops, walk: walk, depth: depth + 1, site: site, subs: subs, &other)
  end

  private

  def invocation(sub, rest, dir, overrides, unresolved, site)
    args = site[:typed] ? without_redirects(rest) : rest
    GitInvocation.new(sub: sub, args: args.map { |a| unquote(a) }, raw_args: rest, dir: dir,
                      overrides: overrides, unresolved: unresolved, segment: site[:segment],
                      at: sub && site[:at], cwd: site[:cwd], nested: site[:nested])
  end

  def without_redirects(toks) = toks.values_at(*word_indexes(toks))

  def word_indexes(toks)
    toks.each_index.reject do |i|
      (toks[i].match?(REDIRECT_OP) && !toks[i].match?(PROCESS_SUB)) || (i.positive? && toks[i - 1][REDIRECT_OP] == toks[i - 1])
    end
  end

  def typed_name(toks) = ShellCommand.command_name(unquote(ShellCommand.strip_prefix(without_redirects(toks)).first.to_s))

  def too_deep(segment, dir)
    GitInvocation.new(args: [], raw_args: [], dir: dir, overrides: [], unresolved: 'it nests shells or substitutions too deep to read',
                      segment: segment, cwd: dir, nested: true)
  end

  def track_vars(vars, raw_tokens, trusted)
    words = raw_tokens.map { |t| t.sub(/\A[({]+/, '').sub(/[)}]+\z/, '') }.reject(&:empty?)
    assigns = words.map { |w| w.match(VAR_ASSIGN) }
    if trusted && assigns.any? && assigns.all?
      assigns.each do |m|
        value = literal(m[:value]) unless SPECIAL_VARS.include?(m[:name])
        value ? vars[m[:name]] = value : vars.delete(m[:name])
      end
      return
    end
    return vars.clear if SOURCING.include?(typed_name(words))

    vars.delete_if { |name, _| raw_tokens.any? { |t| t.match?(/(?<![$\w{])#{name}(?!\w)/) } }
  end

  def literal(raw)
    return if raw.match?(/[$`]/)

    value = unquote(raw)
    value unless value.empty? || value.start_with?('=') || value.match?(/[\s'"\\*?\[\]{}~]/)
  end

  def expand(raw, vars)
    return raw if raw.nil? || vars.empty? || !raw.include?('$')

    out = +''
    single = double = false
    i = 0
    while i < raw.length
      c = raw[i]
      if single then single = c != "'"
      elsif c == "'" && !double then single = true
      elsif c == '\\'
        out << raw[i, 2]
        i += 2
        next
      elsif c == '"' then double = !double
      elsif c == '$' && (m = raw[i..].match(VAR_REF)) && vars.key?(name = m[:braced] || m[:bare])
        out << vars[name]
        i += m[0].length
        next
      end
      out << c
      i += 1
    end
    out
  end

  def nesting(raw_tokens)
    delta = 0
    raw_tokens.each do |t|
      lead = t[GROUP_OPEN].to_s
      word = t.delete_prefix(lead).sub(/\)+\z/, '')
      delta += lead.count('{')
      if NEST_OPEN.include?(word) then delta += 1
      elsif NEST_CLOSE.include?(word) then delta -= 1
      elsif word.match?(/\A\}+\z/) then delta -= word.length
      elsif !word.empty? && !KEYWORDS.include?(word) then break
      end
    end
    delta
  end

  def cd_target(words, dir, walk, vars = {})
    raw = expand(words[1..].reject { |t| %w[-P -L -e -@].include?(unquote(t)) }.first, vars)
    target = raw && unquote(raw)
    return Dir.home if target.nil?
    return nil if dir.nil? || target == '-' || raw.gsub(/'[^']*'|"(?:\\.|[^"\\])*"/, '').match?(GLOB)

    Paths.canonical(target, base: dir, walk: walk)
  end

  def build_code
    out = []
    pending = []
    consuming = nil

    @raw.split("\n", -1).each do |line|
      if consuming
        stripped = consuming.dash ? line.sub(/\A\t+/, '') : line
        if stripped == consuming.delim
          consuming = pending.shift
          next
        end
        out << line if consuming.shell?
        consuming.body << line << "\n"
        next
      end

      owner = command_word(line)
      scan = ShellCommand.heredoc_scan_text(line)
      scan.scan(OPENER) do |dash, sq, dq, bare|
        from, to = Regexp.last_match.offset(0)
        segment = heredoc_segment(line, scan, from, to)
        words = ShellCommand.strip_prefix(segment)
        reader = ShellCommand.command_name(words.first)
        pipe, pipe_args = piped_reader(line, scan, to)
        piped = PIPE_SHELLS.include?(pipe) || (LANGUAGES.include?(pipe) && !stdin_program?(pipe, pipe_args))
        runs = [segment.first, words.first].any? { |w| INTERPRETERS.include?(ShellCommand.command_name(w)) }
        hd = Heredoc.new(
          delim: sq || dq || bare,
          dash: dash == '-',
          owner: owner,
          reader: pipe || reader,
          body: +'',
          executable: !pipe.nil? || runs,
          shell: piped || (runs && !stdin_program?(reader, words.drop(1))),
          quoted: bare.nil?
        )
        @heredocs << hd
        pending << hd
      end
      out << line
      consuming = pending.shift
    end

    @unterminated = !(consuming.nil? && pending.empty?)
    out.join("\n")
  end

  def heredoc_segment(line, scan, from, to)
    start = scan[0...from].to_enum(:scan, SEGMENT_BREAK).map { Regexp.last_match.end(0) }.last || 0
    stop = scan.index(SEGMENT_BREAK, to) || scan.length
    words = Tokenizer.new("#{line[start...from]} #{line[to...stop]}").tokens.map { |t| unquote(t) }
    words.drop_while { |w| KEYWORDS.include?(w) || w.match?(/\A[{}]\z/) }
  end

  def stdin_program?(reader, args)
    return false unless LANGUAGES.include?(reader)

    args = args.reject.with_index { |a, i| a.match?(REDIRECT) || a.match?(/\A\d*[<>]+&?\z/) || (i.positive? && args[i - 1].match?(/\A\d*[<>]+&?\z/)) }
    code = reader == 'php' ? /\A-[a-zA-Z]*[rRBEF]/ : /\A-[a-zA-Z]*[ceEmp]/
    return false if args.any? { |a| a.match?(code) || a.match?(/\A-[a-zA-Z]+[^a-zA-Z]/) || a.match?(/\A--(?:eval|command|print)(?:=|\z)/) }

    script = args.find { |a| !a.start_with?('-') || a == '-' }
    script.nil? || script == '-'
  end

  def piped_reader(line, scan, to)
    stop = scan.index(/&&|\|\||;/, to) || scan.length
    cuts = scan[to...stop].to_enum(:scan, /\|&?/).map { Regexp.last_match.offset(0).map { |o| o + to } }
    cuts.each_with_index do |(_, from), i|
      words = ShellCommand.strip_prefix(Tokenizer.new(line[from...(cuts[i + 1]&.first || stop)]).tokens.map { |t| unquote(t) })
      name = ShellCommand.command_name(words.first)
      return [name, words.drop(1)] if PIPE_SHELLS.include?(name) || LANGUAGES.include?(name)
    end
    nil
  end

  def command_word(line)
    line.sub(/\A[ \t]*/, '').split(/[ \t]/).first.to_s.split('/').last.to_s
  end

  class Tokenizer
    PARENS = { '(' => 1, ')' => -1 }.freeze
    BRACES = { '{' => 1, '}' => -1 }.freeze
    GLUED_CLOSE = /\G\}+\)*(?![^\s;&|])/.freeze
    SUBSCRIPT = /\G\[[^\]\[\n;&|'"`$()<>\\#]*\](?=\+?=)/.freeze
    MAX_NESTING = 500
    MAX_ARRAY_NESTING = 20
    Frame = Struct.new(:depth, :arms, :armed, :over)
    REPEATED_PATTERN = /\G#+[^\s;&|()'"]*[ \t]*[()|]/.freeze
    BLANK = /(?:[ \t]|\\\n)/.freeze
    UNQUOTED_RUN = /\G(?:[^\\'"`$#\n]|\\\n)*(?:(?<!\$)\$(?:\\\n)+)?/n.freeze
    # zsh doesn't join an operator split over two lines, so `(\` then `(` is two subshells and not arithmetic.
    SPLIT_LINE = /(?<split>(?<!for\(|for \()(?<=[;&|<>()])(?:\\\n)+(?=[;&|<>()]))|\\\n/n.freeze
    MATH_HEADER = /\G(?<word>for|while|until|if|elif)#{BLANK}*(?=\(\()/.freeze
    LIST_HEADER = /\G(?<words>(?:#{LIST_OPEN.join('|')})#{BLANK}+\w+(?:#{BLANK}+(?!in\b)\w+)*)#{BLANK}*(?=\()/.freeze
    REPEAT_HEADER = /\Grepeat#{BLANK}+(?![\s;&|()<>#])/.freeze
    OPENER_WORD = /(?:#{(KEYWORDS | NEST_OPEN | %w[time]).join('|')})(?![^\s;&|()<>])/.freeze
    GLUED_OPENER = /\G(?:[({]+(?=#{OPENER_WORD})|(?:#{KEYWORDS.join('|')})(?=(?:\\\n)*\())/.freeze
    GLUED_ARM = /\G[({\s]*#{OPENER_WORD}/.freeze
    ARMS_OPEN = /\G(?:\{|in(?![^\s;&|()<>]))/.freeze
    CASE_END = /\G\}(?![^\s;&|)<>}])(?<pattern>#{BLANK}*(?:\)|\|(?!\|)))?/.freeze
    ALWAYS = /\Galways(?=\s*\{)/.freeze
    PREFIXES = /\G#{BLANK}*+(?![\s;&|)}#]|\z)/.freeze
    TIMED = /\Gtime(?:#{BLANK}+-p)?(?=#{BLANK}*\(|#{BLANK}+(?:\{|#{OPENER_WORD}))/.freeze

    attr_reader :math_at, :two_ways

    def initialize(str, at = 0, zsh: false)
      @encoding = str.to_s.encoding
      @zsh = zsh
      @two_ways = false
      @raw = @s = str.to_s.b
      @arrays = @raw.include?('=(')
      @i = at
      @unclosed = []
      @ends = {}
      @open_quotes = {}
      @cuts = []
      @comments = []
      @joined = @level = @unended = 0
    end

    def text(bytes) = bytes.force_encoding(@encoding)

    def subshell_end
      read_subshell
      @closed ? typed_at(@i - 1) : @raw.length
    end

    def comment_starts
      scan
      @comments
    end

    def pieces
      out = []
      buf = +''
      while @i < @s.length
        out << read_piece(buf)
        buf << out.last
      end
      out
    end

    def trailing_closes
      all = pieces
      lead = all.take_while { |piece| ['(', '{'].include?(piece) }.length
      opens = []
      own = all.each_index.select do |i|
        opens << i if all[i] == '('
        all[i] == ')' && (opens.pop || 0) >= [lead, 1].max && all[i - 1] != '('
      end
      all.each_index.reverse_each.take_while { |i| all[i] == ')' && !own.include?(i) }.length
    end

    def first_close
      opens = []
      buf = +''
      while @i < @s.length
        glob = !buf.empty? && @s[@i, 2] != '()'
        buf << (piece = read_piece(buf))
        opens << glob if piece == '('
        return typed_length if piece == ')' && !opens.pop && opens.empty?
      end
      nil
    end

    def pattern_close
      first = first_close
      return first unless first && @s.start_with?('(')

      depth = 0
      buf = @s[0...@i]
      while @i < @s.length && depth >= 0
        buf << (piece = read_piece(buf))
        depth += PARENS.fetch(piece, 0)
      end
      depth.negative? ? typed_length : first
    end

    def tokens = scan.map { |tok| text(tok.dup) }

    private

    def typed_at(at) = at + (2 * @cuts.count { |cut| cut <= at })

    def typed_length = text(@raw[0...typed_at(@i)]).length

    def scan
      out = []
      scope = Scope.new
      while @i < @s.length && !@frame&.over
        skip_blanks
        break if @i >= @s.length

        join_ahead

        if scope.over?(@s, @i)
          out << "\n"
          out << take(6) << "\n" if @s.match?(ALWAYS, @i)
          skip_blanks
        end
        if (sep = read_separator)
          scope.separator(sep)
          out << sep
          next
        end
        if @s[@i] == '#' && !scope.globbing?(@s[@i - 1])
          read_comment(out)
          next
        end
        next if read_case_end(out, scope) || (scope.starts && (read_header(out, scope) || read_opener(out, scope)))

        header = scope.case_header?
        tok, shape = read_token(scope)
        next if tok.empty?

        while (rest = scope.read(shape))
          out << tok[0...-rest.length] << "\n"
          tok = tok[-rest.length..]
          shape = rest
        end
        out << tok
        next read_arms_open(out, scope) if header && scope.case_header?
        next unless scope.array_closed? && !tok.match?(ARRAY_OPEN) && @s.match?(PREFIXES, @i)

        scope.separator("\n")
        out << "\n"
      end
      @frame.armed &&= scope.in_case? if @frame
      out
    end

    def join_ahead
      return if @i < @joined

      run = @s.match(UNQUOTED_RUN, @i)
      @joined = run.end(0)
      return unless run[0].include?("\\\n")

      cuts = []
      plain = run[0].gsub(SPLIT_LINE) do
        found = Regexp.last_match
        next found[:split] if found[:split]

        cuts << (@i + found.begin(0) - (2 * cuts.length))
        ''
      end
      @s = @s[0...@i] + plain + @s[@joined..]
      moved = ->(at) { at < @joined ? at : at - run[0].length + plain.length }
      @unclosed.map!(&moved)
      @open_quotes.transform_keys!(&moved)
      @ends = @ends.to_h { |from, (to, closed)| [moved[from], [moved[to], closed]] }
      @cuts = @cuts.map(&moved) + cuts
      @joined = @i + plain.length
    end

    def read_header(out, scope)
      start = @i
      comments = @comments.length
      words = read_math_header(start) || read_list_header(start) || read_repeat_header(start)
      unless words
        @i = start
        @comments = @comments.take(comments)
        return
      end
      scope.read_header(words.first)
      out.concat(words)
    end

    def read_math_header(at)
      head = @s.match(MATH_HEADER, at) or return
      @i = head.end(0)
      math = read_math
      [head[:word], math] if math
    end

    def read_math
      start = @i
      math = read_group(2)
      return math << take(1) if math && @s[@i] == ')'

      @i = start
      nil
    end

    def read_list_header(at)
      head = @s.match(LIST_HEADER, at) or return
      @i = head.end(0)
      list = read_group(1, comments: true)
      [*head[:words].split(/#{BLANK}+/), list] if list
    end

    def read_repeat_header(at)
      head = @s.match(REPEAT_HEADER, at) or return
      @i = head.end(0)
      count = +''
      count << read_piece(count) while @i < @s.length && !@s[@i].match?(/[\s;&|()<>]/)
      ['repeat', count]
    end

    def read_group(opens, comments: false)
      buf = take(opens)
      piece = nil
      depth = opens
      while @i < @s.length && depth >= opens
        next read_comment if comments && @s[@i] == '#' && [nil, ' ', "\t", "\n"].include?(piece)

        buf << (piece = read_piece(buf))
        depth += PARENS.fetch(piece, 0)
      end
      buf if depth < opens
    end

    def read_opener(out, scope)
      if (timed = @s.match(TIMED, @i))
        @i = timed.end(0)
        return out.concat(timed[0].split(/#{BLANK}+/), ["\n"])
      end
      opener = @s.match(GLUED_OPENER, @i) or return
      return if @zsh && opener[0] == '!'

      @i = opener.end(0)
      scope.read(opener[0])
      @frame.depth += opener[0].count('(') if @frame
      out << opener[0]
    end

    # zsh takes `case x { a) ls;; }` for `case x in a) ls;; esac`, and mixes of the two, so both come out as in and esac
    def read_arms_open(out, scope)
      start = @i
      comments = @comments.length
      skipped = []
      loop do
        skip_blanks
        if @s[@i] == '#'
          read_comment(skipped)
          skipped << "\n"
        elsif ["\n", ';'].include?(@s[@i]) then @i += 1
        else break
        end
      end
      join_ahead
      if (opened = @s.match(ARMS_OPEN, @i))
        @i = opened.end(0)
        scope.open_arms(braced: opened[0] == '{')
        return out.push('in', *skipped)
      end
      scope.no_arms
      @i = start
      @comments = @comments.take(comments)
    end

    def read_case_end(out, scope)
      close = @s.match(CASE_END, @i)
      return unless close && scope.case_end?

      if close[:pattern] && !scope.brace_case?
        @two_ways = true
        return unless @zsh
      end
      @i += 1
      out << "\n" unless SEPARATORS.include?(out.last)
      scope.separator("\n")
      scope.read('esac')
      out << 'esac'
    end

    def read_comment(out = [])
      @comments << typed_at(@i) unless @frame
      out << '#'
      stop = @s.index("\n", @i) || @s.length
      text = @s[(@i + 1)...stop].strip
      out << text unless text.empty?
      @i = stop
    end

    def skip_blanks
      @i += @s[@i] == '\\' ? 2 : 1 while @i < @s.length && ([' ', "\t"].include?(@s[@i]) || @s[@i, 2] == "\\\n")
    end

    def read_separator
      two = @s[@i, 2]
      if ['&&', '||'].include?(two)
        @i += 2
        return two
      end
      one = @s[@i]
      if [';', '|', '&', "\n"].include?(one) && !(two == '&>' && @s[@i + 2] != '(')
        @i += 1
        return one
      end
      nil
    end

    def array_name?(buf, arrays:, arms:)
      arm = buf[/\A.*\)/m] if arms
      (arrays || arm) && buf.delete_prefix(arm.to_s)[ARRAY_NAME] == buf.delete_prefix(arm.to_s)
    end

    def read_array
      return if @level > MAX_ARRAY_NESTING

      start = @i
      buf = take(1)
      depth = 1
      while @i < @s.length && depth.positive?
        break if @s.match?(/\G[;&|\n]/, @i) || (@s[@i] == '#' && buf.match?(/(?:\A\(|\s)\z/))

        buf << (piece = read_piece(buf))
        depth += PARENS.fetch(piece, 0)
      end
      return buf if depth.zero? && @s.match?(PREFIXES, @i)

      @i = start
      nil
    end

    def comment_after?(shape, probe)
      return false unless @s[@i] == '#' && shape.end_with?('(', ')')

      paren = probe.after(shape).paren
      paren == :pattern ? !@s.match?(REPEATED_PATTERN, @i) : paren
    end

    def glued_to_array?(piece, opens, shape, probe)
      @arrays && (opens == 1 || piece == ')') && @s.match?(/\G[^\s;&|()<>}]/, @i) && (opens == 1 || probe.after(shape).ended_array)
    end

    def closes_here?(buf, shape, probe)
      return probe.after(shape).case_end? if buf.match?(/\A\}+\z/)

      !probe.after(shape).in_pattern?
    end

    def ends_frame?(shape, probe)
      if @frame.arms && probe.after(shape).in_arm? then @frame.armed = true
      elsif @frame.depth.zero? then @frame.over = true
      else @frame.depth -= 1
      end
      @frame.over
    end

    def read_token(scope)
      arms = scope.compound?
      braced = scope.braced?
      probe = Probe.new(scope)
      buf = +''
      shape = +''
      depth = braces = 0
      while @i < @s.length
        join_ahead
        c = @s[@i]
        break if [' ', "\t", ';', '|', '&', "\n"].include?(c) &&
                 !(c == '&' && buf.match?(/\A(?:\d*[<>]+)?\z/)) && !(c == '|' && buf.match?(/\A(?:\d*>>?&?|&>>?)\z/))
        break if ['<', '>'].include?(c) && @s[@i + 1] != '(' && !buf.match?(/\A(?:\d*|&)[<>]*\z/)

        break if braced && braces.zero? && !buf.empty? && @s.match?(GLUED_CLOSE, @i) && closes_here?(buf, shape, probe)

        break if comment_after?(shape, probe)
        break if @zsh && c == '#' && scope.starts && shape.match?(/\A[({]*\{\z/)
        break if c == ')' && @frame && ends_frame?(shape, probe)

        range = math_range if math_ahead?(shape, probe)
        opens = 0
        if c == '(' && array_name?(buf, arrays: scope.assigning?, arms: arms) && (piece = read_array) then opens = 1
        elsif range&.begin == @i && @s[range].include?('#')
          piece = take(range.size)
          opens = 2
        elsif c == '[' && scope.assigning? && buf.match?(/\A[({]*\w+\z/) && (key = @s.match(SUBSCRIPT, @i)) then piece = take(key[0].length)
        else piece = read_piece(buf)
        end
        buf << piece
        shape << mask(piece, opens)
        if glued_to_array?(piece, opens, shape, probe)
          @two_ways = true
          break if @zsh
        end

        @frame.depth += 1 if @frame && piece == '('
        depth += PARENS.fetch(piece, 0)
        braces += BRACES.fetch(piece, 0)
        break if arms && piece == ')' && depth < (buf.start_with?('(') ? 1 : 0) && @s.match?(GLUED_ARM, @i)
      end
      [buf, shape]
    end

    def mask(piece, opens = 0)
      return piece if piece.length < 2

      "#{'(' * opens}#{'x' * (piece.length - (2 * opens))}#{')' * opens}"
    end

    def math_ahead?(shape, probe)
      (shape.empty? || shape.end_with?(')')) && @s.match?(/\G[({]*\(\(/, @i) && probe.after(shape).commands?
    end

    # bash skips over a quote in arithmetic and zsh doesn't, so it's only arithmetic when both of them end it in the same place
    def math_range
      return if @unended > MAX_NESTING

      found = math_ends(plain: %w[' "])
      @unended += 1 if found == :open

      found if found.is_a?(Range) && math_ends(plain: %w[' " `]) == found && [found, :open].include?(math_ends(plain: []))
    end

    def math_ends(plain:)
      start = @i
      lead = @s.match(/\G[({]+/, @i).end(0)
      opens = []
      closes = {}
      while @i < @s.length && (@i < lead || opens.any?)
        at = @i
        piece = plain.include?(@s[@i]) ? take(1) : read_piece('x')
        opens << at if piece == '('
        closes[opens.pop] = at if piece == ')'
      end
      found = (start...lead).find { |from| closes.key?(from + 1) && closes[from] == closes[from + 1] + 1 }
      return found..closes[found] if found

      :open if opens.any?
    ensure
      @i = start
    end

    def read_piece(before)
      pair = @s[@i, 2]
      case pair[0]
      when "'" then read_single
      when '"', '`' then read_double
      when '\\' then read_escaped
      when '$', '<', '>', '='
        if pair[1] == '(' && (pair[0] != '=' || before.match?(/\A[({]*\z/)) then read_subshell
        elsif pair == "$'" then read_ansi
        elsif pair == '${' then read_parameter
        elsif pair == '$[' then @s.match?(/\G\$\[[^\]\n]*\]/, @i) ? read_bracket_math : take(1)
        else take(1)
        end
      else take(1)
      end
    end

    def take(count)
      piece = @s[@i, count]
      @i += count
      piece
    end

    def read_escaped
      piece = take(2)
      piece == "\\\n" ? '' : piece
    end

    def read_single
      start = @i
      @i = (@s.index("'", @i + 1) || @s.length) + 1
      @s[start...@i]
    end

    def read_bracket_math
      start = @i
      buf = take(2)
      depth = 1
      while @i < @s.length && depth.positive?
        buf << (piece = read_piece(buf))
        depth += { '[' => 1, ']' => -1 }.fetch(piece, 0)
      end
      return buf if depth.zero?

      @i = start
      take(1)
    end

    def read_double
      start = @i
      if @open_quotes.key?(start)
        @i = @s.length
        @closed = false
        return @open_quotes[start].dup
      end
      close = @s[@i]
      buf = take(1)
      while @i < @s.length && @s[@i] != close
        buf << ((read_nested if close == '"') || (@s[@i] == '\\' ? read_escaped : take(1)))
      end
      @closed = @i < @s.length
      @closed ? buf << take(1) : @open_quotes[start] = buf.dup
      buf
    end

    def read_nested
      start = @i
      return if @unclosed.include?(start)

      piece = case @s[@i, 2]
              when '$(' then read_subshell
              when '${' then read_parameter(quoted: true)
              when /\A`/ then read_double
              else return
              end
      return piece if @closed

      @unclosed << start
      @i = start
      nil
    end

    def read_ansi
      start = @i
      @i = ShellCommand.ansi_end(@s, @i + 2) + 1
      @s[start...@i]
    end

    def nested
      @level += 1
      yield
    ensure
      @level -= 1
    end

    def read_parameter(quoted: false) = nested { parameter(quoted) }

    def flat_end(start)
      depth = 0
      at = start + 1
      while (at = @s.index(/\\.|[()]/m, at))
        depth += PARENS.fetch(@s[at], 0)
        return [at + 1, true] if depth.zero?

        at += @s[at] == '\\' ? 2 : 1
      end
      [@s.length, false]
    end

    def parameter(quoted)
      if @level > MAX_NESTING
        @closed = true
        return take(2)
      end
      buf = take(2)
      open = true
      while @i < @s.length && open
        open = @s[@i] != '}'
        buf << (quoted && @s[@i] == "'" ? take(1) : read_piece(buf))
      end
      @closed = !open
      buf
    end

    def read_subshell
      start = @i
      found = nested { @ends[start] || find_end(start) }
      @ends[start] = found
      @i, @closed = found
      @s[start...@i]
    end

    def find_end(start)
      return flat_end(start) if @level > MAX_NESTING

      @i = start + 1
      if @s[start, 3] == '$((' && (range = math_range)&.begin == @i
        @math_at = start
        return [range.end + 1, true]
      end

      closed, armed = scan_subshell(start + 2)
      closed, = scan_subshell(start + 2, arms: false) if !closed && armed
      if !closed && @s[start, 3] == '$(('
        @i = start + 1
        closed = !read_group(1).nil?
        @i -= 1
      end
      [closed ? @i + 1 : @s.length, closed]
    end

    def scan_subshell(from, arms: true)
      outer = @frame
      @i = from
      @frame = Frame.new(0, arms, false, false)
      scan
      [@frame.over, @frame.armed]
    ensure
      @frame = outer
    end
  end

  class Probe
    def initialize(scope)
      @scope = scope
      @read = 0
    end

    def after(shape)
      rest = shape[@read..]
      return @scope if rest.empty?

      scope = @read.zero? ? @scope.after(rest) : @scope.dup.tap { |s| s.read_on(rest) }
      @scope, @read = scope, shape.length if rest.end_with?(')')
      scope
    end
  end

  class Scope
    CONDITIONS = { 'if' => :condition, 'elif' => :condition, 'while' => :loop, 'until' => :loop }.freeze
    UNTIL_CLOSED = %i[condition loop header].freeze
    CASES = %i[case brace_case].freeze
    AFTER_CLOSE = /\G(?:then|do|else|elif|always|#{NEST_CLOSE.join('|')})(?![^\s;&|()<>])/.freeze
    ENDED = /\G[;|&\n)}#]/.freeze
    REDIRECTED = /\G(?:&>|\d*[<>](?!\())/.freeze

    TEST_OPERATOR = /\A(?:[=!]=|=~?|-\w+|[<>])\z/.freeze

    attr_reader :starts, :paren, :ended_array

    def initialize
      @open = []
      @starts = true
      @closed = @testing = @target = @assigning = @into = @array = @declaring = @paren = @new_arm = false
    end

    def initialize_copy(other)
      super
      @open = @open.dup
    end

    def after(shape)
      dup.tap { |scope| shape = scope.read(shape) until shape.to_s.empty? }
    end

    def commands? = @starts && !@testing && @arm != :pattern && !in_glob?

    def globbing?(before)
      return false unless before == '|'

      @testing || @open.last == :word || (@arm == :pattern && !CASES.include?(@open.last))
    end

    def in_case? = @open.intersect?(CASES)

    def in_arm? = !@testing && CASES.include?(@open.reverse_each.find { |o| ['(', :word, :array, *CASES].include?(o) })

    def in_pattern? = @arm == :pattern

    def case_header? = @arm == :header && @open.last == :case

    def no_arms = @arm = nil

    def open_arms(braced:)
      @open[-1] = :brace_case if braced
      read('in')
      @arm = :pattern
      @new_arm = true
    end

    def case_end?
      return false if @testing || @arm == :header || (@arm == :pattern && !@new_arm)

      brace_case? || (@new_arm && @open.last == :case)
    end

    def brace_case? = @open.reverse_each.find { |o| !UNTIL_CLOSED.include?(o) } == :brace_case

    def assigning? = @starts || @assigning

    def array_closed? = @array

    def separator(sep)
      if @ended == ';' && sep != "\n" && in_case?
        @open = @open.take(@open.rindex { |o| CASES.include?(o) } + 1)
        @arm = :pattern
        @new_arm = true
      elsif @arm == :grouped then @arm = sep == '|' ? :pattern : nil
      end
      @ended = sep
      @starts = true
      @closed = @target = @assigning = @into = @array = @declaring = false
      @open.pop if @open.last == :header
      @testing = false if [';', '&'].include?(sep)
    end

    def over?(text, at)
      return false if !@closed || @target || text.match?(REDIRECTED, at) || text.match?(ENDED, at)

      word = text.match?(AFTER_CLOSE, at)
      return false unless word || (!@array && UNTIL_CLOSED.include?(@open.last))

      @open.pop unless word
      @closed = false
      @starts = true
    end

    def read(tok)
      @starts ||= @new_arm && tok.match?(/\Aesac\)*\z/)
      @paren = @new_arm = false
      @word_starts = true
      @ended = nil
      @arm = nil if @arm == :grouped && !tok.start_with?(')')
      @declaring ||= (assigning? || tok.include?(')')) && tok.match?(DECLARE)
      @arrays = assigning? || @declaring
      @assigning = assigning? && (@into || redirect?(tok) || tok.match?(ARRAY_NAME))
      @into = redirect?(tok) && tok[REDIRECT_OP] == tok
      if @closed && (@target || redirect?(tok))
        @target = @into
        read_brackets(tok, false)
        return
      end
      return read_part(tok) unless tok.include?(')')

      read_parts(tok)
    end

    def read_on(shape)
      shape = read_parts(shape, going: true)
      shape = read(shape) until shape.to_s.empty?
    end

    def read_header(word)
      read(word)
      @open << :header unless CONDITIONS.key?(word)
      @starts = @closed = true
    end

    def braced? = @open.intersect?(['{', :brace_case])

    def compound? = @open.intersect?([*CASES, *UNTIL_CLOSED])

    private

    def redirect?(tok) = tok.match?(REDIRECT_OP) && !tok.match?(PROCESS_SUB)

    def brackets(tok) = tok.scan(/[(){}]|[^(){}]+/)

    def read_parts(tok, going: false)
      parts = brackets(tok).slice_after(')').map(&:join)
      parts.each_with_index do |part, i|
        return parts.drop(i).join if (going || i.positive?) && over?(part, 0)

        read_part(part)
      end
      nil
    end

    def read_part(part)
      @closed = @array = @ended_array = false
      if @testing
        return read_test(part) unless part.match?(/\A\]\]\)?\z/)

        @testing = false
        @closed = true
        return read_brackets(part.delete_prefix(']]'), false)
      end
      began = @starts
      if began
        opens = part[GROUP_OPEN].to_s
        @paren = opens.end_with?('(') && !in_glob? && open_paren
        @open.concat(opens.chars.map { |open| open == '(' ? paren_kind(began) : open })
        part = part.delete_prefix(opens)
        word = part.sub(/[)}]+\z/, '')
        part = part.delete_prefix(word) if !(word == 'case' && part != word) && read_word(word)
      end
      @starts &&= part.match?(/\A[)}]*\z/)
      read_brackets(part, began)
      nil
    end

    def read_word(word)
      case word
      when '[['
        @testing = true
        @tests = []
        @operand = false
      when 'case'
        @open << :case
        @arm = :header
      when 'esac'
        @arm = nil
        @closed = close(*CASES)
      when 'fi', 'done' then @closed = true
      when 'then' then @open.pop if @open.last == :condition
      when 'do' then @open.pop if %i[loop header].include?(@open.last)
      when *CONDITIONS.keys then @open << CONDITIONS[word]
      end
      @starts = !@testing && word != 'case'
      @closed || @testing || %w[case time coproc].include?(word) || KEYWORDS.include?(word)
    end

    def read_brackets(tok, began)
      return unless tok.match?(/[(){}]/)

      braces = 0
      last = nil
      closing = tok[/[)}]*\z/].length
      pieces = brackets(tok)
      pieces.each_with_index do |piece, i|
        before = last
        last = piece
        @closed = false unless [')', '}'].include?(piece)
        @array = false
        case piece
        when '('
          kind = @arrays && before&.end_with?('=') ? :array : paren_kind(began && before.nil?)
          @open << kind
          @paren = kind != :word && open_paren
        when ')'
          glob = in_glob? && @open.last == :word && before != '('
          kind = close('(', :word, :array)
          @ended_array = kind == :array
          @array = @ended_array && !@declaring
          @closed = kind == :array || kind == '(' || (began && before == '(')
          pattern = %i[pattern grouped].include?(@arm)
          @paren = pattern_paren(kind) || !(glob || @ended_array)
          @starts = true if pattern || !glob
        when '{' then braces += 1
        when '}'
          next braces -= 1 if braces.positive?
          next if i < pieces.length - closing

          @closed = !close('{').nil?
          @starts ||= @closed
        end
      end
    end

    def read_test(part)
      lead = @word_starts
      @word_starts = false
      brackets(part).each do |piece|
        case piece
        when '('
          @tests += [lead && !@operand && @tests.last != :glob ? :group : :glob]
          @paren = @tests.last == :group
        when ')'
          @paren = @tests.last == :group
          @tests = @tests[0...-1]
        else lead = @paren = false
        end
      end
      @operand = part.match?(TEST_OPERATOR)
      nil
    end

    def in_glob? = %i[word array].include?(@open.last)

    def paren_kind(began) = began && !in_glob? ? '(' : :word

    def open_paren = @arm == :grouped ? :pattern : @arm != :pattern

    def pattern_paren(kind)
      if kind.nil? then @arm = nil
      elsif %i[pattern grouped].include?(@arm) && CASES.include?(@open.last)
        @arm = :grouped
        :pattern
      end
    end

    def close(*kinds)
      at = @open.rindex { |o| kinds.include?(o) || CASES.include?(o) }
      return unless at && kinds.include?(@open[at])

      @open.slice!(at..).first
    end
  end
end
