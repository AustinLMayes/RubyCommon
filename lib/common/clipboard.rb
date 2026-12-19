require_relative 'paths'

module Clipboard
    extend self

    COPIERS = { %w[pbcopy] => nil, %w[wl-copy] => 'WAYLAND_DISPLAY', %w[xclip -selection clipboard] => 'DISPLAY' }.freeze
    PASTERS = { %w[pbpaste] => nil, %w[wl-paste --no-newline] => 'WAYLAND_DISPLAY', %w[xclip -selection clipboard -o] => 'DISPLAY' }.freeze

    def copy(text, env: ENV, out: $stdout)
        tool = reachable(COPIERS, env)
        return out.puts(text) unless tool

        IO.popen(tool, 'w') { |io| io << text }
    end

    def paste(env: ENV)
        tool = reachable(PASTERS, env)
        tool && IO.popen(tool, 'r', &:read)
    end

    private

    def reachable(tools, env)
        tools.each do |(bin, *args), display|
            next if display && env[display].to_s.empty?

            path = Paths.which(bin, env)
            return [path, *args] if path
        end
        nil
    end
end
