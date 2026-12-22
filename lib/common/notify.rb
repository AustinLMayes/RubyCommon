# frozen_string_literal: true

require 'json'
require 'net/http'
require 'socket'
require 'uri'
require_relative 'tailnet'

module Notify
  class << self
    attr_writer :poster, :wait

    def configured?(env = ENV) = !topic(env).empty?

    def push(title, body = '', click: nil, tags: nil, env: ENV)
      return false unless configured?(env)

      headers = { 'Title' => "#{title} · #{machine(env)}", 'Click' => click, 'Tags' => Array(tags).join(',') }.reject { |_, v| v.to_s.empty? }
      headers['Authorization'] = "Bearer #{env['AX_NTFY_TOKEN']}" unless env['AX_NTFY_TOKEN'].to_s.empty?
      uri = URI(topic(env))
      return true if poster.call(uri, body.to_s, headers)

      wait.call
      poster.call(uri, body.to_s, headers)
    end

    def console(path = '/', env: ENV)
      given = env['AX_CONSOLE_URL'].to_s.strip.chomp('/')
      base = given.empty? ? "http://#{Tailnet.name || reachable_address}:#{env.fetch('AX_CONSOLE_PORT', '4599')}" : given
      "#{base}#{path}"
    end

    def machine(env = ENV)
      name = profile(env)['name'].to_s.strip
      name.empty? ? Socket.gethostname.split('.').first : name
    end

    def reachable_address
      ips = Socket.ip_address_list.select(&:ipv4?).reject(&:ipv4_loopback?).map(&:ip_address)
      ips.find { |ip| Tailnet.address?(ip) } || ips.first || '127.0.0.1'
    end

    private

    # The ax machine profile; ax's Ax::MachineFile resolves the same path.
    def profile(env)
      path = env['AX_MACHINE_FILE'] || File.join(env['HOME'] || Dir.home, '.config/ax/machine.json')
      parsed = JSON.parse(File.read(path))
      parsed.is_a?(Hash) ? parsed : {}
    rescue StandardError
      {}
    end

    def topic(env) = env['AX_NTFY_URL'].to_s.strip

    def poster = @poster || method(:post)

    def wait = @wait || -> { sleep 5 }

    def post(uri, body, headers)
      Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: 5, read_timeout: 5) do |http|
        taken?(http.post(uri.request_uri, body.b, headers).code.to_i)
      end
    rescue StandardError
      false
    end

    # Only a dead network, a 5xx or ntfy.sh's rate limit is worth retrying, any other 4xx would fail the same way every time.
    def taken?(code) = code < 500 && code != 429
  end
end
