# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'open3'
require 'json'
require 'rbconfig'
require_relative '../lib/common/hook_io'

class HookIOTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir('hook-io')
    @path = File.join(@dir, 'A.java')
    File.write(@path, "a\nb\na\n")
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def test_write_replaces_the_file
    assert_equal ["a\nb\na\n", "x\n"], HookIO.before_after('Write', { 'content' => "x\n" }, @path)
  end

  def test_write_to_a_missing_file_starts_empty
    assert_equal ['', "x\n"], HookIO.before_after('Write', { 'content' => "x\n" }, File.join(@dir, 'B.java'))
  end

  def test_edit_replaces_the_first_match_only
    _, after = HookIO.before_after('Edit', { 'old_string' => 'a', 'new_string' => 'z' }, @path)
    assert_equal "z\nb\na\n", after
  end

  def test_edit_replace_all
    _, after = HookIO.before_after('Edit', { 'old_string' => 'a', 'new_string' => 'z', 'replace_all' => true }, @path)
    assert_equal "z\nb\nz\n", after
  end

  def test_multi_edit_applies_in_order
    edits = [{ 'old_string' => 'b', 'new_string' => 'c' }, { 'old_string' => 'c', 'new_string' => 'd' }]
    _, after = HookIO.before_after('MultiEdit', { 'edits' => edits }, @path)
    assert_equal "a\nd\na\n", after
  end

  def test_new_text_goes_in_literally
    File.write(@path, 'a b c')
    edit = { 'old_string' => 'b', 'new_string' => "\\` \\' \\0 \\\\" }
    after = "a #{edit['new_string']} c"
    { 'Edit' => [edit, edit.merge('replace_all' => true)],
      'MultiEdit' => [{ 'edits' => [edit] }, { 'edits' => [edit.merge('replace_all' => true)] }] }.each do |tool, inputs|
      inputs.each { |input| assert_equal ['a b c', after], HookIO.before_after(tool, input, @path), "#{tool} #{input}" }
    end
  end

  def test_multi_edit_without_an_edits_array_changes_nothing
    assert_equal ["a\nb\na\n", "a\nb\na\n"], HookIO.before_after('MultiEdit', { 'edits' => 'x' }, @path)
  end

  def test_other_tools_change_nothing
    assert_equal ["a\nb\na\n", "a\nb\na\n"], HookIO.before_after('NotebookEdit', {}, @path)
  end
end

