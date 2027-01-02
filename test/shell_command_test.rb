# frozen_string_literal: true

require 'minitest/autorun'
require 'timeout'
require 'tmpdir'
require_relative '../lib/common/shell_command'

class ShellCommandTest < Minitest::Test
  def test_doc_write_quoting_a_commit_is_not_a_commit
    cmd = <<~CMD
      cat > a.md <<'EOF'
      Prefer `git commit -m "Subject"` with no body.
      EOF
    CMD
    refute ShellCommand.new(cmd).git_commit?
  end

  def test_real_commit_is_a_commit
    assert ShellCommand.new('git commit -m "Subject"').git_commit?
  end

  def test_commit_tree_is_not_a_commit
    refute ShellCommand.new('git commit-tree abc -p def').git_commit?
  end

  def test_commit_hidden_in_a_shell_heredoc_is_still_found
    cmd = <<~CMD
      bash <<'SH'
      git commit -m "Subject"
      SH
    CMD
    assert ShellCommand.new(cmd).git_commit?
  end

  def test_commit_hidden_in_an_ssh_heredoc_is_still_found
    cmd = <<~CMD
      ssh host <<'EOS'
      cd /r && git commit -m "Subject"
      EOS
    CMD
    assert ShellCommand.new(cmd).git_commit?
  end

  def test_commit_in_a_heredoc_a_shell_reads_after_cd_or_a_pipe_is_found
    ["cd /r && bash <<'SH'", "cat <<'SH' | sudo bash", "env A=1 sh -s <<'SH'"].each do |opener|
      assert ShellCommand.new("#{opener}\ngit commit -m \"Subject\"\nSH\n").git_commit?, opener
    end
  end

  def test_an_interpreter_heredoc_body_is_not_shell_code
    openers = ShellCommand::LANGUAGES.map { |l| "#{l} <<'EOF'" } +
              ["python3 - <<'EOF'", "cd /r && python3 - <<'EOF'", "sudo -u bob ruby <<'EOF'", 'node 2>&1 <<EOF',
               "env A=1 python3 <<'EOF'", "if true; then perl <<'EOF'", "time python3 -u <<'EOF'", "python3 -u - <<'EOF'",
               "ruby -rjson <<'EOF'", "python3 > out <<'EOF'", "cat <<'EOF' | python3", "python3 <<'A' <<'EOF'\nx\nA"]
    openers.each do |opener|
      parsed = ShellCommand.new("#{opener}\ngit commit -m \"Subject\"\nEOF\n")
      refute parsed.git_commit?, opener
      assert parsed.heredocs.first.executable?, opener
      refute parsed.heredocs.first.shell?, opener
    end
    assert_equal 'python3', ShellCommand.new("cd /r && python3 - <<'EOF'\nx\nEOF\n").heredocs.first.reader
    assert ShellCommand.new("python3 <<'EOF' && git commit -m \"Real\"\nprint(1)\nEOF\n").git_commit?
  end

  def test_a_heredoc_an_interpreter_reads_as_stdin_data_stays_shell_code
    ["python3 -c 'import os,sys; os.system(sys.stdin.read())' <<'EOF'", "perl -e 'system(<STDIN>)' <<'EOF'",
     "ruby -we 'system(STDIN.read)' <<'EOF'", "xargs -I{} python3 -c 'import os;os.system(\"{}\")' <<'EOF'",
     "python3 tool.py <<'EOF'", "python3 \"$script\" <<'EOF'", "python3 -m runner <<'EOF'",
     "ruby <<'EOF' -e 'system(STDIN.read)'", "python3 <<'EOF' | bash", "python3 -W ignore <<'EOF'", "ruby -e'system(STDIN.read)' <<'EOF'",
     "python3 -c\"import os,sys; os.system(sys.stdin.read())\" <<'EOF'", "node --eval='x' <<'EOF'", "perl -pe'1' <<'EOF'", "php -r'$f=\"sys\".\"tem\";$f(stream_get_contents(STDIN));' <<'EOF'",
     "php -R'system($argn);' <<'EOF'", "php -B 'x' <<'EOF'",
     "cat <<'EOF' | python3 -c 'import os; os.system(input())'"].each do |opener|
      parsed = ShellCommand.new("#{opener}\ngit commit -m \"Subject\"\nEOF\n")
      assert parsed.heredocs.first.shell?, opener
      assert parsed.git_commit?, opener
    end
  end

  def test_an_interpreter_earlier_on_the_line_does_not_own_a_later_heredoc
    ["rake t; cat >> t.rb <<'EOF'", "make t && cat <<'EOF'", "sudo true; cat > x <<EOF"].each do |opener|
      parsed = ShellCommand.new("#{opener}\nx = 2 * 3\nEOF\n")
      refute parsed.heredocs.first.executable?, opener
      refute parsed.heredocs.first.shell?, opener
      refute_includes parsed.tokens, '*', opener
    end
    assert ShellCommand.new("rake t; bash <<'SH'\ngit commit -m \"Subject\"\nSH\n").git_commit?
  end

  def test_here_string_is_not_a_heredoc
    cmd = <<~CMD
      grep -q x <<<yes
      cat > a.md <<'EOF'
      Prefer `git commit -m "Subject"`.
      EOF
    CMD
    parsed = ShellCommand.new(cmd)
    refute parsed.unterminated?
    refute parsed.git_commit?
  end

  def test_digit_leading_delimiter
    cmd = <<~CMD
      cat > a.md <<'2DOC'
      Prefer `git commit -m "Subject"`.
      2DOC
    CMD
    parsed = ShellCommand.new(cmd)
    refute parsed.unterminated?
    refute parsed.git_commit?
  end

  def test_dashed_delimiter
    cmd = <<~CMD
      cat > a.md <<'DOC-MSG'
      Prefer `git commit -m "Subject"`.
      DOC-MSG
    CMD
    parsed = ShellCommand.new(cmd)
    refute parsed.unterminated?
    refute parsed.git_commit?
  end

  def test_dash_heredoc_strips_leading_tabs_from_terminator
    cmd = "cat > a.md <<-EOF\n\tPrefer `git commit`.\n\tEOF\n"
    parsed = ShellCommand.new(cmd)
    refute parsed.unterminated?
    refute parsed.git_commit?
  end

  def test_plain_heredoc_does_not_terminate_on_an_indented_delimiter
    cmd = "cat > a.md <<EOF\nbody\n  EOF\n"
    assert ShellCommand.new(cmd).unterminated?
  end

  def test_two_heredocs_on_one_line
    cmd = "cat <<'A' <<'B' > f\nfirst `git commit`\nA\nsecond `git commit`\nB\n"
    parsed = ShellCommand.new(cmd)
    refute parsed.unterminated?
    refute parsed.git_commit?
    assert_equal 2, parsed.heredocs.length
  end

  def test_unterminated_heredoc_falls_back_to_raw
    cmd = "cat > a.md <<'EOF'\ngit commit -m \"Subject\"\n"
    parsed = ShellCommand.new(cmd)
    assert parsed.unterminated?
    assert_equal cmd, parsed.code
    assert parsed.git_commit?
  end

  def test_collects_every_message_value_not_just_the_first
    cmd = 'git commit -m "Subject" -m "Body paragraph."'
    assert_equal ['Subject', 'Body paragraph.'], ShellCommand.new(cmd).flag_values('-m', '--message')
  end

  def test_collects_message_with_equals_form
    cmd = 'git commit --message="Subject"'
    assert_equal ['Subject'], ShellCommand.new(cmd).flag_values('-m', '--message')
  end

  def test_single_quoted_message
    cmd = "git commit -m 'Subject here'"
    assert_equal ['Subject here'], ShellCommand.new(cmd).flag_values('-m', '--message')
  end

  def test_commit_heredoc_is_attributed_to_git
    cmd = <<~CMD
      git commit -F - <<'EOF'
      Subject
      EOF
    CMD
    parsed = ShellCommand.new(cmd)
    refute_nil parsed.commit_heredoc
    assert_equal "Subject\n", parsed.commit_heredoc.body
  end

  def test_doc_heredoc_is_not_attributed_to_git
    cmd = <<~CMD
      cat > a.md <<'EOF'
      Some prose.
      EOF
      git commit -m "Subject"
    CMD
    parsed = ShellCommand.new(cmd)
    assert parsed.git_commit?
    assert_nil parsed.commit_heredoc
    assert_equal ['Subject'], parsed.flag_values('-m')
  end

  def test_separators_split_commands
    parsed = ShellCommand.new('cd /r && git commit -m "S"')
    assert_equal 2, parsed.commands.length
    assert parsed.git_commit?
  end

  def test_flag_detection
    assert ShellCommand.new('git commit --amend --no-edit').flag?('--amend')
    refute ShellCommand.new('git commit -m "x"').flag?('--amend')
  end

  def test_semicolon_in_a_quoted_message_does_not_split
    parsed = ShellCommand.new('git commit -m "Subject; not a separator"')
    assert_equal ['Subject; not a separator'], parsed.flag_values('-m')
  end

  def with_repo
    Dir.mktmpdir('shell-command') do |dir|
      system('git', 'init', '-q', dir, exception: true)
      system('git', '-C', dir, 'config', 'alias.pu', 'push -u origin HEAD', exception: true)
      system('git', '-C', dir, 'config', 'alias.del', '!git branch -D $1 & git push -d origin', exception: true)
      system('git', '-C', dir, 'config', 'alias.multi', "!echo one\necho two", exception: true)
      yield dir
    end
  end

  def test_plain_git_alias_splices_in_ahead_of_the_args
    with_repo do |dir|
      assert_equal [:git, %w[push -u origin HEAD --dry-run]],
                   ShellCommand.expand_git_alias('pu', ['--dry-run'], dir: dir)
    end
  end

  def test_shell_git_alias_appends_the_args_requoted
    with_repo do |dir|
      assert_equal [:shell, "git branch -D $1 & git push -d origin austin/x\\ y"],
                   ShellCommand.expand_git_alias('del', ['austin/x y'], dir: dir)
    end
  end

  def test_multi_line_alias_value_survives
    with_repo do |dir|
      assert_equal [:shell, "echo one\necho two"], ShellCommand.expand_git_alias('multi', [], dir: dir)
    end
  end

  def test_non_alias_is_nil
    with_repo { |dir| assert_nil ShellCommand.expand_git_alias('status', [], dir: dir) }
  end

  def test_command_line_config_alias_is_seen
    with_repo do |dir|
      assert_equal [:git, %w[push origin main]],
                   ShellCommand.expand_git_alias('sneak', [], dir: dir, overrides: ['alias.sneak=push origin main'])
    end
  end

  def test_quotes_inside_a_word_are_removed
    parsed = ShellCommand.new(%(git -c alias.pu='push -u origin HEAD' pu))
    assert_equal 'alias.pu=push -u origin HEAD', parsed.unquote(parsed.commands.first[2])
  end

  def test_strip_prefix_drops_env_wrappers_their_flags_and_durations
    assert_equal %w[git status], ShellCommand.strip_prefix(%w[FOO=1 timeout 5s nice -n 10 git status])
    assert_equal %w[git push], ShellCommand.strip_prefix(%w[/usr/bin/env A=b noglob stdbuf -oL git push])
    assert_equal %w[git log], ShellCommand.strip_prefix(%w[doas xargs -n 1 git log])
    assert_equal %w[make], ShellCommand.strip_prefix(%w[timeout 1.5m make])
  end

  def test_strip_prefix_without_flags_keeps_a_leading_flag
    assert_equal %w[-x kubectl], ShellCommand.strip_prefix(%w[sudo -x kubectl], flags: false)
    assert_equal %w[kubectl], ShellCommand.strip_prefix(%w[FOO=1 timeout 30 kubectl], flags: false)
  end

  def test_strip_prefix_of_nothing_but_wrappers_is_empty
    assert_empty ShellCommand.strip_prefix(%w[env FOO=1])
  end

  def test_inline_code_takes_the_word_after_the_flag
    assert_equal '"puts 1"', ShellCommand.inline_code(['ruby', '-e', '"puts 1"'])
    assert_equal 'x', ShellCommand.inline_code(%w[python3 --command x])
    assert_nil ShellCommand.inline_code(%w[ruby -e])
    assert_nil ShellCommand.inline_code(%w[bash -lc x])
    assert_equal 'x', ShellCommand.inline_code(%w[bash -lc x], ShellCommand::SHELL_CODE_FLAG)
  end

  def test_basename
    assert_equal 'git', ShellCommand.basename('/usr/bin/git')
    assert_equal 'git', ShellCommand.basename('git')
    assert_equal '', ShellCommand.basename(nil)
  end

  def invocations(cmd, dir, **opts)
    ShellCommand.new(cmd).git_invocations(dir: dir, **opts).map(&:to_h)
  end

  def test_git_invocation_reads_dir_and_overrides
    with_repo do |dir|
      sub = File.join(dir, 'sub')
      Dir.mkdir(sub)
      found = invocations('git -C sub -c core.x=1 --no-pager status -s', dir)
      assert_equal [{ sub: 'status', args: ['-s'], raw_args: ['-s'], dir: File.realpath(sub),
                      overrides: ['core.x=1'], unresolved: nil,
                      segment: %w[git -C sub -c core.x=1 --no-pager status -s], at: 6, cwd: dir, nested: false }], found
    end
  end

  def test_git_invocation_follows_a_plain_alias
    with_repo do |dir|
      found = invocations('git pu --dry-run', dir).first
      assert_equal 'push', found[:sub]
      assert_equal %w[-u origin HEAD --dry-run], found[:args]
    end
  end

  def test_git_invocation_follows_the_g_word_and_an_alias_with_global_options
    with_repo do |dir|
      system('git', '-C', dir, 'config', 'alias.cpu', '-c push.default=current push', exception: true)
      found = invocations('g cpu', dir).first
      assert_equal 'push', found[:sub]
      assert_equal ['push.default=current'], found[:overrides]
    end
  end

  def test_git_invocation_recurses_into_a_shell_alias
    with_repo do |dir|
      found = invocations('git del austin/x', dir)
      assert_equal [%w[branch -D $1], %w[push -d origin austin/x]], found.map { |f| [f[:sub], *f[:args]] }
    end
  end

  def test_git_invocation_sees_a_command_line_alias
    with_repo do |dir|
      found = invocations("git -c alias.sneak='push origin main' sneak", dir).first
      assert_equal ['push', %w[origin main]], [found[:sub], found[:args]]
    end
  end

  def test_git_invocation_tracks_cd_for_the_alias_lookup
    with_repo do |dir|
      system('git', '-C', dir, 'config', 'alias.onlyhere', 'push', exception: true)
      Dir.mktmpdir('elsewhere') do |other|
        assert_equal 'onlyhere', invocations('git onlyhere', other).first[:sub]
        found = invocations("cd #{dir} && git onlyhere", other).first
        assert_equal ['push', File.realpath(dir)], [found[:sub], found[:dir]]
        assert_equal 'push', invocations("(cd #{dir} && git onlyhere)", other).first[:sub]
      end
    end
  end

  def test_git_invocation_cd_without_a_knowable_target
    with_repo do |dir|
      assert_nil invocations('cd - && git status', dir).first[:dir]
      assert_equal Dir.home, invocations('cd && git status', dir).first[:dir]
      assert_nil invocations('cd "$X" && git status', dir).first[:dir]
      assert_nil invocations('git -C $X status', dir).first[:dir]
    end
  end

  def test_git_invocation_walk_resolves_a_missing_path_under_a_real_parent
    Dir.mktmpdir('walk') do |dir|
      link = File.join(dir, 'link')
      File.symlink(dir, link)
      assert_equal File.join(link, 'gone'), invocations('git -C gone status', link).first[:dir]
      assert_equal File.join(File.realpath(dir), 'gone'), invocations('git -C gone status', link, walk: true).first[:dir]
    end
  end

  def test_git_invocation_recurses_into_bash_c
    with_repo do |dir|
      found = invocations(%(bash -lc "git -C #{dir} pu"), Dir.home)
      assert_equal ['push', File.realpath(dir)], [found.first[:sub], found.first[:dir]]
    end
  end

  def test_git_invocation_skips_keywords_and_wrappers
    with_repo do |dir|
      assert_equal %w[push], invocations('if timeout 5 git pu; then echo ok; fi', dir).map { |f| f[:sub] }
    end
  end

  def test_git_invocation_keeps_raw_args_alongside_unquoted_ones
    with_repo do |dir|
      found = invocations('git commit -m "$(cat f)"', dir).first
      assert_equal ['-m', '"$(cat f)"'], found[:raw_args]
      assert_equal ['-m', '$(cat f)'], found[:args]
    end
  end

  def test_git_invocation_leaves_redirects_out_of_args
    with_repo do |dir|
      ['2>&1', '>/dev/null', '2>/dev/null', '&>/dev/null', '> /dev/null 2>&1', '2> /dev/null', '>& /dev/null', '>| out',
       '< in', "<<'EOF'\nx\nEOF", "<<- EOF\nx\nEOF", '<<< "a b"', '> >(tee log)', '2>&1 | tail -1'].each do |redirect|
        assert_equal %w[--ff-only origin/main], invocations("git merge --ff-only origin/main #{redirect}", dir).first[:args], redirect
      end
      assert_equal %w[--ff-only origin/main], invocations('git merge 2>&1 --ff-only >log origin/main', dir).first[:args]
      assert_equal %w[origin/main 2>&1], invocations('git merge origin/main 2>&1', dir).first[:raw_args]
      assert_equal %w[-u origin HEAD], invocations('git pu 2>&1', dir).first[:args]
    end
  end

  REDIRECTS = ['2>/dev/null', '2> /dev/null', '>/dev/null 2>&1', '&>/dev/null', '&>> /dev/null', '>|/dev/null', '>| /dev/null',
               '< in', '<<< "a b"', '2> >(tee log)'].freeze

  def test_git_invocation_reads_past_a_redirect_before_its_subcommand
    with_repo do |dir|
      real = File.realpath(dir)
      REDIRECTS.each do |redirect|
        ["git #{redirect} push origin x", "git -C #{dir} #{redirect} push origin x", "git -C #{redirect} #{dir} push origin x",
         "#{redirect} git push origin x", "FOO=1 #{redirect} git push origin x", "sudo #{redirect} -u me git push origin x",
         "(#{redirect} git push origin x)", "env #{redirect} -C #{dir} git push origin x"].each do |cmd|
          found = invocations(cmd, dir)
          assert_equal [['push', %w[origin x], real]], found.map { |i| [i[:sub], i[:args], File.realpath(i[:dir])] }, cmd
          assert_equal 'push', found.first[:segment][found.first[:at]], cmd
        end
      end
      assert_equal %w[-u origin HEAD], invocations('git 2>/dev/null pu', dir).first[:args]
    end
  end

  def test_a_redirect_before_a_cd_an_eval_or_a_shells_code_is_read_past
    with_repo do |dir|
      real = File.realpath(dir)
      ["2>/dev/null cd #{dir} && git push", "cd 2>/dev/null #{dir} && git push", "cd #{dir} &>/dev/null && git push",
       "2>/dev/null eval 'cd #{dir} && git push'", "bash -c 2>/dev/null 'cd #{dir} && git push'"].each do |cmd|
        assert_equal [['push', real]], invocations(cmd, Dir.home).map { |i| [i[:sub], i[:dir]] }, cmd
      end
      assert_nil invocations("eval '2>/dev/null cd #{dir}'; git push", dir).first[:dir]
    end
  end

  def test_the_block_gets_other_commands_from_their_command_word
    seen = []
    ShellCommand.new('2>/dev/null rm -rf x 2>&1; >out').git_invocations(dir: Dir.home) { |words, _, toks| seen << [words, toks] }
    assert_equal [[%w[rm -rf x 2>&1], %w[2>/dev/null rm -rf x 2>&1]]], seen
  end

  def test_a_quoted_redirect_or_a_process_substitution_before_the_subcommand_stays_a_word
    with_repo do |dir|
      assert_equal '2>&1', invocations('git "2>&1" push', dir).first[:sub]
      assert_equal '<(echo x)', invocations('git <(echo x) push', dir).first[:sub]
      assert_empty invocations('"2>&1" git push', dir)
      assert_empty invocations('<(echo x) git push', dir)
    end
  end

  def test_git_invocation_keeps_a_quoted_redirect_and_a_process_substitution_in_args
    with_repo do |dir|
      assert_equal ['-m', '2>&1', '> x'], invocations(%(git commit -m "2>&1" '> x'), dir).first[:args]
      assert_equal ['-F', '<(echo hi)'], invocations('git commit -F <(echo hi)', dir).first[:args]
      assert_equal ['-u', 'origin', 'HEAD', '2>&1'], invocations('git pu "2>&1"', dir).first[:args]
    end
  end

  def test_git_invocation_flags_a_repo_mover_but_still_reads_the_subcommand
    with_repo do |dir|
      found = invocations('git --git-dir=/x status', dir).first
      assert_equal ['status', '`git --git-dir=/x` moves the repository this guard would read'],
                   [found[:sub], found[:unresolved]]
      found = invocations('git --work-tree /x status', dir).first
      assert_equal ['status', '`git --work-tree` moves the repository this guard would read'],
                   [found[:sub], found[:unresolved]]
      found = invocations('GIT_DIR=/x git status', dir).first
      assert_equal 'a GIT_DIR / GIT_CONFIG style variable moves the repository this guard would read', found[:unresolved]
    end
  end

  def test_git_invocation_gives_up_on_an_alias_chain_past_the_hops
    with_repo do |dir|
      system('git', '-C', dir, 'config', 'alias.a1', 'a2', exception: true)
      system('git', '-C', dir, 'config', 'alias.a2', 'pu', exception: true)
      system('git', '-C', dir, 'config', 'alias.loop', 'loop', exception: true)
      assert_equal 'push', invocations('git a1', dir).first[:sub]
      found = invocations('git a1', dir, hops: 1).first
      assert_equal ['a2', 'git alias `a2` nests too deep to follow'], [found[:sub], found[:unresolved]]
      assert_equal 'git alias `loop` nests too deep to follow', invocations('git loop', dir).first[:unresolved]
    end
  end

  def test_git_invocation_reports_an_alias_it_cannot_split
    with_repo do |dir|
      system('git', '-C', dir, 'config', 'alias.bad', "push 'oops", exception: true)
      found = invocations('git bad', dir).first
      assert_equal 'bad', found[:sub]
      assert_match(/\Agit alias `bad` could not be split: /, found[:unresolved])
    end
  end

  def test_git_invocation_ignores_an_alias_shadowing_a_builtin
    with_repo do |dir|
      system('git', '-C', dir, 'config', 'alias.status', 'push', exception: true)
      assert_equal 'status', invocations('git status', dir).first[:sub]
    end
  end

  def test_an_apostrophe_in_a_comment_does_not_swallow_the_next_line
    cmd = ShellCommand.new("a=1 # don't\ngit push origin main")
    assert_equal [['a=1', '#', "don't"], %w[git push origin main]], cmd.commands
    assert_equal ["don't"], cmd.comments
    assert_equal [%w[echo a#b]], ShellCommand.new('echo a#b').commands
    assert_empty ShellCommand.new(%(gh pr comment --body '# GH-OK')).comments
  end

  def test_a_backtick_or_process_substitution_is_one_word
    assert_equal ['x=`git push origin main`'], ShellCommand.new('x=`git push origin main`').tokens
    assert_equal ['cat', '<(git push origin main)', '>(tee a b)'], ShellCommand.new('cat <(git push origin main) >(tee a b)').tokens
  end

  def test_a_parameter_expansion_is_one_word
    assert_equal ['c=${p%%|*}', ';', 'echo', '"$c"'], ShellCommand.new('c=${p%%|*}; echo "$c"').tokens
    assert_equal ['echo', '${a:-${b;c}}x', '|', 'cat'], ShellCommand.new('echo ${a:-${b;c}}x | cat').tokens
    assert_equal ['echo', "${a:-'}'}", '&&', 'ls'], ShellCommand.new("echo ${a:-'}'} && ls").tokens
    assert_equal [%w[echo {a,b}], %w[ls]], ShellCommand.new('echo {a,b}; ls').commands
  end

  def test_a_heredoc_knows_whether_its_delimiter_was_quoted
    docs = ShellCommand.new("cat <<A <<'B' <<\"C\"\na\nA\nb\nB\nc\nC").heredocs
    assert_equal [false, true, true], docs.map(&:quoted)
  end

  def test_substitutions_outermost_first_outside_single_quotes_and_comments
    text = %(echo $(a) "$(b)" '$(c)' `d` <(e) >(f) $(x $(y)) # $(g))
    assert_equal ['a', 'b', 'd', 'e', 'f', 'x $(y)'], ShellCommand.substitutions(text)
    assert_equal ['a ")" b'], ShellCommand.substitutions('$(a ")" b)')
    assert_equal ['unclosed'], ShellCommand.substitutions('$(unclosed')
  end

  def test_zsh_equals_substitution_after_a_separator_but_not_an_array
    assert_equal %w[a b c d e], ShellCommand.substitutions('cat =(a); x;=(b)|=(c)&&=(d) (=(e))')
    assert_empty ShellCommand.substitutions('a=(1 2) b+=(3) c[1]=(4)')
  end

  def test_a_glued_redirect_ends_the_word
    assert_equal [%w[gh pr create >/dev/null]], ShellCommand.new('gh pr create>/dev/null').commands
    assert_equal [%w[git push <<<x]], ShellCommand.new('git push<<<x').commands
    assert_equal [%w[echo 2>/dev/null]], ShellCommand.new('echo 2>/dev/null').commands
    assert_equal [%w[diff <(a)]], ShellCommand.new('diff <(a)').commands
  end

  def test_git_invocation_reads_through_eval_and_exec
    with_repo do |dir|
      assert_equal %w[push], invocations("eval 'git push origin production'", dir).map { |f| f[:sub] }
      assert_equal %w[push], invocations(%(eval "git -C #{dir} push"), Dir.home).map { |f| f[:sub] }
      assert_equal %w[push], invocations('exec git push origin production', dir).map { |f| f[:sub] }
      assert_equal %w[push], invocations('{ eval git push; }', dir).map { |f| f[:sub] }
    end
  end

  def test_git_invocation_finds_a_shell_handed_code_mid_command
    with_repo do |dir|
      assert_equal %w[push], invocations(%(find . -exec bash -c 'git push origin x' \;), dir).map { |f| f[:sub] }
      assert_equal %w[push], invocations(%(xargs -n1 zsh -ec 'git push origin x'), dir).map { |f| f[:sub] }
    end
  end

  def test_git_invocation_follows_substitutions_only_when_asked_and_keeps_the_cd
    with_repo do |dir|
      Dir.mktmpdir('elsewhere') do |other|
        cmd = "cd #{dir} && x=$(git push origin main)"
        assert_empty invocations(cmd, other)
        found = invocations(cmd, other, substitutions: true)
        assert_equal [['push', File.realpath(dir)]], found.map { |f| [f[:sub], f[:dir]] }
        found = invocations("x=$(git push) && cd #{dir}", other, substitutions: true)
        assert_equal [['push', other]], found.map { |f| [f[:sub], f[:dir]] }
        assert_equal %w[push], invocations(%(bash -c 'x=$(git push origin production)'), dir, substitutions: true).map { |f| f[:sub] }
        assert_equal %w[push], invocations('echo "`git push`" <(git push)', dir, substitutions: true).map { |f| f[:sub] }.uniq
        assert_empty invocations("echo '$(git push)' # $(git push)", dir, substitutions: true)
      end
    end
  end

  def test_git_invocation_follows_substitutions_in_an_unquoted_heredoc
    with_repo do |dir|
      assert_equal %w[push], invocations("cat <<E\n$(git push origin main)\nE", dir, substitutions: true).map { |f| f[:sub] }
      assert_empty invocations("cat <<'E'\n$(git push origin main)\nE", dir, substitutions: true)
      found = invocations("cd /tmp && cat <<E\n$(git push origin main)\nE", dir, substitutions: true)
      assert_equal [['push', nil]], found.map { |f| [f[:sub], f[:dir]] }
    end
  end

  def test_git_invocation_gives_up_on_substitutions_past_the_hops
    found = invocations('echo $(echo $(echo $(git push)))', Dir.home, substitutions: true, hops: 2)
    assert_equal ['it nests shells or substitutions too deep to read'], found.map { |f| f[:unresolved] }
  end

  def test_strip_prefix_skips_the_value_a_wrapper_flag_takes
    assert_equal %w[git push], ShellCommand.strip_prefix(%w[env -u FOO git push])
    assert_equal %w[git push], ShellCommand.strip_prefix(%w[exec -a x git push])
    assert_equal %w[git push], ShellCommand.strip_prefix(%w[timeout -s KILL 60 git push])
    assert_equal %w[fgutils {}], ShellCommand.strip_prefix(%w[xargs -I {} fgutils {}])
    assert_equal %w[git push], ShellCommand.strip_prefix(%w[caffeinate -i builtin git push])
  end

  def test_a_line_continuation_joins_the_words
    assert_equal [%w[git push origin main]], ShellCommand.new("git \\\npush origin main").commands
    assert_equal ['"ab"'], ShellCommand.new("\"a\\\nb\"").tokens
  end

  def test_an_ansi_c_string_is_one_word
    assert_equal [["echo", "$'\\''"], %w[git push origin main]], ShellCommand.new("echo $'\\'' ; git push origin main").commands
    assert_empty ShellCommand.new(%(gh pr comment 1 --body $'\\' # GH-OK')).comments
    assert_equal ['git push'], ShellCommand.substitutions("echo $'\\'' $(git push)")
  end

  def test_a_heredoc_opener_in_a_comment_or_a_string_is_not_one
    ["# <<true", %(echo "<<true"), "echo '<<true'"].each do |line|
      cmd = ShellCommand.new(":\n#{line}\ngit push origin main\ntrue")
      assert_empty cmd.heredocs, line
      assert_includes cmd.commands, %w[git push origin main]
    end
    assert_equal ['E'], ShellCommand.new("cat <<'E'\nx\nE").heredocs.map(&:delim)
  end

  def test_substitutions_in_a_heredoc_body_ignore_quotes_and_hashes
    assert_equal ['git push'], ShellCommand.substitutions("don't\n$(git push)\n", heredoc: true)
    assert_equal ['git push'], ShellCommand.substitutions("# $(git push)\n", heredoc: true)
    assert_empty ShellCommand.substitutions('echo \$(git push)')
    assert_equal ['git push'], ShellCommand.substitutions('echo a\ #$(git push)')
  end

  def test_git_invocation_normalises_an_escaped_or_equals_command_word
    with_repo do |dir|
      ['\git push', 'gi\t push', '=git push', "'git' push"].each do |cmd|
        assert_equal %w[push], invocations(cmd, dir).map { |f| f[:sub] }, cmd
      end
    end
  end

  def test_git_invocation_reads_csh_and_env_dash_s
    with_repo do |dir|
      assert_equal %w[push], invocations(%(tcsh -c "git push origin main"), dir).map { |f| f[:sub] }
      assert_equal %w[push], invocations(%(env -S "git push origin main"), dir).map { |f| f[:sub] }
    end
  end

  def test_git_invocation_gives_up_on_eval_and_shells_past_the_hops
    found = invocations("eval eval eval eval eval eval git push", Dir.home)
    assert_equal ['it nests shells or substitutions too deep to read'], found.map { |f| f[:unresolved] }
    found = invocations(%(bash -c "bash -c 'git push'"), Dir.home, hops: 1)
    assert_equal ['it nests shells or substitutions too deep to read'], found.map { |f| f[:unresolved] }
  end

  def test_git_invocation_forgets_a_cd_it_cannot_be_sure_ran_here
    with_repo do |dir|
      Dir.mktmpdir('elsewhere') do |other|
        here = File.realpath(other)
        real = File.realpath(dir)
        { "(cd #{dir}) && git status" => other, "(cd #{dir} && git status)" => real,
          "cd #{dir} & git status" => nil, "cd #{dir} | true; git status" => nil, "true || cd #{dir}; git status" => nil,
          "test -d x && cd #{dir}; git status" => nil, "cd #{dir} && cd . && git status" => real,
          "pushd #{dir}; popd; git status" => other, "pushd #{dir} && git status" => real,
          "popd; git status" => nil }.each do |cmd, want|
          assert_equal [want], invocations(cmd, other).map { |f| f[:dir] }, cmd
        end
        assert_equal here, File.realpath(other)
      end
    end
  end

  def test_git_invocation_follows_substitutions_through_a_shell_alias
    with_repo do |dir|
      system('git', '-C', dir, 'config', 'alias.sub', '!x=$(git push origin main)', exception: true)
      assert_includes invocations('git sub', dir, substitutions: true).map { |f| f[:sub] }, 'push'
    end
  end

  def test_git_invocation_drops_a_trailing_comment_and_hands_a_wrapped_shell_to_the_block
    with_repo do |dir|
      assert_equal [%w[status]], invocations('git status # push it', dir).map { |f| f[:args].empty? ? [f[:sub]] : [f[:sub], *f[:args]] }
      seen = []
      ShellCommand.new(%(find . -exec bash -c 'echo hi' +)).git_invocations(dir: dir) { |words, _| seen << words }
      assert_equal [['find', '.', '-exec', 'bash', '-c', 'echo hi', '+'], %w[echo hi]], seen
    end
  end

  def test_unquote_decodes_backslashes_and_ansi_strings
    sc = ShellCommand.new('')
    assert_equal 'push', sc.unquote('pu\\sh')
    assert_equal 'git push origin main', sc.unquote('git\\ push\\ origin\\ main')
    assert_equal 'git push', sc.unquote("$'git push'")
    assert_equal "it's", sc.unquote("$'it\\'s'")
    assert_equal 'gh', sc.unquote("$'\\x67h'")
    assert_equal 'a b', sc.unquote("'a b'")
  end

  def test_git_invocation_decodes_an_escaped_subcommand_and_code
    with_repo do |dir|
      ['git pu\\sh origin main', 'git -C . pu\\sh', 'bash -c git\\ push\\ origin\\ main', "bash -c $'git push origin main'",
       'eval git\\ push'].each do |cmd|
        assert_equal %w[push], invocations(cmd, dir).map { |f| f[:sub] }, cmd
      end
    end
  end

  def test_git_invocation_refuses_a_subcommand_built_at_run_time
    with_repo do |dir|
      ['git $SUB origin main', 'git p?sh origin main', 'git "$(echo push)"'].each do |cmd|
        assert_equal ['its git subcommand is only known when it runs'], invocations(cmd, dir).map { |f| f[:unresolved] }, cmd
      end
    end
  end

  def test_git_invocation_reads_every_env_split_string_spelling
    with_repo do |dir|
      ['env -i -S "git push origin main"', 'env -S"git push origin main"', 'env --split-string="git push origin main"',
       'env FOO=1 -S "git push origin main"', 'env -iS "git push origin main"'].each do |cmd|
        assert_equal %w[push], invocations(cmd, dir).map { |f| f[:sub] }, cmd
      end
    end
  end

  def test_git_invocation_runs_where_env_or_sudo_moves_it
    with_repo do |dir|
      Dir.mktmpdir('elsewhere') do |other|
        real = File.realpath(dir)
        ["env -C #{dir} git status", "env --chdir=#{dir} git status", "sudo -D #{dir} git status"].each do |cmd|
          assert_equal [real], invocations(cmd, other).map { |f| f[:dir] }, cmd
        end
        assert_equal [nil], invocations('env -C "$X" git status', other).map { |f| f[:dir] }
      end
    end
  end

  def test_git_invocation_marks_xargs_arguments_unresolved
    with_repo do |dir|
      ['echo main | xargs git push origin', 'xargs -n1 git push origin < f'].each do |cmd|
        assert_equal ['xargs adds arguments to it from stdin'], invocations(cmd, dir).map { |f| f[:unresolved] }, cmd
      end
      assert_equal ['xargs adds arguments to it from stdin'], invocations('xargs -I{} git push origin {}', dir).map { |f| f[:unresolved] }
      assert_equal [nil], invocations('xargs -I{} git push origin main', dir).map { |f| f[:unresolved] }
      ['echo push | gxargs git', 'parallel git push origin ::: main', 'parallel git push origin main', 'xargs -i git {}'].each do |cmd|
        assert_equal ['xargs adds arguments to it from stdin'], invocations(cmd, dir).map { |f| f[:unresolved] }, cmd
      end
    end
  end

  def test_xargs_marker_reads_every_replace_spelling
    assert_equal 'X', ShellCommand.xargs_marker(%w[-n1 -I X])
    assert_equal '%', ShellCommand.xargs_marker(%w[-J%])
    assert_equal '{}', ShellCommand.xargs_marker(%w[-i])
    assert_equal 'R', ShellCommand.xargs_marker(%w[--replace=R])
    assert_equal '{', ShellCommand.xargs_marker(%w[-j4], parallel: true)
    assert_nil ShellCommand.xargs_marker(%w[-n1])
  end

  def test_a_precommand_before_a_subshell_still_names_the_command
    with_repo do |dir|
      ['time (git push origin HEAD)', 'coproc (git push origin HEAD)', 'nocorrect git push origin HEAD'].each do |cmd|
        assert_equal ['push'], invocations(cmd, dir).map { |f| f[:sub] }, cmd
      end
    end
    assert_equal 'gh', ShellCommand.command_name('({gh')
  end

  def test_a_globbed_cd_leaves_the_dir_unknown
    with_repo do |dir|
      ['cd /tm? && git status', 'cd {/tmp,/x} && git status'].each do |cmd|
        assert_equal [nil], invocations(cmd, dir).map { |f| f[:dir] }, cmd
      end
      assert_equal [File.realpath('/tmp')], invocations("cd '/tmp' && git status", dir).map { |f| f[:dir] }
    end
  end

  def test_git_invocation_forgets_the_dir_after_an_eval_that_moves
    with_repo do |dir|
      Dir.mktmpdir('elsewhere') do |other|
        assert_equal [nil], invocations(%(eval "cd #{dir}"; git status), other).map { |f| f[:dir] }
        assert_equal [nil], invocations("eval cd #{dir} && git status", other).map { |f| f[:dir] }
      end
    end
  end

  def test_git_invocation_pops_a_subshell_whose_last_word_is_quoted_or_substituted
    with_repo do |dir|
      Dir.mktmpdir('elsewhere') do |other|
        [%((cd #{dir} && echo "wip"); git status), %((cd #{dir} && echo $(pwd)); git status), %((cd #{dir}; echo 'a') && git status),
         "true | cd #{dir}; git status"].each_with_index do |cmd, i|
          assert_equal [i == 3 ? nil : other], invocations(cmd, other).map { |f| f[:dir] }, cmd
        end
      end
    end
  end

  def test_git_invocation_reads_the_attr_source_value_and_csh_fish
    with_repo do |dir|
      assert_equal %w[push], invocations('git --attr-source HEAD push origin main', dir).map { |f| f[:sub] }
      assert_equal %w[push push], invocations(%(csh -c "git push" ; fish -c "git push"), dir).map { |f| f[:sub] }
      assert_equal %w[push], invocations("gi\\\nt push", dir).map { |f| f[:sub] }
      assert_includes invocations(%(eval 'x=$(git push)'), dir, substitutions: true).map { |f| f[:sub] }, 'push'
      assert_equal %w[push], invocations('sudo -u x git push', dir).map { |f| f[:sub] }
    end
  end

  def test_a_heredoc_scan_reads_quotes_arithmetic_and_comments_the_way_the_shell_does
    ["true;# <<EOF", 'echo $((1<<2))', 'x=$((a <<b))', '(( a<<1 ))', 'echo $[1<<2]'].each do |line|
      cmd = ShellCommand.new("#{line}\ngit push origin main\nEOF")
      assert_empty cmd.heredocs, line
      assert_includes cmd.commands, %w[git push origin main], line
    end
    ['git commit -m "$(cat <<"EOF"', "git commit -m \"it's $(cat <<'EOF'"].each do |line|
      assert_equal ['EOF'], ShellCommand.new("#{line}\nFix it\nEOF\n)\"").heredocs.map(&:delim), line
    end
  end

  def test_git_invocation_without_a_subcommand_or_without_git
    with_repo do |dir|
      assert_equal [nil], invocations('git --version', dir).map { |f| f[:sub] }
      assert_empty invocations('ls -la && echo git push', dir)
    end
  end

def test_git_invocation_keeps_the_typed_segment_its_subcommand_and_the_shell_dir
  with_repo do |dir|
    Dir.mkdir(File.join(dir, 'sub'))
    found = invocations('cd sub && FOO=1 git -C .. checkout -b "a b"', dir).first
    assert_equal [["FOO=1", "git", "-C", "..", "checkout", "-b", %("a b")], 4, File.realpath(File.join(dir, 'sub')), File.realpath(dir)],
                 [found[:segment], found[:at], found[:cwd], found[:dir]]
    assert_nil invocations('git --version', dir).first[:at]
  end
end

def test_git_invocation_keeps_the_typed_alias_word_as_its_subcommand
  with_repo do |dir|
    found = invocations('git -c a.b=1 pu --dry-run', dir).first
    assert_equal ['push', %w[git -c a.b=1 pu --dry-run], 3], [found[:sub], found[:segment], found[:at]]
    found = invocations('git del austin/x', dir).last
    assert_equal [%w[git push -d origin austin/x], 1], [found[:segment], found[:at]]
  end
end

def test_git_invocation_hands_every_other_command_to_the_block
  with_repo do |dir|
    seen = []
    found = ShellCommand.new(%(nice rm -f x && cd #{dir} && git multi && bash -c "touch 'a b'")).git_invocations(dir: Dir.home) { |words, at| seen << [words, at] }
    assert_empty found
    real = File.realpath(dir)
    assert_equal [[%w[rm -f x], Dir.home], [%w[echo one], real], [%w[echo two], real], [['touch', 'a b'], real]], seen
  end
end

def test_git_invocation_hands_the_block_the_whole_segment_too
  seen = []
  ShellCommand.new(%(FOO="a b" nice -n 5 fgutils prs:submit)).git_invocations(dir: Dir.home) { |words, _, toks| seen << [words, toks] }
  assert_equal [[%w[fgutils prs:submit], ['FOO=a b', 'nice', '-n', '5', 'fgutils', 'prs:submit']]], seen
end

def test_git_invocation_hands_the_block_the_words_as_they_were_typed
  seen = []
  ShellCommand.new(%q(nice say '**a**' "$b" c\ d 2>&1; (bash -c "say 'x y'"; say "z"))).git_invocations(dir: Dir.home) { |_, _, _, typed| seen << typed }
  assert_equal [['say', "'**a**'", '"$b"', 'c\ d', '2>&1'], ['say', "'x y'"], ['say', '"z"']], seen

  seen.clear
  ShellCommand.new(%(find . -exec bash -c "say hi" +)).git_invocations(dir: Dir.home) { |_, _, _, typed| seen << typed }
  assert_equal [['find', '.', '-exec', 'bash', '-c', '"say hi"', '+'], %w[say hi]], seen
end

def test_git_invocation_says_whether_a_shell_got_in_between
  with_repo do |dir|
    assert_equal [false, false], [invocations('git push', dir).first[:nested], invocations('git pu', dir).first[:nested]]
    assert_equal [true], invocations('bash -c "git push"', dir).map { |i| i[:nested] }
    assert_equal [true, true], invocations('git del austin/x', dir).map { |i| i[:nested] }
  end
end

def test_a_literal_assignment_moves_git_dash_c_and_cd
  with_repo do |dir|
    real = File.realpath(dir)
    ["W=#{dir}; git -C $W merge origin/master", "W='#{dir}'; git -C \"${W}\" merge origin/master",
     "W=#{dir}\ncd $W && git merge origin/master", "W=/nope; W=#{dir}; git -C $W merge origin/master"].each do |cmd|
      assert_equal [real], invocations(cmd, Dir.home).map { |i| i[:dir] }, cmd
    end
  end
end

def test_a_variable_the_command_cannot_vouch_for_stays_unknown
  with_repo do |dir|
    real = File.realpath(dir)
    ["W=$(pwd); git -C $W merge x", "W=#{dir}; W=$X; git -C $W merge x", "W=#{dir}; W=`pwd`; git -C $W merge x",
     'git -C $W merge x', 'git -C $HOME merge x', "W=#{dir} git -C $W merge x",
     "(W=#{dir}); git -C $W merge x", "(W=#{dir}; git -C $W merge x)", "{ W=#{dir}; } | cat; git -C $W merge x",
     "true && W=#{dir}; git -C $W merge x", "W=#{dir} || true; git -C $W merge x", "W=#{dir} & git -C $W merge x",
     "if true; then W=#{dir}; fi; git -C $W merge x", "while false; do W=#{dir}; done; git -C $W merge x",
     "for W in #{dir}; do git -C $W merge x; done", "W=#{dir}; for W in /a; do :; done; git -C $W merge x",
     "W=#{dir}; read W; git -C $W merge x", "W=#{dir}; eval 'W=/a'; git -C $W merge x",
     "f() { W=/a; }; W=#{dir}; f; git -C $W merge x", "W=#{dir}/*; git -C $W merge x", "W=~; git -C $W merge x",
     "W=#{dir}; git -C $W[1] merge x", "W=#{dir}; git -C $W:h merge x", "W=#{dir}; git -C '$W' merge x",
     "PWD=#{dir}; git -C $PWD merge x"].each do |cmd|
      refute_includes invocations(cmd, Dir.home).map { |i| i[:dir] }, real, cmd
    end
  end
end

def test_quotes_inside_a_quoted_substitution_do_not_end_the_word
  words = <<~'WORDS'.lines(chomp: true) + [%("$(echo a # it's "x\n)")]
    "Built $(date "+%Y-%m-%d %H:%M")"
    "$(printf "docs: x; gh pr merge 1")"
    "a `echo "b; c" ')'` d"
    "${E:-"a; b"}"
    "${E:-$(echo "} x; y")}"
    "$(printf '%s' 'a"b; c')"
    "$(echo \"a; b\")"
    "$(echo `echo ")"`; ls)"
    "$(echo "$(echo "a; )")" b)"
    "${E:-it's}"
    "a$(( (1+2)*3 ))b"
    $(echo \" ; ls)
    "don't $(echo "it's; ok")"
    "$(echo $'a\'b; c')"
  WORDS
  words.each { |word| assert_equal ['p', word, ';', 'git', 'push'], ShellCommand.new("p #{word}; git push").tokens, word }
end

def test_a_quoted_substitution_that_never_closes_ends_at_the_quote
  ['"$("', '"${"', '"`"', '"$(a ${b `c"', '"$(case x in a) echo "', '"$(echo it\'s)"', '"$(a # b)"'].each do |word|
    assert_equal ['p', word, ';', 'git', 'push'], ShellCommand.new("p #{word}; git push").tokens, word
  end
  assert_equal 1, ShellCommand.new(%("#{'$(' * 400}")).tokens.length
end

def test_substitutions_reads_the_quotes_a_nested_one_starts_over
  assert_equal ['echo "$(echo "a )b")" c'], ShellCommand.substitutions('"$(echo "$(echo "a )b")" c)" d')
  assert_equal ['echo `echo ")"`'], ShellCommand.substitutions('$(echo `echo ")"`) d')
end

def test_trailing_closes_counts_only_the_parens_that_close_a_subshell
  counts = { '"Fixed (see CI)")' => 1, '"a)"' => 0, "$'don\\'t')" => 1, "$'a)'" => 0, '$(ls))' => 1, '$(ls)' => 0, '<(ls))' => 1, '=(ls)' => 0,
             '=(ls))' => 1, "'a)'))" => 2, '(ls)' => 1, 'f()' => 1, '"$(a ")")")' => 1, '${a:-)}' => 0, '`a)`' => 0, 'x\)' => 0, 'a)b)' => 1, '' => 0 }
  counts.each { |word, count| assert_equal count, ShellCommand.trailing_closes(word), word }
end

def typed_calls(command, name)
  seen = []
  ShellCommand.new(command).git_invocations(dir: Dir.home, substitutions: true) { |words, _, _, typed| seen << typed if words.first == name }
  seen
end

def test_a_command_in_a_function_or_a_case_arm_is_seen
  with_repo do |dir|
    ['f() { git push origin main; }; f', 'f () { git push origin main; }', 'f(){ git push origin main; }', 'function f { git push origin main; }',
     'function f() { git push origin main; }', 'f() (git push origin main)', 'f() { if true; then git push origin main; fi; }',
     'case $x in a) git push origin main;; esac', 'case $x in (a) git push origin main;; esac', 'case "$x y" in "a b") git push origin main;; esac',
     'case $x in z) ls;; a|b) git push origin main;; esac', 'case $x in a | b ) git push origin main;; esac', 'case $x in z) ls;; *) git push origin main; esac',
     "case $x in\n  z) ls ;;\n  a|b) git push origin main ;;\nesac", 'case $x in a) case $y in b) git push origin main;; esac;; esac',
     'if true; then case $x in a) git push origin main;; esac; fi', 'for i in 1; do case $i in 1) git push origin main;; esac; done',
     'case $x in a) (cd /tmp && git push origin main);; esac'].each do |cmd|
      assert_equal [['push', %w[origin main]]], invocations(cmd, dir).map { |f| [f[:sub], f[:args]] }, cmd
    end
  end
end

def dirs(command, dir) = invocations(command, dir, substitutions: true).map { |f| [f[:sub], f[:dir]] }

def test_a_function_body_runs_where_it_is_called
  with_repo do |dir|
    real = File.realpath(dir)
    Dir.mktmpdir('elsewhere') do |other|
      { "f() { cd #{dir}; }; git push" => [['push', other]], "f() {\n  cd #{dir}\n}\ngit push" => [['push', other]],
        "function f { cd #{dir}; }; git push" => [['push', other]], "f() { git push; }; cd #{dir}; f" => [['push', real]],
        "f() { cd #{dir}; }; f; git push" => [['push', real]], "f() { cd #{dir}; }; true && f; git push" => [['push', nil]],
        "f() { (cd #{dir}; git push); }; f; git status" => [['push', real], ['status', other]],
        "f() { git push; }; git checkout main && f" => [['checkout', other], ['push', other]],
        "f() { git checkout main; }; git push; f; git push" => [['push', other], ['checkout', other], ['push', other]],
        "f() { git push; }; x=$(cd #{dir}; f)" => [['push', real]], "f() { git push; }; g() { f; }; cd #{dir}; g" => [['push', real]],
        "f() { git push; }" => [['push', other]], "f() { git push; }; cd #{dir}; $run" => [['push', nil]],
        "f() { git push; }; (cd #{dir}; $run)" => [['push', nil]], "f() { git push; }; g() { cd #{dir}; }; g; $run" => [['push', nil]],
        "f() { git push; f; }; f" => [['push', other]], "(f() { git push; }; cd #{dir}; f)" => [['push', real]] }.each do |cmd, expected|
        assert_equal expected, dirs(cmd, other), cmd
      end
    end
  end
end

def test_a_subshell_pops_only_what_it_opened
  with_repo do |dir|
    real = File.realpath(dir)
    Dir.mktmpdir('elsewhere') do |other|
      { "f() { (cd #{dir} && ls) }; f; git push" => [['push', other]], "f() { (cd #{dir} && ls -l) }; f; git push" => [['push', other]],
        "{ (cd #{dir} && ls) }; git push" => [['push', other]], "{ (cd #{dir}; ls) 2>&1 }; git push" => [['push', other]],
        "(cd #{dir}; case a in a) ;; esac; git push)" => [['push', real]], "(cd #{dir}; case a in\na)\nls;; esac; git push)" => [['push', real]],
        "(cd #{dir}; case $x in (y|z) ls;; esac; ls); git push" => [['push', other]],
        "(cd #{dir}; arr=(a b); git push)" => [['push', real]], "(cd #{dir}; arr=(a b)); git push" => [['push', other]] }.each do |cmd, expected|
        assert_equal expected, dirs(cmd, other), cmd
      end
    end
    ['{ (cd . && git push origin main) }', '{ git push origin main }', '{ git push origin main } 2>&1', 'if true; then { git push origin main; }; fi',
     'if true; then f() { git push origin main; }; fi; f'].each do |cmd|
      assert_equal [%w[origin main]], invocations(cmd, dir).map { |f| f[:args] }, cmd
    end
  end
end

def test_text_past_ascii_reads_the_same
  word = %q("é $(echo "— 🤖; x" 'ü') — ")
  assert_equal ['p', word, ';', 'é'], ShellCommand.new("p #{word}; é").tokens
  assert_equal ['echo "— 🤖; x" \'ü\''], ShellCommand.substitutions(word)
  assert_equal [Encoding::UTF_8], (ShellCommand.new(word).tokens + ShellCommand.substitutions(word)).map(&:encoding).uniq
end

def test_each_case_arm_starts_where_the_case_did
  with_repo do |dir|
    real = File.realpath(dir)
    Dir.mktmpdir('elsewhere') do |other|
      { "case $x in a) cd #{dir};; esac; git push" => [['push', nil]], "case $x in\n  a)\n    cd #{dir}\n    ;;\nesac\ngit push" => [['push', nil]],
        "case $x in a) cd #{dir};; b) git push;; esac" => [['push', other]], "case $x in\n a)\n cd #{dir} ;;\n b)\n git push ;;\nesac" => [['push', other]],
        "case $x in a) cd #{dir}; git push;; esac" => [['push', real]], "case $x in a) (cd #{dir}; ls);; esac; git push" => [['push', other]],
        "case $x in a) ls;; esac; git push" => [['push', other]], "case $x in a) case $y in b) cd #{dir};; esac;; esac; git push" => [['push', nil]] }.each do |cmd, expected|
        assert_equal expected, dirs(cmd, other), cmd
      end
    end
  end
end

def test_the_rarer_function_and_case_spellings_are_seen
  with_repo do |dir|
    ['case x in a)git push origin main;; esac', 'f()git push origin main; f', 'f g() { git push origin main; }; g', 'function f g { git push origin main; }; f',
     'echo $(case x in a) git push origin main;; esac)', 'echo "$(case $x in a) echo "it\'s";; esac)"; git push origin main', '(case $x in a) git push origin main;; esac)',
     '() { git push origin main; }', "f()\n{\n  git push origin main\n}\nf", 'f() { git push origin main }; f', 'f() (git push origin main); f',
     'f() { { git push origin main; }; }; f', 'if true; then f() { git push origin main; }; f; fi', 'echo $(( ##a )); git push origin main',
     'n=$(( #a )) && git push origin main', %q(echo "${E:-'}"; git push origin main; echo 'x}'), %q(echo $'\UFFFFFFFF'; git push origin main)].each do |cmd|
      assert_equal [['push', %w[origin main]]], invocations(cmd, dir, substitutions: true).map { |f| [f[:sub], f[:args]] }, cmd
    end
  end
end

def test_functions_that_nest_past_the_hops_are_given_up_on
  found = invocations('a() { git push; }; b() { a; }; c() { b; }; c', Dir.home, hops: 2)
  assert_includes found.map { |f| f[:unresolved] }, 'it nests shells or substitutions too deep to read'
end

def test_the_words_case_and_in_do_not_open_a_case
  assert_equal ['x=$(echo case y in z)', ';', 'git', 'push'], ShellCommand.new('x=$(echo case y in z); git push').tokens
end

def every_call(command)
  seen = []
  gits = ShellCommand.new(command).git_invocations(dir: Dir.home, substitutions: true) { |words, *| seen << words.join(' ') }
  seen.reject { |w| w == 'esac' } + gits.map { |g| "git #{g.sub}" }
end

def test_the_patterns_of_a_case_arm_are_not_commands
  ['case $f in a|init/*|b) ls;; esac', 'case $f in (a|init/*|b) ls;; esac', 'case $f in a | init/* | b ) ls;; esac', 'case $f in a|b)ls;; esac',
   "case $f in\n  # a | b)\n  a|init/*)\n    ls ;;\nesac", '(case $f in a|b) ls;; esac)', 'if case $f in a|b) ls;; esac; then :; fi',
   'case $f in "a)"|$(:)|b) ls;; esac', "case $f in init/* )\n  ls;; esac", 'case $f in a|@(b|c*)) ls;; esac',
   '{ case $f in a|b) ls;; esac; }', 'case $f in ( a | b ) ls;; esac', ": #\ncase $f in a|b) ls;; esac", 'case $f in a|+(b)) ls;; esac',
   'case $f in a(b(c))|d) ls;; esac', 'case $f in @(a|(b))|c) ls;; esac'].each do |cmd|
    assert_equal ['ls'], every_call(cmd) - [':', 'fi'], cmd
  end
  [';;', ';&', ';;&', ';|'].each { |stop| assert_equal %w[ls pwd], every_call("case $f in a|b) ls#{stop} init/*|c) pwd;; esac"), stop }
  assert_equal %w[ls pwd], every_call('case $f in a|b) case $g in c|d) ls;; e|f) pwd;; esac;; g|h) ;; esac')
end

def test_what_runs_around_a_case_pattern_is_still_seen
  ['case $f in a|b) git push;; esac', 'case $f in a|b)git push;; esac', 'case $f in a|b) ls | git push;; esac', 'case $f in a|b) ls;; esac | git push',
   'case $f in a|b) ls;; c|d) /x/gi* push | git push;; esac', 'case $f in a|$(git push)|b) ls;; esac', 'case $f in @(a|b)|c) git push;; esac',
   '(echo case $f in a | git push )', '(echo; echo case x in a | git push )', '(x=1 case y in a | git push )', "echo # case x in\n(ls | git push )",
   'for ((;;)) do ls | git push; done', 'case $f in a|b) ls;; esac | (ls | git push)', '(case $f in a|b) ls;; esac) | (ls | git push)',
   'for ((;;)) do case $f in a|b) git push;; esac; done', 'for ((i=0;;i++)) { case $f in a|b) git push;; esac; }',
   'case $f in c) for (( ; ; )) do case $f in a|b) git push;; esac; done;; esac', 'case $f in *.(rb|py)) case $g in a|b) git push;; esac;; esac',
   'case $f in (a|b)) case $g in a|b) git push;; esac;; esac', 'case $f in *.(rb|py)) git push;; esac', 'case $f in a|(b|c)) git push;; esac',
   '{case $f in a|b) git push;; esac }', '{case $f in a) git push;; esac }', '({case $f in a|b) git push;; esac})',
   '{ case $f in a) ls;; esac} | (git push)','case $f in a) ls;; b | git push ) ls;; esac', 'case $f in a|@(b|c)) { case $f in d|e) git push;; esac; };; esac',"case $f in a|b) ls;; esac\n(ls | git push )"].each do |cmd|
    assert_includes every_call(cmd), 'git push', cmd
  end
  assert_includes every_call('case $f in a|b) /usr/bin/gi* push;; esac'), '/usr/bin/gi* push'
  ['{ case $f in a) ls;; esac} | (reboot)', 'case $f in a) ls;; esac | (reboot)', '(echo case x in a | reboot)'].each do |cmd|
    assert_includes every_call(cmd), 'reboot', cmd
  end
end

def test_what_follows_an_arithmetic_header_is_still_seen
  ['for ((;;)) do git push; done', 'for ((;;))do git push; done', 'for ((;;)); do git push; done', "for (( ; ; ))\ndo git push; done",
   'for ((i=0;;i++)) { git push; }', 'for ((;;)){ git push; }', 'for ((;;)) git push', 'for((;;)) do git push; done',
   'for ((;;)) { case $v in a) git push;; esac }', 'for ((i=(1+2);i<(3);i++)) do git push; done', 'for ((;a&&b|c;)) do git push; done',
   "for ((i=0;i<3\n;i++)) do git push; done", 'for ((i=$(git push);;)) do ls; done', 'f() { for ((;;)) do git push; done; }; f',
   'if true; then for ((;;)) do git push; done; fi', 'case $v in a) for ((;;)) do git push; done;; esac', 'for ((;;)) for ((;;)) git push',
   'while ((a && b)) do git push; done', 'until ((a|b)) do git push; done', 'if ((a || b)) then git push; fi',
   'if ((git push) && (ls)) then ls; fi', 'for ((;;) git push'].each do |cmd|
    assert_includes every_call(cmd), 'git push', cmd
  end
  assert_equal ['for ((;;))', 'ls', 'done'], every_call('for ((;;)) do ls; done')
  assert_equal %w[for ((;;)) ; do ls ; done], ShellCommand.new('for ((;;)); do ls; done').tokens
end

def test_an_arithmetic_header_closes_no_subshell
  ['(cd /usr; for ((;;)); do git push; done)', '(cd /usr; for ((;;)) do git push; done)', '(cd /usr; for ((;;)) git push)'].each do |cmd|
    assert_equal ['/usr'], ShellCommand.new(cmd).git_invocations(dir: '/tmp').map(&:dir), cmd
  end
end

def test_what_is_attached_to_the_close_of_a_grouped_pattern_is_still_seen
  ['case $v in (a|b)c )x=1 git push;; esac', 'case $v in (a|b)c )(git push);; esac', 'case $v in (a|b)c )git push;; esac',
   'case $v in (a|b)c ){ git push; };; esac', 'case $v in (a|b)(c|d) )x=1 git push;; esac', 'case $v in a) ls;; (a|b)c )x=1 git push;; esac'].each do |cmd|
    assert_includes every_call(cmd), 'git push', cmd
  end
  assert_match(/\Areboot/, every_call('(x=1; reboot )2>/dev/null').last)
end

def test_what_follows_a_condition_with_no_semicolon_is_still_seen
  ['if [[ -n a ]] then git push; fi', 'while [[ -n a ]] do git push; done', 'until [[ -z a ]] do git push; done', 'if { true } then git push; fi',
   'if { true; } then git push; fi', 'if {ls -d /} then git push; fi', 'if { { true } } then git push; fi', 'if [[ -n a ]] git push',
   'if [[ -n a ]] { git push }; ls', 'if [[ -n a && -n b ]] then git push; fi', "if [[ -n\na ]] then git push; fi",
   'if ! [[ -n a ]] then ls; elif [[ -n a ]] then git push; fi', 'if [[ -n a ]] 2>/dev/null then git push; fi',
   'if [[ -n a ]] > /dev/null then git push; fi', 'if [[ -z a ]] { ls } else { git push }', 'if [[ -n a ]] if ((1)) git push',
   'if ((1)) && [[ -n a ]] then git push; fi', 'if ((1)) 2>/dev/null then git push; fi', 'if time [[ -n a ]] then git push; fi',
   'if (ls -d /) then git push; fi', 'if (git push) then ls; fi', 'if (ls -d /) git push', 'if ([[ -n a ]]) then git push; fi',
   'if ( [[ -n a ]] ) then git push; fi', 'if false; then (ls -d /) else git push; fi', 'if x=(a b) then git push; fi',
   'if for x in a; do ls; done then git push; fi', 'if if true; then ls; fi then git push; fi', 'if case $v in (a) ls;; esac then git push; fi',
   'for x (a b) if [[ -n a ]] then git push; fi', '(if [[ -n a ]] then git push; fi)', 'f() { if [[ -n a ]] then git push; fi }; f',
   'case $v in a) if [[ -n a ]] then git push; fi;; esac', 'case $v in a)if [[ -n a ]] then git push; fi;; esac',
   'if ([[ -n a ]])then git push; fi', 'if (ls -d /)then git push; fi', 'if false; then (ls -d /)else git push; fi'].each do |cmd|
    assert_includes every_call(cmd), 'git push', cmd
  end
  assert_equal ['if', '[[', '-n', 'a', ']]', "\n", 'then', 'ls', ';', 'fi'], ShellCommand.new('if [[ -n a ]] then ls; fi').tokens
end

def test_a_bracket_that_closes_no_condition_ends_nothing
  ['echo ]] then git push', 'echo [[ a ]] then git push', 'echo if [[ a ]] then git push', 'echo } then git push', 'echo $(ls) then git push',
   '{ echo {} then git push; }'].each do |cmd|
    assert_empty ShellCommand.new(cmd).git_invocations(dir: '/tmp'), cmd
  end
  [']]', '}', ')'].each { |close| refute_includes ShellCommand.new("echo #{close} then x").tokens, "\n" }
  refute_includes ShellCommand.new('if [[ -n a ]] >/dev/null; then ls; fi').tokens, "\n"
end

def test_what_follows_a_bare_zsh_group_pattern_is_still_seen
  ['case $v in (a|b))git push;; esac', 'case $v in (a|b)) git push;; esac', 'case $v in (a|b)) x=1 git push;; esac', 'case $v in (a))git push;; esac',
   'case $v in ((a|b))) git push;; esac', 'case $v in (a|b))(git push);; esac', 'case $v in (a|b)) { git push; };; esac',
   'case $v in (a|b)(|c)) git push;; esac', 'case $v in (a|b)(|c))git push;; esac', 'case $v in x) ls;; (a|c)) git push;; esac',
   'case $v in (a|b)) case $v in (a|b)) git push;; esac;; esac', "case $v in\n(a|b)) git push;;\nesac",
   'case $v in (a) case $v in a) git push;; esac;; esac', 'case $v in (a)(git push);; esac'].each do |cmd|
    assert_includes every_call(cmd), 'git push', cmd
  end
  ['(cd /usr; (ls)); git push', '((cd /usr; ls)); git push', '(cd /usr; (ls)) 2>/dev/null; git push'].each do |cmd|
    assert_equal ['/tmp'], ShellCommand.new(cmd).git_invocations(dir: '/tmp').map(&:dir), cmd
  end
end

def test_what_is_attached_to_an_opener_or_a_keyword_is_still_seen
  ['(if { git push; }; then ls; fi)', '(until ( git push 9 ); do ls; done)', '(if (git push); then ls; fi)', 'if true; then(git push); fi',
   'if(git push); then ls; fi', 'while(git push); do ls; done', 'for x in a; do(git push); done', 'if true; then ls; else(git push); fi',
   "if true; then\\\n(git push); fi", '!(git push)', 'case $v in a)for ((;;)) do git push; done;; esac', 'case $v in (a)for ((;;)) do git push; done;; esac',
   'case $v in a)(for ((;;)) do git push; done);; esac', 'case $v in a)( case $v in b) git push;; esac );; esac', 'case $v in a)if(git push) then ls; fi;; esac',
   'case $v in *)case $v in (a|b))git push;; esac;; esac', 'case $v in (a|b)c)case $v in a) git push;; esac;; esac', '{if true; then git push; fi}'].each do |cmd|
    assert_includes every_call(cmd), 'git push', cmd
  end
  seen = []
  ShellCommand.new('(if (c4); then ls; fi)').git_invocations(dir: '/tmp') { |words, *| seen << words.first }
  assert_equal %w[c4 ls fi], seen
end

def test_the_zsh_always_repeat_and_list_forms_are_seen
  ['{ ls; } always { git push; }', '{ ls } always { git push }', "{ ls; } always\n{ git push; }", '{ git push; } always { ls; }', 'repeat 1 git push',
   'repeat 1 { git push }', 'repeat 1 (git push)', 'repeat 1(git push)', 'repeat 1 do git push; done', 'repeat $((1+1)) git push', 'repeat "1" git push',
   'repeat 1 >/dev/null git push', 'repeat 1 repeat 2 git push', '(repeat 1 git push)', 'time repeat 1 git push', 'case $v in a)repeat 1 git push;; esac',
   'for x (a b) { git push }', 'for x (a b) git push', 'for x (a b){ git push }', "for x (a\nb) git push", 'for x y (a b) git push', 'for x (a b) do git push; done',
   'for x ($(git push)) ls', 'foreach x (a b) git push; end', 'select x (a b) git push', '{for x (a b) git push}', 'if (ls)for x (a b) git push',
   "if if true; then ls; elif ls; repeat 2\ndo ls; done; then ls; fi (git push)"].each do |cmd|
    assert_includes every_call(cmd), 'git push', cmd
  end
end

def test_a_keyword_beside_or_across_a_joined_line_is_still_seen
  ["{ ls } always\\\n { git push; }", "{ ls } al\\\nways { git push; }", "{ ls } \\\nalways \\\n{ git push; }", "{ ls; } always\\\n {\\\n git push; }",
   "if [[ -n '' ]] { ls } else\\\n { git push; }", "if [[ -n '' ]] { ls } els\\\ne { git push; }", "if [[ -n a ]] then\\\n git push; fi",
   "if [[ -n a ]] th\\\nen git push; fi", "for x (a) d\\\no git push; done", "rep\\\neat 1 git push", "fo\\\nr x (a b) git push", "ti\\\nme ( git push )",
   "{ ls } al\\\n\\\nways { git push; }", "ls # a \\\n{ ls } al\\\nways { git push; }", "ls # it's\n{ ls } al\\\nways { git push; }",
   "echo 'a\\\n' \\# {; { ls } al\\\nways { git push; }", "a#{"\\\nb" * 10}\n{ ls } al\\\nways { git push; }",
   "while (\\\n(git push; false)); do :; done", "while ((git push; false)\\\n); do :; done", "case $v in $x)i\\\nf(git push) then ls; fi;; esac",
   "for x (a)# c \\\ngit push", "for ((;;))# c \\\ndo git push; done", "if ((1))# c \\\nthen git push; fi",
   "if (( #a > 0 )); then echo \"two\nlines\"; fi\n# note \\\ngit push", "if (\\\n(git push)\\\n); then ls; fi",
   "while (\\\n\\\n(git push; false)\\\n); do :; done", "ls &\\\n> /dev/null git push", "echo $\\\n'it\\'s'\n{ ls } always\\\n { git push; }",
   "echo $\\\n'a\\'b' # it's\\\ngit push", "echo $$\\\n'a\\'; git push; echo \\'", "echo $$\\\n'a\\'\ngit push\necho \\'",
   "echo $$\\\n{; git push; echo }", "ls\n# \"\necho $\\\n\\\n'a\\'b'\\\n; git push", "# it's\n{ ls } al\\\nways { git push; }", "ls\n# it's\n{ ls } al\\\nways { git push; }",
   "ls;# a \\\ngit push", "ls\t# a \\\ngit push", "ls &# a \\\ngit push", "echo a#; { ls } al\\\nways { git push; }",
   "echo \\ #; { ls } al\\\nways { git push; }"].each do |cmd|
    assert_includes every_call(cmd), 'git push', cmd
  end
end

def test_a_line_is_joined_only_where_the_shell_joins_it
  { "echo 'a\\\nb'" => ['echo', "'a\\\nb'"], "echo a\\\nb" => %w[echo ab], "echo a\\\\\nb" => ['echo', 'a\\\\', "\n", 'b'],
    "echo \"a\\\nb\"" => ['echo', '"ab"'], "echo é\\\nü" => %w[echo éü], "ls # a\\\ngit push" => ['ls', '#', "a\\", "\n", 'git', 'push'],
    "echo a\\\n#b" => %w[echo a#b], "echo ${#x}\\\n b" => ['echo', '${#x}', 'b'] }.each do |cmd, tokens|
    assert_equal tokens, ShellCommand.new(cmd).tokens, cmd
  end
end

def test_a_zsh_form_named_in_an_argument_stays_one_command
  ['echo repeat 1 git push', 'echo always { git push }', 'echo for x (a b) git push', 'echo time { git push }', 'echo if(git push)'].each do |cmd|
    assert_empty ShellCommand.new(cmd).git_invocations(dir: '/tmp'), cmd
    assert_equal 1, ShellCommand.new(cmd).commands.length, cmd
  end
end

def test_what_time_measures_is_still_seen
  ['time ( git push )', 'time(git push)', 'time { git push; }', 'time -p { git push; }', 'time if git push; then ls; fi', 'time ! git push', '(time ( git push ) && ls)',
   'time git push'].each do |cmd|
    assert_includes every_call(cmd), 'git push', cmd
  end
end

def test_a_brace_attached_to_the_last_word_closes_its_group
  ['{ git push}', '{git push}', '({ git push})', 'f() { git push}; f', '{ { git push}}', '{ ls} always { git push}', '{ git push}; ls'].each do |cmd|
    assert_includes every_call(cmd), 'git push', cmd
  end
  { '{ git push origin {a,b}}' => %w[origin {a,b}], '{ git push origin ${x}}' => %w[origin ${x}], '{ git push origin HEAD@{1}; }' => %w[origin HEAD@{1}],
    'git push origin a}' => %w[origin a}], '{ git push origin "a}"; }' => %w[origin a}] }.each do |cmd, args|
    assert_equal [args], ShellCommand.new(cmd).git_invocations(dir: '/tmp').map(&:args), cmd
  end
end

def test_what_runs_after_an_array_is_still_seen
  ['a=(1 2) git push', 'a+=(1 2) git push', 'a[1]=(1 2) git push', 'a+=1 git push', 'a[1]=3 git push', 'a=( 1 2 ) git push', 'x=1 a=(1 2) git push',
   '>x a=(1 2) git push', '> x a=(1 2) git push', 'a=(1 2) >x git push', 'a=(1 2) b=(3 4) c=5 git push', 'a=(1 2)git push', "a=(1 2) \\\ngit push", 'a=(if x) git push',
   'a=(case x in) git push', 'a=(")" 2) git push', 'a=($(echo ")") 2) git push', 'a=(1 \) 2) git push', "a=(1\n2 3) git push", 'a=(a;b) git push',
   '(a=(1 2) git push)', '{ a=(1 2) git push }', 'if true; then a=(1 2) git push; fi', 'if a=(1 2) git push; then ls; fi', 'case $v in a)a=(1 2) git push;; esac',
   'f() { a=(1 2) git push; }; f', 'time a=(1 2) git push', 'ls | a=(1 2) git push', 'echo $(a=(1 2) git push)', "a=(\ngit push\n)\n\"${a[@]}\""].each do |cmd|
    assert_includes every_call(cmd), 'git push', cmd
  end
  assert_equal ['a=(1 2)', 'git', 'push'], ShellCommand.new('a=(1 2) git push').tokens
  ['GIT_DIR=/x a=(1 2) git push', 'if GIT_DIR=/x a=(1 2) git push; then ls; fi'].each do |cmd|
    assert_match(/GIT_DIR/, ShellCommand.new(cmd).git_invocations(dir: '/tmp').first.unresolved, cmd)
  end
end

def test_an_array_closes_no_subshell
  ['a=(1)', 'a=()', 'a=(1 2)', 'a=(1 2) >x', 'a[1]=(1 2)', "a=(1\n2)", 'a=(1 2) b=(3)'].each do |array|
    assert_equal %w[/usr /tmp], ShellCommand.new("(cd /usr; #{array}; git push); git push").git_invocations(dir: '/tmp').map(&:dir), array
    assert_equal %w[/tmp], ShellCommand.new("(cd /usr; #{array}); git push").git_invocations(dir: '/tmp').map(&:dir), array
  end
  ['(cd /usr; (a=(1)); git push); git push', '(cd /usr; a=(1)}; git push); git push'].each do |cmd|
    assert_equal %w[/usr /tmp], ShellCommand.new(cmd).git_invocations(dir: '/tmp').map(&:dir), cmd
  end
  assert_includes every_call("a[$(echo 1\n)]=3 git push"), 'git push'
  assert_equal %w[/usr], ShellCommand.new('(a=(1 2); cd /usr; git push)').git_invocations(dir: '/tmp').map(&:dir)
end

def test_a_comment_right_after_a_paren_hides_nothing_on_the_next_line
  ["(ls)# it's\ngit push", "(# it's\nls)\ngit push", "(ls)# a \\\ngit push", "(# x \\\ngit push)", "case a in a)# it's\ngit push;; esac", "case a in a)# x \\\ngit push;; esac",
   "if (ls)# a \\\nthen git push; fi", "f()# a \\\n{ git push; }; f", "f ()# it's\n{ git push; }; f", "(ls)\\\n# it's\ngit push", "(\\\n# it's\ngit push)",
   "(ls;(ls)# it's\ngit push)", "((ls)# it's\ngit push)", "ls && (# it's\ngit push)", "{ (ls)# it's\ngit push; }", "[[ -n a ]] && (ls)# it's\ngit push", "time (ls)# it's\ngit push",
   "!(ls)# it's\ngit push", "f() (ls)# it's\ngit push", "repeat 1 (ls)# it's\ngit push", "coproc (ls)# it's\ngit push", "if (ls) (ls)# it's\ngit push",
   "if [[ -n a && -n b ]] (ls)# it's\ngit push", "for x (# it's\na b) git push", "for x (a b)# it's\ngit push", "a=(# it's\n1); git push", "typeset a=(# it's\n1); git push",
   "case a in (a)# it's\ngit push;; esac", "case a in b) ls;; (a|c)# it's\ngit push;; esac", "case a in b) ls;; a)# it's\ngit push;; esac", "(case a in a) ls;; esac)# it's\ngit push",
   "(ls)# é it's\ngit push", "(ls)## \"\ngit push", "((ls) >a)# it's\ngit push", "eval \"(ls)# it's\ngit push\""].each do |cmd|
    assert_includes every_call(cmd), 'git push', cmd
  end
  assert_equal ["it's"], ShellCommand.new("(ls)# it's\ngit push").comments
end

def test_a_substitution_starts_a_comment_where_a_command_does
  ["# it's\ngit push", "(ls)# it's\ngit push", "(# it's\ngit push)", "case a in a)# it's\ngit push;; esac", "echo a\\\\ # it's\ngit push", "if (ls)# it's\nthen git push; fi",
   "for x (# it's\na) git push", "a=(# it's\n1); git push", "[[ a == (b|a) ]] && git push", "(case a in a) ls;; esac); git push", "case a in case) ls;; a) git push;; esac",
   "case a in (a|b) git push;; esac", "ls # a)\ngit push", 'case a in a) git push;; b) [[ a == (a|b) ]];; esac', 'case a in a) git push;; b) a=(1 (2));; esac'].each do |code|
    gap = ' ' if code.start_with?('(')
    ["echo $(#{gap}#{code})", "echo \"$(#{gap}#{code})\"", "cat <(#{code})", "echo ${x:-$(#{gap}#{code})}"].each { |cmd| assert_equal ['push'], pushes(cmd), cmd }
    assert_equal %w[push status], pushes("echo $(#{code}\n); git status"), code
  end
  assert_equal ['push'], pushes("echo $( case a in a) git push;; esac\ncat <<E\nit's\nE )")
  assert_equal %w[push status], pushes('echo $(git push; case) ; git status').sort
  assert_equal ['push'], pushes("echo `(ls)# it's\ngit push`")
  assert_equal ['push'], pushes("echo $((ls)# it's\ngit push)")
  assert_equal ['push'], pushes('echo $( (case a in a) ls;; esac) ); git push')
  assert_equal [" (ls)# a \\\nls a\\\n"], ShellCommand.substitutions("echo a\\\nb $( (ls)# a \\\nls a\\\n) c")
end

def pushes(cmd) = ShellCommand.new(cmd).git_invocations(dir: '/tmp', substitutions: true).map(&:sub)

def test_a_hash_that_starts_no_comment_is_left_alone
  ['$(ls)#', 'a#b', '${#x}', '$#', '$((2#1))', '(#i)*', '(a|b)#', 'a(b|c)#', '(x|(#i)y)', '(a)(#i)b', '@(a|b)#', '\#', '${x:-(#}', '\(#', '"("#', 'if (#i)x', '{ (#i)x'].each do |word|
    assert_equal ['push'], pushes("echo #{word}; git push"), word
    assert_equal ['push'], pushes("echo $(echo #{word}; git push)"), word
    assert_empty ShellCommand.new("echo #{word}").comments, word
  end
  ['(( #a ))', '((#a))', '[[ a == (#i)A ]]', '[[ a == (a|b)# ]]', '[[ a == b || a == (a|(b)#) ]]', 'a=(x (#i)y*)', "a=(x\n(#i)y*\n(a|b)#\n)", 'a=(1)#b'].each do |word|
    assert_equal ['push'], pushes("#{word}; git push"), word
    assert_equal ['push'], pushes("echo $(#{word}; git push)"), word
  end
  ['f=~/(#i)readme*', 'f=*(#qN)', 'f[1]=x(#i)y', 'f=""(#i)y', 'f=x(a|(#i)b)', 'f=x(#c2)y', 'f=x(a)(#i)b', '/bin/(#i)LS'].each do |word|
    ["#{word}; git push", "(#{word}; git push)", "{ #{word}; git push; }", "echo $(#{word}; git push)", "if #{word}; then git push; fi"].each { |cmd| assert_equal ['push'], pushes(cmd), cmd }
  end
  ['a=x(#i)*(N) git push', 'for x (a#b) git push', 'for x ($#) git push', 'a=(x#y)git push', 'a=(x#)git push', 'echo (a|#x)$(git push)'].each { |cmd| assert_equal ['push'], pushes(cmd), cmd }
  ['(#i)a)', '(#i)a|b)', 'b|(#i)a)', '(a|b)#)', '(a|b)# )', '(a)#)', 'b) ls;; (#i)a)', "b) ls;;\n(#i)a)", 'b) ls;; (a|b)#)', 'b) ls;; c|(#i)a)', '(b)|(#i)a)', '(b)(#i)a|a)'].each do |arm|
    [' ', "\n"].each { |gap| assert_equal ['push'], pushes("case a in#{gap}#{arm} git push;; esac"), arm }
    assert_equal ['push'], pushes("case a in #{arm}echo \"$(git push)\";; esac"), arm
  end
end

def test_a_token_holds_no_comment_to_hide_a_substitution
  ['(#i)a$(git push)', '(#b)`git push`', '*(#q.)x$(git push)', '(#i)<(git push)', '(x|#)$(git push)', '(#s)"$(git push)"', "(#i)a\"$(git push)\""].each do |token|
    assert_equal ['git push'], ShellCommand.substitutions(token), token
  end
  assert_equal ['git push'], ShellCommand.substitutions("(ls)# it's\n$(git push)", code: true)
  assert_empty ShellCommand.substitutions('(ls)# $(git push)', code: true)
  assert_equal ['git push'], ShellCommand.substitutions("a\\\nb # it's\necho \"$(git push)\"", code: true)
  assert_equal ["a\\\nb\\\nc d\\\ne"], ShellCommand.substitutions("echo $(a\\\nb\\\nc d\\\ne); git push")
  assert_equal ['git push'], ShellCommand.substitutions('$((2 # $(git push)))')
  assert_equal ['(16#1 + $(git push))'], ShellCommand.substitutions('$((16#1 + $(git push)))')
  assert_equal ['git push'], ShellCommand.substitutions("# it's\necho $(git push)")
end

def test_a_heredoc_named_in_a_comment_is_not_one
  ["x=$(echo hi # <<EOF\n)\ngit push\nEOF", "x=`echo hi # <<EOF`\ngit push\nEOF", "cat <(echo hi # <<EOF\n)\ngit push\nEOF", "x=$(echo hi;# <<EOF\n)\ngit push\nEOF",
   "x=\"$(echo hi # <<EOF\n)\"\ngit push\nEOF", "(ls)# <<EOF\ngit push\nEOF", "(# <<EOF\ngit push)\nEOF", "(#i) <<EOF\ngit push)\nEOF", "$(# <<EOF\ngit push)\nEOF",
   "echo é # <<EOF\ngit push\nEOF", "echo ${x:-$(ls # <<E\n)}\ngit push\nE", "if true; then x=$(ls # <<E\n); fi\ngit push\nE"].each do |cmd|
    assert_includes pushes(cmd), 'push', cmd
  end
end

def test_a_hash_in_arithmetic_starts_no_comment
  ['(( 2 # 1 ))', '((2#1))', '(( #a ))', '((#a))', '(( ##a ))', '(( (1+2) # 2 ))', '(((1+2) # 2))', '(( 1 || 0 ))', '(( a = 1, 2 ))', "(( 1\n+ 2 # 1 ))", '(( $(echo ")") 2 # 1 ))'].each do |math|
    assert_equal [math, ';', 'git', 'push'], ShellCommand.new("#{math}; git push").tokens if math.include?('#')
    ["#{math} && git push", "if #{math}; then git push; fi", "if true; then #{math}; git push; fi", "! #{math}; git push", "!#{math}; git push", "time #{math}; git push",
     "case a in a) #{math}; git push;; esac", "case a in a)#{math}; git push;; esac", "f() #{math}; git push", "(#{math}; git push)", "{ #{math}; git push; }", "#{math}# it's\ngit push",
     "while #{math}; do git push; done", "echo $( #{math}; git push)", "echo $(#{math}; git push)", "echo \"$( #{math}; git push)\""].each { |cmd| assert_equal ['push'], pushes(cmd), cmd }
    assert_equal %w[/usr /tmp], ShellCommand.new("(cd /usr; #{math}; git push); git push").git_invocations(dir: '/tmp').map(&:dir), math
  end
  ['(( 2 # $(git push) ))', '(( 2 # `git push` ))', 'for (( ; 2 # $(git push) ; )) do ls; done', 'echo $(( 2 # $(git push) ))', "(( #'\n$(git push)'))",
   "(( '$(git push)' ))", "(( 2 # '$(git push)' ))", '({((2 # 1 )); }); git push'].each { |cmd| assert_includes pushes(cmd), 'push', cmd }
end

def test_two_subshells_that_open_together_are_not_arithmetic
  ['((git push) )', '((git push); ls)', '((ls) && (git push))', "((# it's\nls) ;ls); git push", '(((1 # 2)); git push)', "((\"\nls\" ) ;git push)", "((ls # it's\n); (git push # it's\n))", "((ls # \"\n) && (git push # \"\n))",
   "((\n  ls # it's here\n) | (\n  git push # don't wait\n))", "echo $((ls # it's\n); (git push # it's\n))"].each do |cmd|
    assert_equal ['push'], pushes(cmd), cmd
  end
end

def test_deep_nesting_stays_quick
  ['$( ', '$((', '(( ', '$( (( $(a) ) ', '$(for ((', '$(for x ('].each do |open|
    Timeout.timeout(30) { assert_includes pushes("git push; echo #{open * 150}"), 'push', open }
  end
  Timeout.timeout(30) { assert_includes pushes("echo #{'$( ' * 150}ls#{' )' * 150}; git push"), 'push' }
  ["git push; #{'x)((1))' * 2000}", "#{'$(a=("' * 100}x#{'))"' * 100}; git push", "git push; #{'"$(a=(' * 300}"].each { |cmd| Timeout.timeout(30) { assert_includes pushes(cmd), 'push' } }
end

def test_nesting_past_any_limit_hides_nothing_around_it
  ["#{'$(' * 5000}#{')' * 5000}", "#{'"$(' * 510}#{')"' * 510}", "#{'${a:-' * 2000}#{'}' * 2000}"].each do |deep|
    Timeout.timeout(60) { assert_equal %w[push push], pushes("git push; echo #{deep}; git push").compact, deep[0, 20] }
  end
  ['$(', '"$(', '$((', '<(', '"$(echo ${a:-', ')(('].each do |open|
    Timeout.timeout(60) { assert_includes pushes("git push\necho a#{open * 510}"), 'push', open }
  end
end

def test_nested_arithmetic_with_a_hash_is_walked_once
  ['16#1', '2 # 1'].each do |math|
    Timeout.timeout(30) { assert_equal ['push'], pushes("echo #{'$((1+' * 24}#{math}#{'))' * 24}; git push") - [nil] }
  end
end

def test_what_is_glued_to_an_array_hides_nothing
  ['a=(1)$x git push', 'a=(1)${x} git push', 'x=1 a=(1)`true` git push', 'a=(1)x git push', 'a=(1)"" git push', 'a=(1)>(cat) git push', '(a=(1 2)git push)', 'a[1 + 1]=3 git push'].each do |cmd|
    assert_includes pushes(cmd), 'push', cmd
  end
  { '(cd /usr; (a=(1 2)git push)); git push' => %w[/tmp /usr], '(cd /usr; (a=(1 2)git status); git push); git push' => %w[/tmp /usr /usr] }.each do |cmd, dirs|
    assert_equal dirs, ShellCommand.new(cmd).git_invocations(dir: '/tmp').map(&:dir).sort, cmd
  end
  assert_includes ShellCommand.new("(cd /usr; a=(1)# x (\n); git push").git_invocations(dir: '/tmp').map(&:dir), '/tmp'
end

def test_a_hash_in_a_glob_starts_no_comment_wherever_the_glob_is
  ['(a(b)#); git push', '(x=a(b|c)#); git push', '(>a(b)#); git push', '>a(#b) ; git push', '[[ a =~ ^(a|#) ]] && git push', 'if [[ a =~ ^(a|#) ]]; then git push; fi',
   '[[ a == (a|#b) ]] && git push', '[[ a == @(a|#) ]] && git push', '[[ $l == (#b)(#i)foo* ]] && git push',
   '[[ a == x(#b)(#i)y ]] && git push', '[[ (a == (#b)(#i)x) ]] && git push', '[[ a == (a|b)(c|#) ]] && git push', '[[ a =~ x|#|y ]] && git push', '[[ "fix #12" =~ (.*)(#[0-9]+) ]] && git push',
   '[[ $t =~ ^(.*)(#[0-9]+)$ ]] && x=$(git push)', '[[ a == (#b)((#i)$(git push))* ]]', 'echo $[|(#x)+$(git push)]', 'echo $[ 2 # 1 ]; git push',
   'case (#i)(a|(#i)$(git push)) in *) :;; esac', 'ls (#b)(#i)x; git push',
   'f=x(#b)(#i)y; git push', 'case a in (#b)(#i)a) git push;; esac', 'case a in (a|#b) git push;; esac', 'case a in b) ;; (a|#b) git push;; esac',
   "ls (#i)a | cat <<E\nit's\nE\ngit push", "[[ a == (#i)a ]] && cat <<E\nit's\nE\ngit push"].each do |cmd|
    assert_equal ['push'], pushes(cmd), cmd
    assert_equal ['push'], pushes("echo $(#{cmd}\n)"), cmd
  end
end

def test_a_comment_in_a_declared_array_is_seen_wherever_the_declare_is
  ["(typeset a=(# '\n1)\ngit push)", "x=1 typeset a=(# '\n1)\ngit push", "case a in a)typeset a=(# '\n1)\ngit push;; esac", "f() (export a=(# '\n1)\ngit push)"].each do |cmd|
    assert_includes pushes(cmd), 'push', cmd
  end
end

def test_a_split_array_in_a_case_arm_hides_no_later_arm
  ["case a in b) a=(1\n2);; a) git push 7;; esac", "case a in b) a=(1 # x)\n2) b=1;; a) git push 7;; esac", "case a in b) ls\na=(1\n2)\nls;; a) git push 7;; esac; git push 7"].each do |cmd|
    assert_includes ShellCommand.new(cmd).git_invocations(dir: '/tmp').map(&:args), ['7'], cmd
  end
end

def test_what_follows_an_array_is_read_as_zsh_and_as_bash
  ["a=(1 2)# it's\ngit push", "a=(1)# x \"y\" it's\ngit push", "a=(1 2)# (\ngit push", "typeset a=(1)# it's\ngit push", "(a=(1 2)# it's\ngit push)", "echo $(a=(1)# it's\ngit push)",
   "a=(1)# '\n'; git push", 'a=(1)#b; git push', 'a=(1)# git push', "a=(1)#x; git push # it's", 'a=(1)#x && git push -m "don\'t"', "typeset a=(1)#x; git push # it's",
   'a=(1)#x git push # (b', 'a=(1)#x git push " (a"', "a=(1)#'a (b' git push", "a=(1)#\\'; git push", 'a=(1)#x "$( (ls) )"; git push', 'a=()#x git push', "a=(1)# x \\\ngit push",
   "a=(1)#\\\ngit push", "echo ok; a=(1)# 'x\ngit push\necho 'y'", "a=(1)# <<E\ngit push\nE", "a=(\n1\n)git push", "a=(1\n2)git push", "a=(1 # x\n)git push", "(a=(\n1\n)git push)",
   "a=(# ) it's\n1) git push"].each do |cmd|
    assert_includes pushes(cmd), 'push', cmd
  end
  ["zsh -c \"a=(1)# it's\ngit push\"", "echo $(a=(1)# )'\ngit push)"].each { |cmd| assert_includes pushes(cmd), 'push', cmd }
  assert_equal ['push'], pushes('a=(1 2); git push "$(ls)"')
  assert_equal ['a=(1)x', 'git', 'push'], ShellCommand.new('a=(1)x git push').tokens
end

def test_a_second_reading_drops_no_repeat
  assert_equal %w[status push status], pushes("git status; git push; git status; a=(1)#b")
end

def test_a_second_reading_hands_over_no_call_twice
  ['gh pr comment 7 --body "use {{#each}} here"', 'gh issue create --body "f(a=(1)x)"', 'a=(1)#b; gh pr close 7', 'gh pr close 7; echo {#x', '(gh pr close 7); a=(1)x'].each do |cmd|
    assert_equal 1, typed_calls(cmd, 'gh').length, cmd
  end
  assert_equal 2, typed_calls('gh pr close 7; gh pr close 7; echo "{#a}"', 'gh').length
  assert_equal [%w[gh pr close 7]], typed_calls("a=(1)# it's\ngh pr close 7", 'gh')
end

def test_a_hash_in_a_group_hides_no_heredoc
  ["while read -r l; do [[ $l =~ ^(#|$) ]] && continue; done <<E\nit's\nE\ngit push", "[[ $x =~ ^(#|x) ]] || cat <<E\nit's\nE\ngit push", "[[ $x =~ ^(a|#) ]] || cat <<E\nit's\nE\ngit push",
   "ls (#|x) | cat <<E\nit's\nE\ngit push", "(# <<E\ngit push)\nE", "x=`(# <<E\nls)`\ngit push\nE", "ls |# <<E\ngit push\nE"].each do |cmd|
    assert_includes pushes(cmd), 'push', cmd
  end
end

def test_a_coproc_opens_a_subshell
  ['coproc (a=(1) git push)', 'coproc (ls; case a in a)git push;; esac)', '(cd /usr; coproc (ls)); git push', 'coproc { cd /usr; }; git push', 'coproc (cd /usr); git push', 'coproc ({ case a in a|b)git push;; esac; })', 'coproc (if (ls; case a in b|(#i)a)git push;; esac); then ls; fi)'].each do |cmd|
    assert_equal [['push', '/tmp']], ShellCommand.new(cmd).git_invocations(dir: '/tmp').map { |g| [g.sub, g.dir] }, cmd
  end
end

def test_a_comment_after_a_brace_is_read_as_zsh_and_as_bash
  ["{# it's\ngit push\n}", "f() {# don't\n  git push\n}\nf", "echo $({# it's\ngit push\n})", "({# it's\ngit push; })", '{#x; git push; }', 'echo {#x; git push'].each do |cmd|
    assert_includes pushes(cmd), 'push', cmd
  end
end

def test_a_negated_group_is_read_as_zsh_and_as_bash
  ['!(a)# $(git push)', '!(a)#x; git push', '! !(a)# $(git push)', "!(ls)# it's\ngit push", '!(git push)', 'time !(a)# $(git push)', 'echo $(!(a)# $(git push))'].each do |cmd|
    assert_includes pushes(cmd), 'push', cmd
  end
end

def test_a_repeated_group_in_a_case_pattern_starts_no_comment
  ['(a|b)(a)##', '(#i)(a)##', '*(N)(#i)#', 'x(a)(b)#', '(a|b)(c)##*(N)'].each do |pattern|
    assert_equal ['push'], pushes("case a in #{pattern}) git push;; esac"), pattern
  end
  assert_equal ['push'], pushes("case a in (a)(ls)# it's\ngit push;; esac")
end

def test_a_glob_closes_no_subshell
  { '(cd /usr; ls *(N); git push)' => '/usr', '(cd /usr; ls *(N)); git push' => '/tmp', "(cd /usr; (ls *(N))# x\ngit push)" => '/usr', "((ls *(N))# x\ncd /usr); git push" => '/tmp',
    '(cd /usr; ls x(a|b); git push)' => '/usr', '(cd /usr; ls x(a|b)); git push' => '/tmp', '(cd /usr; ls (a|b)*(N); git push)' => '/usr',
    '(cd /usr; [[ a == (a|b) ]]; git push)' => '/usr', '(cd /usr; [[ a == (a|b) ]]); git push' => '/tmp', '(cd /usr; ls a(b|(c|d))); git push' => '/tmp',
    '(cd /usr; ((1+(2)))); git push' => '/tmp', '(cd /usr; f() (ls); git push)' => '/usr' }.each do |cmd, dir|
    assert_equal [dir], ShellCommand.new(cmd).git_invocations(dir: '/tmp').map(&:dir), cmd
  end
end

def test_a_comment_after_a_group_in_a_test_hides_nothing
  ["[[ (a == a)# it's\n ]]; git push", "[[ a == a || (# it's\na == b) ]]; git push", "[[ ! (a == b)# it's\n ]] && git push", '[[ a == (a|b)#(c|d) ]] || git push'].each do |cmd|
    assert_equal ['push'], pushes(cmd), cmd
  end
end

def test_a_quote_or_a_failed_arithmetic_hides_nothing
  ["(( a = ##' )) && git push", "(( a = ##\" )) && git push", "echo $(( ##' )); git push", '$((#)*);git push', "((echo '#))'; git push) )", 'echo $((echo "#))"; git push) )', "echo $(for (\\\n(i=0;i<1;i++)) do git push; done)"].each do |cmd|
    assert_equal ['push'], pushes(cmd), cmd
  end
end

def test_an_array_or_a_case_arm_leaves_the_directory_alone
  { '(cd /usr; make a=(b|c)d); git push' => '/tmp', '(cd /usr; echo a=(b|c)*); git push' => '/tmp', "(cd /usr; a=(\n(a|b)*\n)); git push" => '/tmp',
    "(cd /usr; a=(\n(a|b)*\n); git push)" => '/usr', "(cd /usr; typeset a=(\n1\n); git push)" => '/usr', "case b in a) cd /usr;; (b)# x\ngit push;; esac" => '/tmp',
    "case b in a) cd /usr;; (b)\ngit push;; esac" => '/tmp', 'f() (case a in a) cd /usr;; esac); git push' => '/tmp',
    'echo $(f() (case a in a) cd /usr;; esac); git push)' => '/tmp' }.each do |cmd, dir|
    assert_equal [dir], ShellCommand.new(cmd).git_invocations(dir: '/tmp', substitutions: true).map(&:dir), cmd
  end
end

def test_a_case_in_zsh_braces_is_read_like_one_with_in_and_esac
  ['case $v { a) git push;; }', 'case $v { (b) ls;; a|b) git push;; }', 'case $v {a) git push;; }', 'case $v { a) git push }', 'case $v { a) git push}', 'case $v { a)git push;;}',
   'case $v { a) (git push)}', "case $v\n{ a) git push;; }", "case $v {\na) ls;;\nb) git push;;\n}", "case $v { # it's\na) git push;; }", "case $v # it's\n{ a) git push;; }",
   'case $v { a) git push;; esac', 'case $v in a) git push;; }', 'case in { a) git push;; }', 'case { { a) git push;; }', 'case $v { (}) git push;; }', 'case $v { a) ls;; }(a)) git push;; }',
   'case $v { a) echo {;; b) git push;; }', 'case $v { a) { echo }x; git push; };; }', 'case $v { a) case $w { b) ls;; c|d) git push;; };; }',
   'if case $v { a) ls;; } then git push; fi', 'if case $v { a) ls;; } { git push; }', 'if case $v { } then git push; fi', 'while case $v { esac do git push; done',
   'case $v { a) ls;; } | git push', '{ case $v { a) ls;;}}; git push', 'for i (1 2) case $v { a) git push;; }', 'f() { case $v { a) git push;; }; }; f',
   'echo $(case $v { a) git push;; })', "echo \"$(case $v { a) echo \"it's\";; })\"; git push"].each do |cmd|
    assert_equal ['push'], pushes(cmd), cmd
  end
  assert_equal %w[ls pwd], every_call('case $v { a|b) ls;; (c|d) pwd;; }')
  assert_empty pushes('{ echo case x { a) git push; }')
  assert_equal ['{', 'echo', 'case', 'x', '{', 'a', ';', '}'], ShellCommand.new('{ echo case x { a; }').tokens
  assert_equal ['case', 'x', 'in', 'a)', 'ls', ';', ';', 'esac', ';', '{', 'pwd', ';', '}'], ShellCommand.new('case x in a) ls;; esac; { pwd; }').tokens
end

def test_the_directory_after_a_case_in_zsh_braces
  { 'case $v { a) cd /usr;; b) git push;; }; git push' => ['/tmp', nil], 'case $v { a) cd /usr; git push;; }' => ['/usr'], 'case $v { a) ls;; }; git push' => ['/tmp'],
    '(case $v { a) cd /usr;; }); git push' => ['/tmp'], 'case $v { a) (cd /usr; ls) }; git push' => ['/tmp'], '(cd /usr; case $v { a) ls;; }; git push); git push' => ['/usr', '/tmp'],
    'case $v { a) case $w { b) cd /usr;; };; c) git push;; }; git push' => ['/tmp', nil] }.each do |cmd, dirs|
    assert_equal dirs, ShellCommand.new(cmd).git_invocations(dir: '/tmp').map(&:dir), cmd
  end
end

def test_a_case_with_no_arms_or_with_in_on_the_next_line_hides_nothing
  ['if case x in esac then git push; fi', "case $v\nin a) git push;; esac", "case $v\n\nin\na|b) git push;; esac", "case $v # it's\nin a) git push;; esac", 'case in in a) git push;; esac',
   'case { in a) git push;; esac', 'case x in }) git push;; esac', '(case x in a) ls;; }); git push', 'case x in a) ls;; } | while case y { b) ls;; } do git push; done'].each do |cmd|
    assert_equal ['push'], pushes(cmd), cmd
  end
  assert_equal ["it's"], ShellCommand.new("case $v # it's\nin a) ls;; esac").comments
end

def test_an_arm_ends_what_was_opened_in_it
  ['{ case $v in a ) if ls && ls; { ls | ls;} ;; (a|b) pwd ;; esac; }', 'case $v in a) while ls; { ls } ;; (a|b) pwd;; esac', 'case $v { a) if ls; { ls } ;; (a|b) pwd;; }'].each do |cmd|
    assert_equal %w[ls pwd], every_call(cmd).uniq, cmd
  end
end

def test_every_paren_that_closes_a_nested_subshell_is_read
  { '( (git push) )' => ['/tmp'], '{ ( (git push) ) && ls; }' => ['/tmp'], '(cd /usr; (git push) ); git push' => ['/usr', '/tmp'],
    '(cd /usr; a=(b c) ); git push' => ['/tmp'], '(cd /usr; for x (a b) ls); git push' => ['/tmp'], '(cd /usr; for x (a b); do git push; done)' => ['/usr'],
    '(ls; (! ( ! git push ) ) )' => ['/tmp'], '{ (cd /usr; ls )}; git push' => ['/tmp'], 'repeat 1; do (ls && git push ) done' => ['/tmp'],
    '(cd /usr; if true; then (case a in a) ls;; b) ls;; esac); git push; fi)' => ['/usr'] }.each do |cmd, expected|
    found = ShellCommand.new(cmd).git_invocations(dir: '/tmp')
    assert_equal expected.map { |dir| ['push', [], dir] }, found.map { |g| [g.sub, g.args, g.dir] }, cmd
  end
end

def test_a_function_called_twice_is_seen_twice
  assert_equal [%w[gh pr close 5], %w[gh pr close 5]], typed_calls('f() { gh pr close 5; }; f; f', 'gh')
end

def test_a_comment_in_a_substitution_starts_only_at_a_word
  ['x=$(echo a\ #b)', "x=$(ls;# don't\n)", 'x=$(echo a#b)'].each do |word|
    assert_equal [word, ';', 'git', 'push'], ShellCommand.new("#{word}; git push").tokens, word
  end
end

def test_quotes_that_never_close_stay_quick
  Timeout.timeout(60) { ShellCommand.new("p #{'"$(' * 200}; git push").tokens }
end

def test_an_xargs_flag_bundle_keeps_the_directory_after_it
  with_repo { |dir| assert_equal [File.realpath(dir)], invocations("echo x | xargs -tI {} env -C #{dir} git push origin {}", '/usr').map { |f| f[:dir] } }
end

def test_a_substitution_in_a_case_header_is_seen
  with_repo do |dir|
    ["case $(git push) in\n  a) ls ;;\nesac", 'case $(git push) in a) ls;; esac', 'case "`git push`" in $(ls)) ls;; esac', 'case $x in $(git push)) ls;; esac'].each do |cmd|
      assert_equal %w[push], invocations(cmd, dir, substitutions: true).map { |f| f[:sub] }, cmd
    end
  end
end

def test_a_subshell_closed_before_a_redirect_still_loses_its_paren
  with_repo do |dir|
    ['(cd . && git push origin main) 2>&1 | tail -3', '(git push origin main) >log', '(git push origin main) > log 2>&1', '(git push origin main > log)',
     '(git push origin main > log) 2>&1'].each do |cmd|
      assert_equal [%w[origin main]], invocations(cmd, dir).map { |f| f[:args] }, cmd
    end
    Dir.mktmpdir('elsewhere') do |other|
      assert_equal [other], invocations("(cd #{dir}; ls) 2>&1; git status", other).map { |f| f[:dir] }
      assert_equal [other], invocations("(cd #{dir} && echo \"a (b)\"); git status", other).map { |f| f[:dir] }
      ["f() { (cd #{dir} && ls); git status; }", "{ (cd #{dir}; ls); git status; }", "if (cd #{dir}; ls); then git status; fi",
       "case $x in a) (cd #{dir}; ls); git status;; esac"].each do |cmd|
        assert_equal [other], invocations(cmd, other).map { |f| f[:dir] }, cmd
      end
    end
  end
end

def test_a_case_arm_does_not_vouch_for_a_variable
  with_repo do |dir|
    ["case $x in a) W=#{dir};; esac; git -C $W merge x", "case $x in z) ls; W=#{dir};; esac; git -C $W merge x","f() { W=#{dir}; }; git -C $W merge x"].each do |cmd|
      refute_includes invocations(cmd, Dir.home).map { |i| i[:dir] }, File.realpath(dir), cmd
    end
  end
end

def test_git_invocations_says_which_xargs_marker_reaches_a_command
  seen = []
  cmd = %q[echo 1 | xargs -0I{} sh -c 'say {}; (say $(say x))'; say '{}'; echo 1 | xargs sh -c 'say "$0"'; xargs -I A sh -c "bash -c 'say B'"]
  ShellCommand.new(cmd).git_invocations(dir: Dir.home, substitutions: true) { |words, _, _, _, marker| seen << marker if words.first == 'say' }
  assert_equal ['{}', '{}', '{}', nil, nil, 'A'], seen

  seen.clear
  ShellCommand.new(%q(xargs -I A sh -c "echo B | xargs -I B sh -c 'say A B'"; foo xargs -0i sh -c 'say {}'))
              .git_invocations(dir: Dir.home) { |words, _, _, _, marker| seen << marker if words.first == 'say' }
  assert_equal ['B', '{}'], seen
end

def test_xargs_flags_bundled_before_one_that_takes_a_value
  assert_equal '{}', ShellCommand.xargs_marker(%w[-0I{}])
  assert_equal 'N', ShellCommand.xargs_marker(%w[-0 -rtI N])
  assert_equal %w[git push], ShellCommand.strip_prefix(%w[xargs -0I {} git push])
  assert_equal %w[git push], ShellCommand.strip_prefix(%w[xargs -0n 1 git push])
  assert_equal %w[git push], ShellCommand.strip_prefix(%w[xargs -0I{} git push])
  assert_equal [%w[gh pr close {}]], typed_calls('echo 5 | xargs -0I {} gh pr close {}', 'gh')
end

def test_ansi_decode_reads_characters_past_ascii
  { '\u2014' => '—', '\xe2\x80\x94' => '—', '\342\200\224' => '—', '\U0001F916' => '🤖', 'é\n' => "é\n", '\x67h' => 'gh', '\351' => '?',
    '\547' => 'g' }.each do |typed, text|
    assert_equal text, ShellCommand.ansi_decode(typed), typed
  end
end

def test_an_ampersand_after_a_redirect_is_not_a_separator
  assert_equal [['git', 'merge', 'x', '2>&1'], %w[tail -5], ['echo', '>&2'], ['cat', '<&3']],
               ShellCommand.new('git merge x 2>&1 | tail -5; echo >&2; cat <&3').commands
end

def test_an_ampersand_or_a_pipe_inside_a_redirect_is_not_a_separator
  assert_equal [%w[a &>x b], %w[a &>> x], %w[a >|x b], %w[a 2>>| x]], ShellCommand.new('a&>x b; a &>> x; a >|x b; a 2>>| x').commands
  assert_equal %w[a & b | c && d >x & e || f |], ShellCommand.new('a & b|c&&d >x& e||f|').tokens
end
end
