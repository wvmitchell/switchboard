# frozen_string_literal: true

require_relative "../pane_keys"

module Switchboard
  module Restart
    # Types a command into one Claude session's prompt (`/restart`, or `/remote-control` for
    # the Remote Control layer) and, for `/restart`, confirms it from the sessions file. The
    # rename sync's rules hold (PaneKeys: idle only, Claude in the foreground, nobody at the
    # pane, an empty box, every gate re-read before Enter, a clean back-out or a spent
    # session), plus one of its own: typing `/` opens Claude's command autocomplete, and
    # Enter runs whatever row is highlighted. So Enter goes only when the highlighted row is
    # exactly the command (it ranks the exact match first, verified with a full skill and
    # plugin set); anything else backs out.
    module Claude
      extend PaneKeys

      COMMAND = "/restart"
      AUTOCOMPLETE_ROW = /\A {1,4}❯ (\S+)/ # the highlighted row, indented under the transcript
      REFUSAL = "Can't restart while Remote Control" # detail only: the facts decide

      module_function

      # `/restart` refuses while a background shell or agent runs, so idle only.
      def deliverable_statuses = %w[idle]

      def pause(secs) = Restart.pause(secs)

      # One `/restart` attempt at `entry`. Returns :confirmed (it reached its target), :lost
      # (its process ended after our Enter), :unconfirmed (Enter, no new version), :refused
      # (`rc: true` only: Remote Control still on and the version unmoved), :failed_send (our
      # text is stuck in its prompt), :gone (it ended before we typed), :rc (Remote Control is
      # on and `rc` wasn't allowed), :held (someone is at its pane) or :waiting (no safe
      # moment now). `on_send` runs right before Enter, so the caller can count the attempt
      # even if we crash after.
      def restart(entry, on_send: nil, rc: false)
        sent = send_command(entry, COMMAND, rc: rc, on_send: on_send)
        sent == :sent ? confirm(entry, rc: rc) : sent
      end

      # Type `command` and press Enter under every gate: :sent once Enter went, else what
      # stopped it (as `restart`), or :confirmed when `/restart`'s session already reached
      # its target (someone restarted it).
      def send_command(entry, command, rc: false, on_send: nil, before_enter: nil)
        pid = entry.pid
        start = entry.proc_start
        return :waiting if Worker.stopping? # --stop: no new keys

        locked(pid) do
          next :gone if ProcessIdentity.identity(pid, start) == :different
          next :waiting unless ProcessIdentity.same?(pid, start)

          fresh = current(pid) or next :waiting # mid re-exec, or a torn read
          next :confirmed if command == COMMAND && reached?(fresh, entry)
          next :rc unless rc || fresh[:bridge_id].to_s.empty?
          next :waiting unless deliverable_statuses.include?(fresh[:status])

          raw = tty_of(pid) or next :waiting
          tty = Tmux.normalize_tty(raw) or next :gone
          panes = Tmux.panes_by_tty or next :waiting
          pane = panes[tty] or next :waiting
          next :held if hands_on?(pane)
          next :waiting unless typeable?(pane, command) && foreground?(pid, tty)
          next :waiting unless box_empty?(pane[:pane])
          # Re-read like the Enter gate: the pane, the status (after the capture), the same
          # Claude in front, then the pane again, after the slow ps checks.
          next :waiting unless still_typeable?(pane[:pane], tty, command) && box_empty?(pane[:pane]) &&
                               deliverable?(pid) && still_claude?(pid, start, tty) &&
                               still_typeable?(pane[:pane], tty, command)

          type_and_enter(entry, command, pane[:pane], tty, rc, on_send, before_enter)
        end || :waiting # another worker (a rename) is typing into this session
      rescue SystemCallError
        :waiting
      end

      # `before_enter`: one more fact the caller needs true at the last moment (RC still on before
      # we open its menu; still off before we connect it).
      def type_and_enter(entry, command, pane, tty, rc, on_send, before_enter = nil)
        pid = entry.pid
        start = entry.proc_start
        settled = false
        sent_at = Time.now.to_i
        here = Tmux.panes_by_tty&.dig(tty, :sessions)
        unless here.is_a?(Array) && Tmux.send_literal(pane, command)
          settled = true
          return :waiting
        end
        if settled_box(pane, command) == [:text, command] && highlighted?(pane, command) &&
           safe_to_key?(pid, pane, tty, command) && box_reads?(pane, command) && deliverable?(pid) &&
           (rc || current(pid)&.[](:bridge_id).to_s.empty?) && still_claude?(pid, start, tty) &&
           still_typeable?(pane, tty, command) && deliverable?(pid) && untouched?(pane, tty, sent_at, here) &&
           !Worker.stopping? && # a --stop that landed while we typed takes our text back out
           (before_enter.nil? || before_enter.call)
          settled = true
          on_send&.call
          return :sent if Tmux.send_keys(pane, "Enter")

          # Enter never went: our text is still in the box, so take it back like any other miss.
          return back_out(pid, start, pane, tty, command, sent_at, here) == :backed_out ? :waiting : :failed_send
        end
        settled = true
        back_out(pid, start, pane, tty, command, sent_at, here) == :backed_out ? :waiting : :failed_send
      ensure
        back_out(pid, start, pane, tty, command, sent_at, here) unless settled
      end

      # The autocomplete's highlighted row reads exactly the command.
      def highlighted?(pane, command = COMMAND)
        (screen = Tmux.capture_pane(pane)) && highlighted(screen) == command
      end

      # The command on the highlighted autocomplete row: the `❯` row in the block of lines
      # directly above the prompt box (no blank line between), or nil.
      def highlighted(screen)
        plain = PaneKeys::Box.cells(screen).map { |l| l.map(&:first).join.rstrip }
        dividers = plain.each_index.select { |i| plain[i].match?(PaneKeys::Box::DIVIDER) }
        return nil if dividers.size < 2

        above = plain[0...dividers[-2]].reverse.take_while { |l| !l.strip.empty? }
        rows = above.filter_map { |l| l[AUTOCOMPLETE_ROW, 1] }
        rows.size == 1 ? rows.first : nil
      end

      # The session runs its target version (or newer). A restart that lands short of it isn't
      # done, whatever moved.
      def reached?(fresh, entry)
        v = Restart.parse_version(fresh&.[](:version))
        !v.nil? && !entry.target.nil? && v >= entry.target
      end

      # The re-exec keeps the pid and procStart; the file reads the new version within
      # seconds (2 s in the spike). A missing file mid re-exec is waiting, not gone. With
      # Remote Control on, Claude refuses at once and changes nothing: its refusal line ends
      # the wait early, and the facts (RC still on, version unmoved) decide either way.
      def confirm(entry, rc: false)
        stop = Process.clock_gettime(Process::CLOCK_MONOTONIC) + Restart.setting("CONFIRM", 30)
        loop do
          return :lost if ProcessIdentity.identity(entry.pid, entry.proc_start) == :different

          now = current(entry.pid)
          return :confirmed if now && now[:pid] == entry.pid && reached?(now, entry)
          return :refused if rc && refused_on_screen?(entry, now)
          if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= stop
            return rc && now && !now[:bridge_id].to_s.empty? ? :refused : :unconfirmed
          end

          pause(0.5)
        end
      end

      def refused_on_screen?(entry, now)
        return false if now.nil? || now[:bridge_id].to_s.empty?

        screen = Tmux.capture_pane(entry.pane) or return false
        lines = screen.lines
        from = lines.rindex { |l| l.include?(COMMAND) } or return false # an older refusal above isn't this one
        lines[from..].any? { |l| l.include?(REFUSAL) }
      end
    end
  end
end