class HookIOContractTest < Minitest::Test
  POINTER = "If this block contradicts the guard's own rule, file it per pref-report-a-bug and carry on.\n"

  LIB = File.expand_path('../lib', __dir__)
  TEE = 'require "stringio"; $stdin = StringIO.new($stdin.read); '
  BASH = '{"session_id":"s1","tool_name":"Bash","hook_event_name":"PreToolUse","tool_input":{"command":"ls"}}'

  def setup
    @ledger = Dir.mktmpdir('hook-ledger')
  end

  def teardown
    FileUtils.remove_entry(@ledger)
  end

  def hook(code, stdin: '', env: {})
    env = { 'HOOK_LEDGER_DIR' => @ledger }.merge(env)
    out, err, status = Open3.capture3(env, RbConfig.ruby, "-I#{LIB}", '-rcommon/hook_io', '-e', code, stdin_data: stdin)
    [status.exitstatus, out, err]
  end

  def ledger
    path = File.join(@ledger, 'decisions.jsonl')
    File.exist?(path) ? File.readlines(path).map { |line| JSON.parse(line).except('at') } : []
  end

  def row(decision, reason, guard: 'g') = { 'guard' => guard, 'decision' => decision, 'session' => 's1', 'tool' => 'Bash',
                                             'event' => 'PreToolUse', 'reason' => reason, 'input' => LS }

  LS = Digest::SHA256.hexdigest('{"command":"ls"}')[0, 12]

  def test_two_calls_log_different_digests_and_never_the_input
    hook("#{TEE}HookIO.block!('g', 'no.')", stdin: BASH)
    hook("#{TEE}HookIO.block!('g', 'no.')", stdin: BASH.sub('"ls"', '"cat secret-token-123"'))
    digests = ledger.map { |r| r['input'] }
    assert_equal 2, digests.uniq.length
    assert digests.all? { |d| d.match?(/\A\h{12}\z/) }
    refute_includes File.read(File.join(@ledger, 'decisions.jsonl')), 'secret-token-123'
  end

  def test_a_payload_with_no_tool_input_logs_no_digest
    hook("#{TEE}HookIO.block!('g', 'no.')", stdin: '{"session_id":"s1","hook_event_name":"Stop"}')
    assert_equal [{ 'guard' => 'g', 'decision' => 'block', 'session' => 's1', 'tool' => nil, 'event' => 'Stop', 'reason' => 'no.' }],
                 ledger
  end

  def test_each_decision_writes_one_row_with_the_session_and_tool
    hook("#{TEE}HookIO.block!('g', 'no.')", stdin: BASH)
    hook("#{TEE}HookIO.ask!('g', 'why')", stdin: BASH)
    hook("#{TEE}HookIO.warn!('g', 'note')", stdin: BASH)
    hook("#{TEE}HookIO.fail_open!('g', 'boom', 'this push')", stdin: BASH)
    assert_equal [row('block', 'no.'), row('ask', 'why'), row('warn', 'note'), row('fail_open', 'boom, so this push went unchecked')],
                 ledger
  end

  def test_a_guard_that_read_the_payload_itself_still_names_the_session
    hook('HookIO.guard("g") { HookIO.block!("g", "x") }', stdin: BASH)
    assert_equal [row('block', 'x')], ledger
  end

  def test_a_crash_is_one_crash_row
    hook('HookIO.guard("g") { raise "boom" }', stdin: BASH)
    hook('HookIO.guard("g", on_error: :closed) { raise "boom" }', stdin: BASH)
    assert_equal [row('crash', 'crashed (RuntimeError: boom)')] * 2, ledger
  end

  def test_a_one_argument_block_is_logged_under_the_script_name
    Dir.mktmpdir do |dir|
      script = File.join(dir, 'some_guard.rb')
      File.write(script, "#{TEE}HookIO.block!('raw text')")
      Open3.capture3({ 'HOOK_LEDGER_DIR' => @ledger }, RbConfig.ruby, "-I#{LIB}", '-rcommon/hook_io', script, stdin_data: BASH)
    end
    assert_equal [row('block', 'raw text', guard: 'some_guard')], ledger
  end

  def test_a_one_argument_block_and_a_warn_from_one_hook_share_its_name
    Dir.mktmpdir do |dir|
      script = File.join(dir, 'some_guard.rb')
      File.write(script, "#{TEE}ARGV.first == 'warn' ? HookIO.warn!('some-guard', 'note') : HookIO.block!('raw text')")
      %w[block warn].each do |mode|
        Open3.capture3({ 'HOOK_LEDGER_DIR' => @ledger }, RbConfig.ruby, "-I#{LIB}", '-rcommon/hook_io', script, mode, stdin_data: BASH)
      end
    end
    assert_equal [row('block', 'raw text', guard: 'some_guard'), row('warn', 'note', guard: 'some_guard')], ledger
  end

  def test_pass_and_allow_write_nothing
    hook("#{TEE}HookIO.pass!", stdin: BASH)
    hook("#{TEE}HookIO.allow!('g', 'ok')", stdin: BASH)
    assert_empty ledger
  end

  def test_a_ledger_it_cannot_write_never_changes_the_decision
    blocker = File.join(@ledger, 'file')
    File.write(blocker, '')
    assert_equal [2, '', "BLOCKED by g hook: no.\n" + POINTER],
                 hook("#{TEE}HookIO.block!('g', 'no.')", stdin: BASH, env: { 'HOOK_LEDGER_DIR' => blocker })
  end

  def test_pass_exits_zero_silently
    assert_equal [0, '', ''], hook('HookIO.pass!')
  end

  def test_bare_allow_still_exits_zero_silently
    assert_equal [0, '', ''], hook('HookIO.allow!')
  end

  def test_allow_with_a_reason_is_a_permission_decision
    rc, out, err = hook('HookIO.allow!("g", "cleared")')
    assert_equal [0, ''], [rc, err]
    assert_equal({ 'hookSpecificOutput' => { 'hookEventName' => 'PreToolUse', 'permissionDecision' => 'allow',
                                             'permissionDecisionReason' => 'g: cleared' } }, JSON.parse(out))
  end

  def test_ask
    rc, out, = hook('HookIO.ask!("g", "why")')
    assert_equal 0, rc
    assert_equal 'ask', JSON.parse(out).dig('hookSpecificOutput', 'permissionDecision')
    assert_equal 'g: why', JSON.parse(out).dig('hookSpecificOutput', 'permissionDecisionReason')
    refute_includes out, 'updatedInput'
  end

  def test_ask_can_change_the_input_it_asks_about
    _, out, = hook('HookIO.ask!("g", "why", input: { "command" => "b" })')
    assert_equal({ 'hookEventName' => 'PreToolUse', 'permissionDecision' => 'ask', 'permissionDecisionReason' => 'g: why',
                   'updatedInput' => { 'command' => 'b' } }, JSON.parse(out)['hookSpecificOutput'])
  end

  def test_one_argument_block_prints_the_message_as_is
    assert_equal [2, '', "raw text\n" + POINTER], hook('HookIO.block!("raw text")')
  end

  def test_block_names_the_guard
    assert_equal [2, '', "BLOCKED by g hook: no.\n" + POINTER], hook('HookIO.block!("g", "no.")')
  end

  def test_block_with_a_leading_newline_keeps_the_header_bare
    assert_equal [2, '', "BLOCKED by g hook:\n\n  • a\n" + POINTER], hook('HookIO.block!("g", "\n\n  • a")')
  end

  def test_warn_is_a_system_message
    rc, out, err = hook('HookIO.warn!("g", "note")')
    assert_equal [0, ''], [rc, err]
    assert_equal({ 'systemMessage' => 'g: note' }, JSON.parse(out))
  end

  def test_warn_with_an_event_adds_context
    _, out, = hook('HookIO.warn!("g", "note", event: "PostToolUse")')
    assert_equal({ 'systemMessage' => 'g: note',
                   'hookSpecificOutput' => { 'hookEventName' => 'PostToolUse', 'additionalContext' => 'g: note' } },
                 JSON.parse(out))
  end

  def test_warn_with_a_leading_newline_keeps_the_header_bare
    _, out, = hook('HookIO.warn!("g", "\n  • a", event: "PreToolUse")')
    assert_equal({ 'systemMessage' => "g:\n  • a",
                   'hookSpecificOutput' => { 'hookEventName' => 'PreToolUse', 'additionalContext' => "g:\n  • a" } },
                 JSON.parse(out))
  end

  def test_fail_open_says_what_went_unchecked
    rc, out, = hook('HookIO.fail_open!("g", "boom", "this push")')
    assert_equal 0, rc
    assert_equal 'g: boom, so this push went unchecked', JSON.parse(out)['systemMessage']
  end

  def test_fail_closed_blocks
    assert_equal [2, '', "BLOCKED by g hook: boom\n" + POINTER], hook('HookIO.fail_closed!("g", "boom")')
  end

  def test_guard_yields_the_payload_and_passes_when_the_block_returns
    assert_equal [0, 'ls', ''], hook('HookIO.guard("g") { |p| print HookIO.command(p) }',
                                     stdin: '{"tool_input":{"command":"ls"}}')
  end

  def test_guard_lets_an_exit_inside_the_block_through
    assert_equal [2, '', "BLOCKED by g hook: x\n" + POINTER], hook('HookIO.guard("g") { HookIO.block!("g", "x") }', stdin: '{}')
  end

  def test_guard_fails_open_on_a_bad_payload
    rc, out, = hook('HookIO.guard("g", what: "this edit") { raise "unreached" }', stdin: 'nope')
    assert_equal 0, rc
    assert_equal 'g: the tool payload did not parse as JSON, so this edit went unchecked', JSON.parse(out)['systemMessage']
  end

  def test_guard_fails_closed_on_a_bad_payload
    rc, _, err = hook('HookIO.guard("g", on_error: :closed) { raise "unreached" }', stdin: 'nope')
    assert_equal 2, rc
    assert_equal "BLOCKED by g hook: the tool payload did not parse as JSON\n" + POINTER, err
  end

  def test_guard_fails_open_on_a_crash
    rc, out, = hook('HookIO.guard("g") { raise "boom" }', stdin: '{}')
    assert_equal 0, rc
    assert_equal 'g: crashed (RuntimeError: boom), so this call went unchecked', JSON.parse(out)['systemMessage']
  end

  def test_guard_routes_a_load_error_too
    rc, _, err = hook('HookIO.guard("g", on_error: :closed) { require "no/such/lib" }', stdin: '{}')
    assert_equal 2, rc
    assert_match(/\ABLOCKED by g hook: crashed \(LoadError: cannot load such file -- no\/such\/lib\)/, err)
  end

  def test_command_tolerates_a_missing_tool_input
    assert_equal '', HookIO.command({})
    assert_equal '', HookIO.command({ 'tool_input' => 'x' })
  end

  def test_cwd_falls_back_to_the_process_dir
    assert_equal '/x', HookIO.cwd({ 'cwd' => '/x' })
    assert_equal Dir.pwd, HookIO.cwd({ 'cwd' => '' })
    assert_equal Dir.pwd, HookIO.cwd({})
  end

  def test_unattended_is_only_what_ax_said
    assert_equal [0, 'true', ''], hook('print HookIO.unattended?', env: { 'CLAUDE_JOB_DIR' => '/j', 'AX_ATTENDED' => '0' })
    assert_equal [0, 'false', ''], hook('print HookIO.unattended?', env: { 'CLAUDE_JOB_DIR' => '/j', 'AX_ATTENDED' => nil })
    assert_equal [0, 'false', ''], hook('print HookIO.unattended?', env: { 'CLAUDE_JOB_DIR' => nil, 'AX_ATTENDED' => nil })
  end

  def test_a_job_ax_launched_before_ax_attended_zero_reads_its_respawn_flags
    Dir.mktmpdir do |job|
      File.write(File.join(job, 'state.json'), JSON.generate('respawnFlags' => ['--disallowed-tools', 'x']))
      assert_equal [0, 'true', ''], hook('print HookIO.unattended?', env: { 'CLAUDE_JOB_DIR' => job, 'AX_ATTENDED' => nil })
      File.write(File.join(job, 'state.json'), JSON.generate('respawnFlags' => ['--model', 'opus']))
      assert_equal [0, 'false', ''], hook('print HookIO.unattended?', env: { 'CLAUDE_JOB_DIR' => job, 'AX_ATTENDED' => nil })
      File.write(File.join(job, 'state.json'), '[]')
      assert_equal [0, 'false', ''], hook('print HookIO.unattended?', env: { 'CLAUDE_JOB_DIR' => job, 'AX_ATTENDED' => nil })
    end
  end

  def test_an_attended_job_is_not_unattended
    assert_equal [0, 'false', ''],
                 hook('print HookIO.unattended?', env: { 'CLAUDE_JOB_DIR' => '/j', 'AX_ATTENDED' => '1' })
  end
end
