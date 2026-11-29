# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../lib/common/peers'

class PeersTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir('peers', '/tmp')
    @sock = File.join(@dir, 'p.sock')
    @server = UNIXServer.new(@sock)
    @env = { 'CLAUDE_SESSIONS_DIR' => @dir }
    write_row('live.json', 'pid' => Process.pid, 'sessionId' => 'sess-1', 'jobId' => 'job1', 'name' => 'api-worker',
                           'messagingSocketPath' => @sock)
  end

  def teardown
    @server.close
    FileUtils.rm_rf(@dir)
  end

  def write_row(file, row) = File.write(File.join(@dir, file), JSON.generate(row))

  def test_finds_a_live_session_by_session_id_job_id_or_name
    %w[sess-1 job1 api-worker].each { |who| assert_equal 'sess-1', Peers.find(who, @env)['sessionId'] }
    assert_nil Peers.find('nobody', @env)
  end

  def test_skips_dead_pids_missing_sockets_and_garbage
    write_row('dead.json', 'pid' => 999_999_999, 'name' => 'dead', 'messagingSocketPath' => @sock)
    write_row('nosock.json', 'pid' => Process.pid, 'name' => 'nosock', 'messagingSocketPath' => File.join(@dir, 'x'))
    File.write(File.join(@dir, 'bad.json'), '{')
    assert_equal ['api-worker'], Peers.list(@env).map { |r| r['name'] }
  end

  def test_message_writes_one_user_line_to_the_socket
    reader = Thread.new { @server.accept.gets }
    assert Peers.message('api-worker', "done\nsecond line", @env)
    assert_equal({ 'type' => 'user', 'message' => { 'role' => 'user', 'content' => "done\nsecond line" } },
                 JSON.parse(reader.value))
  end

  def test_message_is_false_when_nobody_answers
    refute Peers.message('nobody', 'hi', @env)
    @server.close
    File.delete(@sock)
    File.write(@sock, '')
    refute Peers.message('api-worker', 'hi', @env)
  end
end
