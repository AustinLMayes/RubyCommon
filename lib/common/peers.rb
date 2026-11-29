# frozen_string_literal: true

require 'json'
require 'socket'

# Writes into a live Claude Code session's inbox socket, the one SendMessage uses.
# https://code.claude.com/docs/en/cross-session-messaging
module Peers
  class << self
    def dir(env = ENV) = env['CLAUDE_SESSIONS_DIR'] || File.join(Dir.home, '.claude', 'sessions')

    def list(env = ENV)
      Dir.glob(File.join(dir(env), '*.json')).filter_map do |path|
        row = JSON.parse(File.read(path))
        row if alive?(row['pid']) && File.socket?(row['messagingSocketPath'].to_s)
      rescue JSON::ParserError, SystemCallError
        nil
      end
    end

    def find(who, env = ENV)
      who = who.to_s
      list(env).find { |row| [row['sessionId'], row['jobId'], row['name']].include?(who) }
    end

    # Arrives as plain text with no sender on it, so a caller that wants a reply names itself in the text.
    def message(who, text, env = ENV)
      peer = find(who, env)
      return false unless peer

      UNIXSocket.open(peer['messagingSocketPath']) do |sock|
        sock.write("#{JSON.generate(type: 'user', message: { role: 'user', content: text.to_s })}\n")
      end
      true
    rescue SystemCallError, IOError
      false
    end

    private

    def alive?(pid)
      Process.kill(0, Integer(pid))
      true
    rescue Errno::EPERM
      true
    rescue StandardError
      false
    end
  end
end
