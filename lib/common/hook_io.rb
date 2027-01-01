# frozen_string_literal: true

require 'digest'
require 'json'
require 'time'
require_relative 'session_ledger'

# Stdin/exit-code plumbing for a Claude Code hook.
#
# A hook that raises blocks every tool call it matches, so payload parsing fails
# open: a payload we cannot parse is a payload we let through.
module HookIO
  ALLOW = 0
  BLOCK = 2
  REPORT_A_BUG = "If this block contradicts the guard's own rule, file it per pref-report-a-bug and carry on."

  def self.payload(io = $stdin)
    parsed = JSON.parse(io.read)
    @payload = parsed.is_a?(Hash) ? parsed : nil
  rescue StandardError
    nil
  end

  def self.guard(name, on_error: :open, what: 'this call', io: $stdin)
    payload = payload(io)
    if payload.nil?
      why = 'the tool payload did not parse as JSON'
      on_error == :closed ? fail_closed!(name, why) : fail_open!(name, why, what)
    end
    yield payload
    pass!
  rescue StandardError, LoadError => e
    why = "crashed (#{e.class}: #{e.message})"
    record('crash', name, why)
    on_error == :closed ? refuse(name, why) : note(name, "#{why}, so #{what} went unchecked")
  end

  def self.pass!
    exit ALLOW
  end

  def self.allow!(guard = nil, reason = nil)
    decide!('allow', guard, reason) if guard
    exit ALLOW
  end

  def self.ask!(guard, reason, input: nil)
    record('ask', guard, reason)
    decide!('ask', guard, reason, input)
  end

  def self.block!(guard_or_message, message = nil)
    record('block', message ? guard_or_message : File.basename($PROGRAM_NAME, '.rb'), message || guard_or_message)
    refuse(guard_or_message, message)
  end

  def self.warn!(guard, text, event: nil)
    record('warn', guard, text)
    note(guard, text, event)
  end

  def self.fail_open!(guard, why, what = 'this call')
    text = "#{why}, so #{what} went unchecked"
    record('fail_open', guard, text)
    note(guard, text)
  end

  def self.fail_closed!(guard, why)
    block!(guard, why)
  end

  def self.command(payload)
    tool_input(payload)['command'].to_s
  end

  def self.cwd(payload)
    dir = payload['cwd'].to_s
    dir.empty? ? Dir.pwd : dir
  end

  def self.unattended?
    return ENV['AX_ATTENDED'] == '0' if ENV.key?('AX_ATTENDED')

    job = ENV['CLAUDE_JOB_DIR'].to_s
    return false if job.empty?

    Array(JSON.parse(File.read(File.join(job, 'state.json')))['respawnFlags']).include?('--disallowed-tools')
  rescue StandardError
    false
  end

  def self.sep(text)
    text.start_with?("\n") ? '' : ' '
  end
  private_class_method :sep

  # Stderr is what the model reads back as a system reminder, so the message is
  # the whole point of blocking — never block silently.
  def self.refuse(guard_or_message, message)
    if message
      warn "BLOCKED by #{guard_or_message} hook:#{sep(message)}#{message}\n#{REPORT_A_BUG}"
    else
      warn "#{guard_or_message}\n#{REPORT_A_BUG}"
    end
    exit BLOCK
  end
  private_class_method :refuse

  def self.note(guard, text, event = nil)
    line = "#{guard}:#{sep(text)}#{text}"
    out = { systemMessage: line }
    out[:hookSpecificOutput] = { hookEventName: event, additionalContext: line } if event
    puts JSON.generate(out)
    exit ALLOW
  end
  private_class_method :note

  def self.record(decision, guard, reason)
    seen = seen_payload
    row = { at: Time.now.utc.iso8601, guard: guard.to_s.tr('-', '_'), decision: decision, session: seen['session_id'],
            tool: seen['tool_name'], event: seen['hook_event_name'], reason: reason }
    digest = input_digest(seen)
    row[:input] = digest if digest
    SessionLedger.append(ENV['HOOK_LEDGER_DIR'] || File.join(Dir.home, '.cache', 'hook-ledger'), row, file: 'decisions.jsonl')
  rescue StandardError
    nil
  end
  private_class_method :record

  # A hook that parsed stdin itself never told us the payload; load_common keeps a copy in $stdin.
  def self.seen_payload
    return @payload if @payload
    return {} unless $stdin.respond_to?(:string)

    parsed = JSON.parse($stdin.string)
    parsed.is_a?(Hash) ? parsed : {}
  rescue StandardError
    {}
  end
  private_class_method :seen_payload

  def self.decide!(decision, guard, reason, input = nil)
    puts JSON.generate(hookSpecificOutput: {
      hookEventName: 'PreToolUse', permissionDecision: decision,
      permissionDecisionReason: "#{guard}: #{reason}", updatedInput: input
    }.compact)
    exit ALLOW
  end
  private_class_method :decide!

  # Never the input itself: it can hold a secret, and the ledger only needs to tell two calls apart.
  def self.input_digest(payload)
    input = payload['tool_input']
    Digest::SHA256.hexdigest(JSON.generate(input))[0, 12] unless input.nil? || input == {}
  end

  def self.tool_input(payload)
    value = payload['tool_input']
    value.is_a?(Hash) ? value : {}
  end

  def self.before_after(tool_name, input, path)
    old_full = File.exist?(path) ? File.read(path, encoding: 'UTF-8', invalid: :replace, undef: :replace) : ''

    case tool_name
    when 'Write'
      [old_full, input['content'].to_s]
    when 'Edit'
      [old_full, apply_edit(old_full, input)]
    when 'MultiEdit'
      edits = input['edits']
      [old_full, (edits.is_a?(Array) ? edits : []).reduce(old_full) { |text, edit| apply_edit(text, edit) }]
    else
      [old_full, old_full]
    end
  end

  def self.apply_edit(text, edit)
    from = edit['old_string'].to_s
    to = edit['new_string'].to_s
    edit['replace_all'] ? text.gsub(from) { to } : text.sub(from) { to }
  end
  private_class_method :apply_edit
end
