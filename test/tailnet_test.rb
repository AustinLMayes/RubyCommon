# frozen_string_literal: true

require 'minitest/autorun'
require 'json'
require_relative '../lib/common/tailnet'

class TailnetTest < Minitest::Test
  OK = Struct.new(:ok) { def success? = ok }

  def teardown
    Command.runner = nil
  end

  def status(state, name)
    JSON.generate('BackendState' => state, 'Self' => { 'DNSName' => name })
  end

  def answer(out, ok: true)
    calls = []
    Command.runner = lambda do |argv, **opts|
      calls << [argv, opts]
      Command::Result.new(out, '', OK.new(ok), false)
    end
    calls
  end

  def test_name_is_this_machines_magicdns_name_without_the_trailing_dot
    calls = answer(status('Running', 'studio.tail1.ts.net.'))
    assert_equal 'studio.tail1.ts.net', Tailnet.name
    assert_equal [Tailnet::CLI, 'status', '--json', '--peers=false'], calls.first[0]
    assert_equal 5, calls.first[1][:timeout]
  end

  def test_no_name_unless_tailscale_is_running
    answer(status('Stopped', 'studio.tail1.ts.net.'))
    assert_nil Tailnet.name
  end

  def test_no_name_when_the_cli_fails_is_missing_or_prints_garbage
    answer(status('Running', 'studio.tail1.ts.net.'), ok: false)
    assert_nil Tailnet.name
    answer('not json')
    assert_nil Tailnet.name
    answer(status('Running', ''))
    assert_nil Tailnet.name
    Command.runner = ->(*, **) { raise Command::Unavailable, 'no tailscale' }
    assert_nil Tailnet.name
  end

  def test_address_is_in_the_cgnat_range
    assert Tailnet.address?('100.118.251.113')
    refute Tailnet.address?('192.168.1.20')
  end
end
