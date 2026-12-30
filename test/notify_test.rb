# frozen_string_literal: true

require 'minitest/autorun'
require 'json'
require 'tmpdir'
require_relative '../lib/common/command'
require_relative '../lib/common/notify'

class NotifyTest < Minitest::Test
  NO_PROFILE = { 'AX_MACHINE_FILE' => '/nonexistent/machine.json' }.freeze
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
  Notify.wait = -> {}
  Notify.poster = ->(*post) { @posts << post && answers.shift }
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

  def ntfy_answering(*codes, **options)
    Notify.poster = nil
    Notify.wait = -> {}
    server = TCPServer.new('127.0.0.1', 0)
    heard = []
    listener = Thread.new { codes.each { |code| answer(server.accept, code, heard) } }
    [Notify.push('x', 'hi', **options, env: NO_PROFILE.merge('AX_NTFY_URL' => "http://127.0.0.1:#{server.addr[1]}/t")), heard]
  ensure
    listener&.kill
    server&.close
  end

  def answer(client, code, heard)
    heard << client.gets("\r\n\r\n")
    client.read(heard.last[/^content-length: (\d+)/i, 1].to_i)
    client.write("HTTP/1.1 #{code} x\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
  ensure
    client.close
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
    Notify.poster = nil
    Notify.wait = -> { waits += 1 }
    assert_equal false, Notify.push('x', env: NO_PROFILE.merge('AX_NTFY_URL' => "http://127.0.0.1:#{port}/t"))
    assert_equal 1, waits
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
