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

  def test_rate_limited_or_5xx_is_not_taken_but_other_4xx_is
    assert Notify.send(:taken?, 200)
    assert Notify.send(:taken?, 400)
    refute Notify.send(:taken?, 429)
    refute Notify.send(:taken?, 503)
  end

  def test_console_link_is_the_given_url_without_asking_tailscale
    Command.runner = ->(*, **) { flunk 'asked tailscale for a name it had' }
    assert_equal 'http://mac:4599/now', Notify.console('/now', env: { 'AX_CONSOLE_URL' => 'http://mac:4599/' })
  end

  def test_console_link_uses_the_magicdns_name_while_tailscale_runs
    tailscale('Running')
    assert_equal 'http://studio.tail1.ts.net:4599/now', Notify.console('/now', env: {})
  end

  def test_console_link_falls_back_to_this_machines_address_without_a_tailnet_name
    tailscale('Stopped')
    assert_match %r{\Ahttp://[\d.]+:4599/task/x\z}, Notify.console('/task/x', env: {})
  end
end
