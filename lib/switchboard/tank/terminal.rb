# frozen_string_literal: true

require "io/console"

module Switchboard
  module Tank
    # The one place the tty's state changes. Every way out of the tank (Enter, a signal,
    # an error, a dead tmux server) goes through `restore`, which is safe to call twice.
    module Terminal
      ENTER = "\e[?1049h\e[?25l\e[?2004h\e[2J"
      RESTORE = "\e[?2004l\e[0m\e[?25h\e[?1049l"

      module_function

      def enter(io = $stdin, out = $stdout)
        io.raw! if io.tty?
        out.write(ENTER)
        out.flush
      end

      def restore(io = $stdin, out = $stdout)
        out.write(RESTORE)
        out.flush
        io.cooked! if io.tty?
      rescue StandardError
        nil
      end

      # Typeahead never reaches the shell a handoff starts.
      def flush_input(io = $stdin)
        io.iflush if io.tty?
      rescue StandardError
        nil
      end
    end
  end
end
