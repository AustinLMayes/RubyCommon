# frozen_string_literal: true

require 'minitest/autorun'
require 'fileutils'
require 'json'
require 'tmpdir'
require_relative '../lib/common/command'
require_relative '../lib/common/notify'

class NotifyTest < Minitest::Test
  NO_PROFILE = { 'AX_MACHINE_FILE' => '/nonexistent/machine.json', 'HOME' => '/nonexistent' }.freeze
  ENV_ON = { 'AX_NTFY_URL' => 'https://ntfy.sh/ax-test', 'AX_NTFY_TOKEN' => 'tk', **NO_PROFILE }.freeze
  HOST = Socket.gethostname.split('.').first
  OK = Struct.new(:ok) { def success? = ok }

  def setup
    @posts = []
    Notify.poster = ->(uri, body, headers) { @posts << [uri.to_s, body, headers] && true }
  end

  def teardown
    Notify.poster = nil
    Notify.wait = nil
    Command.runner = nil
  end

  def tailscale(state)
    status = JSON.generate('BackendState' => state, 'Self' => { 'DNSName' => 'studio.tail1.ts.net.' })
    Command.runner = ->(*, **) { Command::Result.new(status, '', OK.new(true), false) }
  end

  def test_push_posts_title_body_click_and_token_to_the_topic
    assert Notify.push('Merged: ax#1', 'Fix it', click: 'https://github.com/x/y/pull/1', tags: %w[tada], env: ENV_ON)
    uri, body, headers = @posts.first
    assert_equal 'https://ntfy.sh/ax-test', uri
    assert_equal 'Fix it', body
    assert_equal({ 'Title' => "Merged: ax#1 · #{HOST}", 'Click' => 'https://github.com/x/y/pull/1', 'Tags' => 'tada',
                   'Authorization' => 'Bearer tk' }, headers)
  end

  def test_no_topic_sends_nothing
    refute Notify.push('x', env: {})
    assert_empty @posts
  end

  def test_blank_headers_are_left_off
    Notify.push('x', env: { 'AX_NTFY_URL' => 'https://ntfy.sh/t', **NO_PROFILE })
    assert_equal({ 'Title' => "x · #{HOST}" }, @posts.first[2])
  end

def test_title_names_the_machine_its_profile_names
  Dir.mktmpdir do |dir|
    profile = File.join(dir, 'machine.json')
    File.write(profile, JSON.generate('name' => 'Austin-MBook-Pro'))
    Notify.push('ax', env: ENV_ON.merge('AX_MACHINE_FILE' => profile))
  end
  assert_equal 'ax · Austin-MBook-Pro', @posts.first[2]['Title']
end

def test_title_falls_back_to_the_short_hostname_without_a_profile
  Notify.push('ax', env: ENV_ON)
  assert_equal "ax · #{HOST}", @posts.first[2]['Title']
  refute_includes HOST, '.'
end

def test_unreadable_profile_falls_back_to_the_short_hostname
  Dir.mktmpdir do |dir|
    profile = File.join(dir, 'machine.json')
    File.write(profile, '{nope')
    assert Notify.push('ax', env: ENV_ON.merge('AX_MACHINE_FILE' => profile))
  end
  assert_equal "ax · #{HOST}", @posts.first[2]['Title']
end

def refusing(*answers)
  @waits = []
  Notify.wait = ->(seconds) { @waits << seconds }
  Notify.poster = ->(*post) { @posts << post && answers.shift }
