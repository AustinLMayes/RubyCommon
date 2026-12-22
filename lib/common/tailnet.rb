# frozen_string_literal: true

require 'ipaddr'
require 'json'
require_relative 'command'

module Tailnet
  CLI = '/Applications/Tailscale.app/Contents/MacOS/Tailscale'
  RANGE = IPAddr.new('100.64.0.0/10')

  def self.address?(ip) = RANGE.include?(ip)

  def self.name
    result = Command.run(CLI, 'status', '--json', '--peers=false', timeout: 5)
    return unless result.ok?

    status = JSON.parse(result.out)
    return unless status['BackendState'] == 'Running'

    name = status.dig('Self', 'DNSName').to_s.chomp('.')
    name unless name.empty?
  rescue Command::Unavailable, JSON::ParserError
    nil
  end
end
