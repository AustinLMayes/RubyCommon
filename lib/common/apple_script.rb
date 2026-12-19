require_relative 'paths'
require_relative 'user_input'

module AppleScript
    extend self

    def available?(env = ENV)
      !Paths.which('osascript', env).nil?
    end

    def run_script(script, env: ENV)
      bin = Paths.which('osascript', env)
      bin && system(bin, *script.split(/\n/).map { |line| ['-e', line] }.flatten)
    end

    def notification(title, text, sound = "Funk", env: ENV)
      return warn("#{title}: #{text}") unless available?(env)

      script = "display notification \"#{text}\" with title \"#{title}\" sound name \"#{sound}\""
      run_script(script, env: env)
    end

    def alert(title, text, buttons = ["OK"], default_button = "OK", env: ENV, input: STDIN)
      return ask(title, text, buttons, default_button, input) unless available?(env)

      script = "display dialog \"#{text}\" with title \"#{title}\" buttons {\"#{buttons.join('", "')}\"} default button \"#{default_button}\""
      run_script(script, env: env)
    end

    private

    def ask(title, text, buttons, default_button, input)
      warn "#{title}: #{text}"
      return default_button unless input.tty? && buttons.length > 1

      UserInput.ask('Choose one', buttons, input: input)
    end
end
