# frozen_string_literal: true

require 'json'
require 'net/http'
require 'socket'
require 'uri'
require_relative 'tailnet'

module Notify
  PRIORITIES = { normal: nil, time_sensitive: '4', critical: '5' }.freeze

  class << self
    attr_writer :poster, :wait

    def configured?(env = ENV) = !topic(env).empty?

    def push(title, body = '', click: nil, tags: nil, level: :normal, actions: [], env: ENV)
      return false unless configured?(env)

      headers = { 'Title' => "#{title} · #{machine(env)}", 'Click' => click, 'Tags' => Array(tags).join(','),
                  'Priority' => PRIORITIES.fetch(level), 'Actions' => buttons(actions) }.reject { |_, v| v.to_s.empty? }
      headers['Authorization'] = "Bearer #{env['AX_NTFY_TOKEN']}" unless env['AX_NTFY_TOKEN'].to_s.empty?
      uri = URI(topic(env))
      answer = poster.call(uri, body.to_s, headers)
      unless answer
        wait.call
        answer = poster.call(uri, body.to_s, headers)
      end
      answer ? answer != :refused : false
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
        outcome(http.post(uri.request_uri, body.b, headers).code.to_i)
      end
    rescue StandardError
      false
    end

    # Only a dead network, a 5xx or ntfy.sh's rate limit is worth retrying, any other 4xx would fail the same way every time.
    def outcome(code)
      return true if code.between?(200, 299)

      code >= 500 || code == 429 ? false : :refused
    end

    def buttons(actions) = actions.empty? ? nil : JSON.generate(actions, ascii_only: true)
  end
end
