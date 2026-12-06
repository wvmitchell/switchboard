# frozen_string_literal: true

module Switchboard
  # `switchboard tank`: home's work pane as an aquarium. Every workspace is a creature
  # whose motion mirrors its sidebar dot. The home sidebar publishes a snapshot
  # (TankSnapshot) and the tank only reads it, so it never scans.
  module Tank
    USAGE = "usage: switchboard tank [--check]"

    module_function

    # The one entry point: parses everything before touching the tty, returns an exit code.
    def main(argv, stdin: $stdin, stdout: $stdout, stderr: $stderr)
      case argv
      in [] then run(stdin: stdin, stdout: stdout, stderr: stderr)
      in ["--check"] then check(stderr)
      in ["-h"] | ["--help"]
        stdout.puts(USAGE)
        0
      else
        bad = argv.find { |a| !%w[--check -h --help].include?(a) } || argv.join(" ")
        stderr.puts("switchboard tank: unknown argument '#{bad}' (#{USAGE})")
        2
      end
    end

    # Loads the code and reads the snapshot without touching the tty, tags or title: the
    # reload's preflight before it respawns a tank onto this binary.
    def check(stderr)
      reading = TankSnapshot.read
      if reading[:status] == :unreadable
        stderr.puts("tank --check: snapshot unreadable at #{Paths.home_relative(TankSnapshot.path)}")
        return 1
      end
      0
    rescue StandardError, ScriptError => e
      stderr.puts("tank --check: load failed: #{e.class}: #{e.message}")
      1
    end

    def run(stdin:, stdout:, stderr:)
      pane = ENV["TMUX_PANE"].to_s
      if pane.empty?
        stderr.puts("switchboard tank: needs a tmux pane (it runs in home's work pane, sb/home). Try: switchboard home")
        return 2
      end
      session = Tmux.session_of(pane)
      unless session == Tmux::HOME
        stderr.puts("switchboard tank: runs in home's work pane (#{Tmux::HOME}); this pane is #{pane} in #{session || "no session"}. Try: switchboard home")
        return 2
      end
      unless stdin.tty? && foreground?
        stderr.puts("switchboard tank: needs its pane's terminal in the foreground")
        return 2
      end

      Runner.new(pane: pane, bin: ENV["SWITCHBOARD_BIN"], stdin: stdin, stdout: stdout).run
    end

    # A background job with an inherited TMUX_PANE must not tag or retitle a pane.
    def foreground?
      tpgid = IO.popen(["ps", "-o", "tpgid=", "-p", Process.pid.to_s], err: File::NULL, &:read).to_s.strip.to_i
      tpgid == Process.getpgrp
    rescue SystemCallError
      false
    end
  end
end

require_relative "tank/sprites"
require_relative "tank/layout"
require_relative "tank/model"
require_relative "tank/renderer"
require_relative "tank/terminal"
require_relative "tank/runner"
