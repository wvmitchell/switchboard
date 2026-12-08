# frozen_string_literal: true

require_relative "model"
require_relative "renderer"
require_relative "terminal"

module Switchboard
  module Tank
    # The tank process: reads the snapshot, steps the model, draws, and sleeps when
    # nobody is looking. It never exits on its own error: it logs once and freezes into
    # a still frame that Enter can still leave. Exit codes are the launcher's contract:
    # 0 (signal, or tmux gone: the pane closes and home regrows a tank), HANDOFF (Enter:
    # the launcher execs a login shell).
    class Runner
      FPS = Model::FPS
      VIS_POLL = 2       # seconds between visibility checks while drawing
      HIDDEN_POLL = 1    # seconds between snapshot stats while hidden
      BACKSTOP = 10      # a hidden tank checks visibility this often even with no writes
      IDLE_AFTER = 600   # no creature change this long drops the frame rate
      IDLE_STEPS = 4     # ...to 2 fps, stepping the model 4 times per drawn frame
      HINT_SECS = 3
      HANDOFF = 75

      def initialize(pane:, bin:, stdin: $stdin, stdout: $stdout)
        @pane = pane
        @bin = bin
        @in = stdin
        @out = stdout
        @model = Model.new(scale: ENV["SWITCHBOARD_TANK_SCALE"])
        @renderer = Renderer.new
        @paste = Sidebar::PasteFrame.new
        @wake_r, @wake_w = IO.pipe
        @stop = false
        @resized = true
        @visible = true
        @mtime = nil
        @digest = nil
        @last_change = clock
        @last_vis = clock
        @hint_until = 0
        @hint = nil
      end

      def run
        trap_signals
        Terminal.enter(@in, @out)
        Tmux.tag_tank(@pane, pid: Process.pid, bin: @bin)
        @boot = Tmux.pane_option(@pane, "@sb_tank_boot")
        live
      rescue StandardError, SystemStackError, NoMemoryError => e
        still(e)
      ensure
        Terminal.restore(@in, @out)
      end

      private

      def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      def trap_signals
        %w[TERM HUP].each { |s| Signal.trap(s) { @stop = true; wake } }
        %w[INT QUIT].each { |s| Signal.trap(s, "IGNORE") }
        Signal.trap("WINCH") { @resized = true; wake }
      end

      def wake
        @wake_w.write_nonblock(".", exception: false)
      end

      def live
        loop do
          return 0 if @stop

          if @visible
            apply_resize
            poll_snapshot
            steps = idle? ? IDLE_STEPS : 1
            steps.times { @model.step(now: Time.now.to_f) }
            @model.animate(now: Time.now.to_f, night: Renderer.night?(hour), steps: steps)
            draw
            timeout = steps.to_f / FPS
            if clock - @last_vis >= VIS_POLL
              shown = Tmux.pane_shown?(@pane)
              return 0 if shown.nil? # the tmux server is gone
              @last_vis = clock
              @visible = shown
              @waterline = waterline_text if @model.layout.h < Layout::CREATURE_MIN_ROWS
            end
          else
            timeout = HIDDEN_POLL
            changed = snapshot_mtime != @mtime
            if changed || clock - @last_vis >= BACKSTOP
              shown = Tmux.pane_shown?(@pane)
              return 0 if shown.nil?
              @last_vis = clock
              if shown
                @visible = true
                @resized = true
              end
            end
          end
          code = read_input(timeout)
          return code if code
        end
      end

      # Quiet for a while and nothing working or waiting: drop the frame rate.
      def idle? = clock - @last_change >= IDLE_AFTER && !@model.busy?(Time.now.to_f)

      def snapshot_mtime
        File.mtime(TankSnapshot.path)
      rescue StandardError
        nil
      end

      def poll_snapshot
        mtime = snapshot_mtime
        return if mtime && mtime == @mtime

        @mtime = mtime
        reading = TankSnapshot.read
        @model.apply(reading, now: Time.now.to_f)
        digest = [reading[:status], reading[:fish], reading[:selected]].hash
        @last_change = clock if digest != @digest
        @digest = digest
      end

      def draw(banner: false)
        apply_resize
        hint = clock < @hint_until ? @hint : nil
        @out.write(@renderer.frame(@model, hour: hour, now: Time.now.to_f, banner: banner, hint: hint, waterline: @waterline))
        @out.flush
      end

      # Squeezed under `e`'s editor, the tank says how to get back; the vi tip only when
      # the editor is vi-like.
      def waterline_text
        return nil unless @model.layout.h < Layout::CREATURE_MIN_ROWS && Editor.live_editor_pane

        Editor.quit_hint
      rescue StandardError
        nil
      end

      # Before any reading too: creatures placed at the default size would all start in
      # its top rows.
      def apply_resize
        return unless @resized

        @resized = false
        rows, cols = @out.winsize rescue [24, 80]
        @model.resize(cols, rows)
        @waterline = waterline_text
        @renderer.reset
        @out.write("\e[2J")
      end

      def hour
        forced = ENV["SWITCHBOARD_TANK_HOUR"].to_s
        forced.match?(/\A\d{1,2}\z/) && forced.to_i.between?(0, 23) ? forced.to_i : Time.now.hour
      end

      # nil to keep going, or an exit code.
      def read_input(timeout)
        ready = IO.select([@in, @wake_r], nil, nil, timeout)
        unless ready
          @paste.expire
          return nil
        end
        @wake_r.read_nonblock(64, exception: false) if ready.first.include?(@wake_r)
        return nil unless ready.first.include?(@in)

        bytes = @in.read_nonblock(256, exception: false)
        return 0 if bytes.nil? # our pane closed
        return nil if bytes == :wait_readable

        @paste.feed(bytes, full: bytes.bytesize == 256).each do |item|
          next unless item.is_a?(String) # a paste is never keys

          return handoff if item.include?("\r")

          show_hint(Renderer::HINT)
        end
        nil
      end

      def show_hint(text)
        @hint = text
        @hint_until = clock + HINT_SECS
      end

      # Enter: hand the pane to a shell, unless a reload is about to respawn this tank.
      def handoff
        if Tmux.pane_option(@pane, "@sb_tank_respawn")
          show_hint("restarting…")
          return nil
        end
        Tmux.untag_tank(@pane)
        Terminal.restore(@in, @out)
        Terminal.flush_input(@in)
        HANDOFF
      end

      FALLBACK = ["switchboard tank paused after an error.", "  switchboard doctor          says why",
                  "  switchboard reload-sidebars restarts it", "  ↵                           a shell here"].freeze

      # Touches nothing that drew the failed frame (the model, the renderer); once per resize.
      def plain_fallback
        @resized = false
        @out.write("\e[0m\e[2J\e[H#{FALLBACK.join("\r\n")}\r\n")
        @out.flush
      rescue StandardError
        nil
      end

      # After an error: one log line, a still frame that says so, and only Enter or a
      # signal from here on. The next reload or respawn starts fresh.
      def still(error)
        TankLog.write(:error, code: "TANK_ERROR", pane: @pane, boot: @boot, state: "still frame",
                          cause: "#{error.class}: #{error.message}", detail: Array(error.backtrace).first(10))
        Tmux.set_pane_option(@pane, "@sb_tank_still", 1)
        @resized = true
        loop do
          return 0 if @stop

          begin
            draw(banner: true) if @resized
          rescue StandardError, SystemStackError, NoMemoryError
            plain_fallback # the drawing itself is what broke: say what to do in plain text
          end
          ready = IO.select([@in, @wake_r], nil, nil, 1)
          next unless ready

          @wake_r.read_nonblock(64, exception: false) if ready.first.include?(@wake_r)
          next unless ready.first.include?(@in)

          bytes = @in.read_nonblock(256, exception: false)
          return 0 if bytes.nil?
          next if bytes == :wait_readable

          @paste.feed(bytes, full: bytes.bytesize == 256).each do |item|
            if item.is_a?(String) && item.include?("\r")
              code = handoff
              return code if code
            end
          end
        end
      rescue StandardError, SystemStackError, NoMemoryError
        0
      end
    end
  end
end