end

  LIMITED = Notify::Failure.new(429, 42_901, 'limit reached: too many requests')
  BROKEN = Notify::Failure.new(503)
  BAD_TOKEN = Notify::Failure.new(401, 40_101, 'unauthorized')

  def why_not(**options)
    said = []
    delivered = Notify.push('x', env: ENV_ON, **options) { |failure| said << failure.to_s }
    [delivered, said]
  end

  def test_a_push_that_fails_says_why_once
    refusing(BAD_TOKEN)
    assert_equal [false, ['HTTP 401, 40101: unauthorized']], why_not
    refusing(LIMITED, LIMITED)
    assert_equal [false, ['HTTP 429, 42901: limit reached: too many requests']], why_not
  end

  def test_a_push_that_gets_through_says_nothing
    refusing(LIMITED, true)
    assert_equal [true, []], why_not
  end

  def test_a_429_waits_for_the_limit_to_refill_and_anything_else_waits_5_seconds
    { LIMITED => [30], BROKEN => [5], BAD_TOKEN => [] }.each do |failure, waits|
      refusing(failure, true)
      Notify.push('x', env: ENV_ON)
      assert_equal waits, @waits, failure.to_s
    end
  end

  def test_a_caller_with_its_own_retry_gets_a_429_back_at_once
    refusing(LIMITED, true)
    assert_equal [false, ['HTTP 429, 42901: limit reached: too many requests']], why_not(retry_limited: false)
    assert_equal [1, []], [@posts.size, @waits]

    refusing(BROKEN, true)
    assert_equal [true, []], why_not(retry_limited: false)
  end

  def logged
    Dir.mktmpdir do |home|
      env = ENV_ON.merge('HOME' => home, 'AX_NTFY_TOKEN' => 'tk_hidden')
      FileUtils.mkdir_p(File.dirname(Notify.log_path(env)))
      yield env
      File.exist?(Notify.log_path(env)) ? File.readlines(Notify.log_path(env), chomp: true) : []
    end
  end

  def test_every_429_is_logged_with_its_time_whoever_retries_it
    lines = logged do |env|
      refusing(LIMITED, true)
      assert Notify.push('a secret title', click: 'https://github.com/x/y/pull/1', env: env)
      refusing(LIMITED, LIMITED)
      Notify.push('x', env: env)
      refusing(LIMITED)
      Notify.push('x', retry_limited: false, env: env)
    end
    assert_equal 4, lines.size, lines.inspect
    assert_match(/\A\[\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\] ntfy: HTTP 429, 42901: limit reached: too many requests \(.+, pid #{Process.pid}\)\z/, lines.first)
    ['ax-test', 'tk_hidden', 'github.com', 'secret title'].each { |kept_out| refute_includes lines.join, kept_out }
  end

  def test_the_log_is_the_ax_daemons_own
    logs = RUBY_PLATFORM.include?('darwin') ? 'Library/Logs' : '.local/state/ax'
    assert_equal "/h/#{logs}/claude_cron.log", Notify.log_path('HOME' => '/h')
  end

  def logged_sender(*argv)
    real = ARGV.dup
    ARGV.replace(argv)
    lines = logged do |env|
      refusing(LIMITED, true)
      Notify.push('x', env: env)
    end
    lines.first[/\((.*), pid \d+\)\z/, 1]
  ensure
    ARGV.replace(real)
  end

  def test_the_logged_sender_is_the_program_and_its_verb_and_never_a_value
    program = File.basename($PROGRAM_NAME)
    assert_equal "#{program} notify send", logged_sender('notify', 'send', '--body', 'secret words')
    assert_equal "#{program} notify", logged_sender('notify', 'https://secret.example/x')
    assert_equal "#{program} office stream", logged_sender('office', 'stream', 'run', 'secretword')
    assert_equal program, logged_sender('pr_store.json')
  end

  def test_an_address_that_does_not_parse_says_so_without_printing_it
    why = nil
    env = ENV_ON.merge('AX_NTFY_URL' => 'https://ntfy.invalid/my topic')
    delivered = Notify.push('x', env: env) { |failure| why = failure.to_s }
    assert_equal [false, 'no answer (URI::InvalidURIError)', []], [delivered, why, @posts]
  end

  def test_only_a_429_is_logged
    lines = logged do |env|
      refusing(BROKEN, BAD_TOKEN, true)
      Notify.push('x', env: env)
      Notify.push('x', env: env)
    end
    assert_empty lines
  end

  def test_a_log_that_cannot_be_written_does_not_cost_the_push
    refusing(LIMITED, true)
    assert Notify.push('x', env: ENV_ON)
  end

def test_a_refused_push_goes_again_once
  refusing(false, true)
  assert Notify.push('x', env: ENV_ON)
  assert_equal 2, @posts.size
end

def test_a_push_refused_twice_is_dropped
  refusing(false, false, true)
  refute Notify.push('x', env: ENV_ON)
  assert_equal 2, @posts.size
end

def test_no_topic_never_retries
  refusing(false, true)
  refute Notify.push('x', env: {})
  assert_empty @posts
end

  def test_a_level_sets_the_priority_and_a_normal_push_sends_none
    { time_sensitive: '4', critical: '5', normal: nil }.each do |level, priority|
      Notify.push('x', level: level, env: ENV_ON)
      assert_equal [level, priority], [level, @posts.last[2]['Priority']]
    end
  end

  def test_actions_go_as_one_line_of_ascii_json
    approve = { action: 'http', label: "Approve\n“now”", url: 'http://mac:4599/a', headers: { 'X-Token' => 't' }, clear: true }
    open = { action: 'view', label: 'Open', url: 'http://mac:4599/now' }
    Notify.push('x', actions: [approve, open], env: ENV_ON)
    sent = @posts.first[2]['Actions']
    assert_equal JSON.parse(JSON.generate([approve, open])), JSON.parse(sent)
    assert sent.ascii_only? && sent.lines.one?, sent
  end

  def ntfy_answering(*replies, topic: 't', token: nil, **options, &why)
    Notify.poster = nil
    Notify.wait = ->(_seconds) {}
    server = TCPServer.new('127.0.0.1', 0)
    heard = []
    listener = Thread.new { replies.each { |reply| answer(server.accept, heard, *reply) } }
    env = NO_PROFILE.merge('AX_NTFY_URL' => "http://127.0.0.1:#{server.addr[1]}/#{topic}", 'AX_NTFY_TOKEN' => token)
    [Notify.push('x', 'hi', **options, env: env, &why), heard]
  ensure
    listener&.kill
    server&.close
  end

  def answer(client, heard, code, said = '')
    heard << client.gets("\r\n\r\n")
    client.read(heard.last[/^content-length: (\d+)/i, 1].to_i)
    client.write("HTTP/1.1 #{code} x\r\nContent-Length: #{said.bytesize}\r\nConnection: close\r\n\r\n#{said}")
  ensure
    client.close
  end

  def reason_for(code, said, **options)
    why = nil
    ntfy_answering([code, said], [code, said], **options) { |failure| why = failure.to_s }
    why
  end

  def test_the_reason_is_the_http_code_and_ntfys_own_words
    said = JSON.generate(code: 42_901, http: 429, error: 'limit reached: too many requests', link: 'https://ntfy.sh/docs/publish/#limitations')
    assert_equal 'HTTP 429, 42901: limit reached: too many requests', reason_for(429, said)
  end

  def test_an_answer_that_is_not_ntfys_gives_the_code_alone
    ['<html>Bad gateway</html>', '"down"', ''].each { |said| assert_equal 'HTTP 502', reason_for(502, said), said }
  end

  def test_the_reason_never_carries_the_topic_the_token_or_a_link
    said = JSON.generate(code: 40_018, error: "bad topic s3cret-topic for tk_hidden at https://mac.tail1.ts.net/now\nand ntfy://s3cret-topic")
    reason = reason_for(400, said, topic: 's3cret-topic', token: 'tk_hidden')
    assert_equal 'HTTP 400, 40018: bad topic [hidden] for [hidden] at [link] and [link]', reason
  end

  def test_ntfys_words_come_out_as_one_printable_line_of_200_characters_at_most
    said = JSON.generate(code: 40_000, error: "a\e[2Jb\u202Ec\u2028d\u009Be\a f")
    assert_equal 'HTTP 400, 40000: a [2Jb c d e f', reason_for(400, said)
    assert_equal "HTTP 400, #{'x' * 200}", reason_for(400, JSON.generate(code: 'forty', error: 'x' * 300))
  end

  def test_a_bad_byte_in_ntfys_words_keeps_the_code
    said = %({"code":42901,"error":"limit \xFF reached"}).b
    assert_equal "HTTP 429, 42901: limit \uFFFD reached", reason_for(429, said)
  end

  def test_only_a_2xx_is_delivered_and_only_a_429_or_5xx_is_tried_again
    { [200] => [true, 1], [301, 200] => [false, 1], [400, 200] => [false, 1], [401, 200] => [false, 1], [403, 200] => [false, 1],
      [202] => [true, 1], [429, 200] => [true, 2], [500, 200] => [true, 2], [503, 200] => [true, 2], [503, 403] => [false, 2], [503, 503] => [false, 2] }.each do |codes, expected|
      delivered, heard = ntfy_answering(*codes)
      assert_equal expected, [delivered, heard.size], codes.inspect
    end
  end

  def test_a_dead_network_is_tried_again_once_and_never_raises
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    server.close
    waits = 0
    why = nil
    Notify.poster = nil
    Notify.wait = ->(_seconds) { waits += 1 }
    assert_equal false, Notify.push('x', env: NO_PROFILE.merge('AX_NTFY_URL' => "http://127.0.0.1:#{port}/t")) { |failure| why = failure.to_s }
    assert_equal [1, 'no answer (Errno::ECONNREFUSED)'], [waits, why]
  end

  def test_the_priority_and_actions_reach_ntfy
    _, heard = ntfy_answering(200, level: :critical, actions: [{ action: 'view', label: 'Open', url: 'http://mac/' }])
    assert_match(/^priority: 5\r$/i, heard.first)
    assert_match(/^actions: \[\{"action":"view".*\}\]\r$/i, heard.first)
  end

  def test_console_link_is_the_given_url_without_asking_tailscale
    Command.runner = ->(*, **) { flunk 'asked tailscale for a name it had' }
    assert_equal 'http://mac:4599/now', Notify.console('/now', env: { 'AX_CONSOLE_URL' => 'http://mac:4599/' })
  end

  def test_console_link_uses_the_magicdns_name_while_tailscale_runs
    tailscale('Running')
    assert_equal 'http://studio.tail1.ts.net:4599/now', Notify.console('/now', env: {})
  end

  def test_console_link_without_a_tailnet_name_falls_back_to_the_tailnet_address_then_loopback
    tailscale('Stopped')
    real = Socket.method(:ip_address_list)
    { %w[127.0.0.1 192.168.1.5 100.64.0.7] => '100.64.0.7', %w[127.0.0.1 192.168.1.5] => '127.0.0.1' }.each do |ips, host|
      Socket.define_singleton_method(:ip_address_list) { ips.map { |ip| Addrinfo.ip(ip) } }
      assert_equal "http://#{host}:4599/task/x", Notify.console('/task/x', env: {})
    end
  ensure
    Socket.define_singleton_method(:ip_address_list, real)
  end
end
