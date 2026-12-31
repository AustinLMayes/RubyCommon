# frozen_string_literal: true

require 'json'
require 'net/http'
require 'socket'
require 'uri'
require_relative 'tailnet'

module Notify
  PRIORITIES = { normal: nil, time_sensitive: '4', critical: '5' }.freeze
  LIMIT_REFILL = 30

  Failure = Struct.new(:http, :code, :error) do
    def limited? = http == 429

    def retryable? = http.nil? || http >= 500 || limited?

    def to_s
      return "no answer (#{error})" unless http

      ["HTTP #{http}", [code, error].compact.join(': ')].reject(&:empty?).join(', ')
    end
  end

  class << self
    attr_writer :poster, :wait

    def configured?(env = ENV) = !topic(env).empty?

    def push(title, body = '', click: nil, tags: nil, level: :normal, actions: [], retry_limited: true, env: ENV)
      return false unless configured?(env)

      headers = { 'Title' => "#{title} · #{machine(env)}", 'Click' => click, 'Tags' => Array(tags).join(','),
                  'Priority' => PRIORITIES.fetch(level), 'Actions' => buttons(actions) }.reject { |_, v| v.to_s.empty? }
      headers['Authorization'] = "Bearer #{env['AX_NTFY_TOKEN']}" unless env['AX_NTFY_TOKEN'].to_s.empty?
      uri = URI(topic(env))
      answer = attempt(uri, body.to_s, headers, env)
      if again?(answer, retry_limited)
        wait.call(answer.is_a?(Failure) && answer.limited? ? LIMIT_REFILL : 5)
        answer = attempt(uri, body.to_s, headers, env)
      end
      return !!answer unless answer.is_a?(Failure)

      yield answer if block_given?
      false
    rescue URI::InvalidURIError => e
      yield Failure.new(nil, nil, e.class.name) if block_given?
      false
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

    def reachable_address = Socket.ip_address_list.select(&:ipv4?).map(&:ip_address).find { |ip| Tailnet.address?(ip) } || '127.0.0.1'

    def log_path(env = ENV)
      File.join(env['HOME'] || Dir.home, RUBY_PLATFORM.include?('darwin') ? 'Library/Logs' : '.local/state/ax', 'claude_cron.log')
    end

    private

    # The ax machine profile; ax's Ax::MachineFile resolves the same path.
    def profile(env)
      json_hash(File.read(env['AX_MACHINE_FILE'] || File.join(env['HOME'] || Dir.home, '.config/ax/machine.json')))
    rescue StandardError
      {}
    end

    def json_hash(text)
      parsed = JSON.parse(text)
      parsed.is_a?(Hash) ? parsed : {}
    rescue JSON::ParserError
      {}
    end

    def topic(env) = env['AX_NTFY_URL'].to_s.strip

    def poster = @poster || method(:post)

    def wait = @wait || ->(seconds) { sleep seconds }

    def attempt(uri, body, headers, env)
      answer = poster.call(uri, body, headers)
      log_limited(answer, env) if answer.is_a?(Failure) && answer.limited?
      answer
    end

    def again?(answer, retry_limited)
      return !answer unless answer.is_a?(Failure)

      answer.retryable? && (retry_limited || !answer.limited?)
    end

    def log_limited(failure, env)
      sender = [File.basename($PROGRAM_NAME), *ARGV.take_while { |word| word.match?(/\A[a-z][a-z-]*\z/) }.first(2)].join(' ')
      File.write(log_path(env), "[#{Time.now.strftime('%Y-%m-%d %H:%M:%S')}] ntfy: #{failure} (#{sender}, pid #{Process.pid})\n", mode: 'a')
    rescue SystemCallError
      nil
    end

    def post(uri, body, headers)
      Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: 5, read_timeout: 5) do |http|
        answer = http.post(uri.request_uri, body.b, headers)
        answer.is_a?(Net::HTTPSuccess) || failure(answer, [File.basename(uri.path), headers['Authorization'].to_s.delete_prefix('Bearer ')])
      end
    rescue StandardError => e
      Failure.new(nil, nil, e.class.name)
    end

    def failure(answer, secrets)
      said = json_hash(answer.body.to_s)
      Failure.new(answer.code.to_i, (said['code'] if said['code'].is_a?(Integer)), said['error'] && scrub(said['error'].to_s, secrets))
    end

    def scrub(text, secrets)
      unlinked = text.scrub.gsub(%r{\S+://\S+}, '[link]')
      whole = secrets.reject(&:empty?).map { |secret| /(?<![\w-])#{Regexp.escape(secret)}(?![\w-])/ }
      whole.reduce(unlinked) { |said, secret| said.gsub(secret, '[hidden]') }.gsub(/[\s\p{Cc}\p{Cf}\p{Zl}\p{Zp}]+/, ' ')[0, 200]
    end

    def buttons(actions) = actions.empty? ? nil : JSON.generate(actions, ascii_only: true)
  end
end
