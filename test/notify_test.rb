# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../lib/common/notify'

class NotifyTest < Minitest::Test
  ENV_ON = { 'AX_NTFY_URL' => 'https://ntfy.sh/ax-test', 'AX_NTFY_TOKEN' => 'tk' }.freeze

  def setup
    @posts = []
    Notify.poster = ->(uri, body, headers) { @posts << [uri.to_s, body, headers] && true }
  end

  def teardown
    Notify.poster = nil
  end

  def test_push_posts_title_body_click_and_token_to_the_topic
    assert Notify.push('Merged: ax#1', 'Fix it', click: 'https://github.com/x/y/pull/1', tags: %w[tada], env: ENV_ON)
    uri, body, headers = @posts.first
    assert_equal 'https://ntfy.sh/ax-test', uri
    assert_equal 'Fix it', body
    assert_equal({ 'Title' => 'Merged: ax#1', 'Click' => 'https://github.com/x/y/pull/1', 'Tags' => 'tada',
                   'Authorization' => 'Bearer tk' }, headers)
  end

  def test_no_topic_sends_nothing
    refute Notify.push('x', env: {})
    assert_empty @posts
  end

  def test_blank_headers_are_left_off
    Notify.push('x', env: { 'AX_NTFY_URL' => 'https://ntfy.sh/t' })
    assert_equal({ 'Title' => 'x' }, @posts.first[2])
  end

  def test_console_link_is_the_given_url_or_this_machines_address
    assert_equal 'http://mac:4599/now', Notify.console('/now', env: { 'AX_CONSOLE_URL' => 'http://mac:4599/' })
    assert_match %r{\Ahttp://[\d.]+:4599/task/x\z}, Notify.console('/task/x', env: {})
  end
end
