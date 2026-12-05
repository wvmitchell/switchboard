# frozen_string_literal: true

require_relative "../pane_keys"

module Switchboard
  module Restart
    # Types `/restart` into one stale Claude session and confirms it from the sessions file.
    # The rename sync's rules hold (PaneKeys: idle only, Claude in the foreground, nobody at
    # the pane, an empty box, every gate re-read before Enter, a clean back-out or a spent
    # session), plus one of its own: typing `/` opens Claude's command autocomplete, and
    # Enter runs whatever row is highlighted. So Enter goes only when the highlighted row is
    # exactly `/restart` (it ranks the exact match first, verified on 2.1.336 with a full
    # skill and plugin set); anything else backs out.
    module Claude
      extend PaneKeys

      COMMAND = "/restart"
      AUTOCOMPLETE_ROW = /\A {1,4}❯ (\S+)/ # the highlighted row, indented under the transcript

      module_function

      # `/restart` refuses while a background shell or agent runs, so idle only.
      def deliverable_statuses = %w[idle]

      def pause(secs) = Restart.pause(secs)

      # One attempt at `entry`. Returns :confirmed (its version moved), :lost (its process
      # ended after our Enter), :unconfirmed (Enter, no new version), :failed_send (our text
      # is stuck in its prompt), :gone (it ended before we typed), :rc (Remote Control came
      # on), :held (someone is at its pane) or :waiting (no safe moment now). `on_send` runs
      # right before Enter, so the caller can count the attempt even if we crash after.
      def restart(entry, on_send: nil)
        pid = entry.pid
        start = entry.proc_start
        return :waiting if Worker.stopping? # --stop: no new keys

        locked(pid) do
          next :gone if ProcessIdentity.identity(pid, start) == :different
          next :waiting unless ProcessIdentity.same?(pid, start)

          fresh = current(pid) or next :waiting # mid re-exec, or a torn read
          next :confirmed if moved?(fresh, entry) # someone restarted it already
          next :rc unless fresh[:bridge_id].to_s.empty?
          next :waiting unless deliverable_statuses.include?(fresh[:status])

          raw = tty_of(pid) or next :waiting
          tty = Tmux.normalize_tty(raw) or next :gone
          panes = Tmux.panes_by_tty or next :waiting
          pane = panes[tty] or next :waiting
          next :held if hands_on?(pane)
          next :waiting unless typeable?(pane, COMMAND) && foreground?(pid, tty)
          next :waiting unless box_empty?(pane[:pane])
          # Re-read like the Enter gate: the pane, the status (after the capture), the same
          # Claude in front, then the pane again, after the slow ps checks.
          next :waiting unless still_typeable?(pane[:pane], tty, COMMAND) && box_empty?(pane[:pane]) &&
                               deliverable?(pid) && still_claude?(pid, start, tty) &&
                               still_typeable?(pane[:pane], tty, COMMAND)

          type_restart(entry, pane[:pane], tty, fresh, on_send)
        end || :waiting # another worker (a rename) is typing into this session
      rescue SystemCallError
        :waiting
      end

      def type_restart(entry, pane, tty, fresh, on_send)
        pid = entry.pid
        start = entry.proc_start
        settled = false
        sent_at = Time.now.to_i
        here = Tmux.panes_by_tty&.dig(tty, :sessions)
        unless here.is_a?(Array) && Tmux.send_literal(pane, COMMAND)
          settled = true
          return :waiting
        end
        if settled_box(pane, COMMAND) == [:text, COMMAND] && highlighted?(pane) &&
           safe_to_key?(pid, pane, tty, COMMAND) && box_reads?(pane, COMMAND) && deliverable?(pid) &&
           current(pid)&.[](:bridge_id).to_s.empty? && still_claude?(pid, start, tty) &&
           still_typeable?(pane, tty, COMMAND) && deliverable?(pid) && untouched?(pane, tty, sent_at, here) &&
           !Worker.stopping? # a --stop that landed while we typed takes our text back out
          settled = true
          on_send&.call
          return confirm(entry, fresh) if Tmux.send_keys(pane, "Enter")

          # Enter never went: our text is still in the box, so take it back like any other miss.
          return back_out(pid, start, pane, tty, COMMAND, sent_at, here) == :backed_out ? :waiting : :failed_send
        end
        settled = true
        back_out(pid, start, pane, tty, COMMAND, sent_at, here) == :backed_out ? :waiting : :failed_send
      ensure
        back_out(pid, start, pane, tty, COMMAND, sent_at, here) unless settled
      end

      # The autocomplete's highlighted row reads exactly our command.
      def highlighted?(pane)
        (screen = Tmux.capture_pane(pane)) && highlighted(screen) == COMMAND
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

      # The same process reports a newer version than it ran when planned.
      def moved?(fresh, entry)
        v = Restart.parse_version(fresh[:version])
        !v.nil? && v > entry.running
      end

      # The re-exec keeps the pid and procStart; the file reads the new version within
      # seconds (2 s in the spike). A missing file mid re-exec is waiting, not gone.
      def confirm(entry, _fresh)
        stop = Process.clock_gettime(Process::CLOCK_MONOTONIC) + Restart.setting("CONFIRM", 30)
        loop do
          return :lost if ProcessIdentity.identity(entry.pid, entry.proc_start) == :different

          now = current(entry.pid)
          return :confirmed if now && now[:pid] == entry.pid && moved?(now, entry)
          return :unconfirmed if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= stop

          pause(0.5)
        end
      end
    end
  end
end
