# frozen_string_literal: true

module Switchboard
  module Restart
    # Claude refuses `/restart` while Remote Control (RC) is connected, so a session with RC on
    # gets it turned off, restarted, and turned back on: `/remote-control` opens a menu on a
    # connected session (Disconnect / Show QR code / Continue), and connects at once on a
    # disconnected one. Verified on 2.1.335-2.1.337. `/restart` is always tried first: if
    # Claude ever lets it keep RC, this layer never runs and can be deleted whole.
    #
    # Each visit picks its step from facts (RC on or off, the version reached or not), never
    # from a stored step, so a crashed worker's successor carries on: Pending records only
    # what the facts can't show (that we turned RC off, and when). Only one session is ever
    # RC-off at a time, and a session someone else disconnected is never reconnected.
    module RemoteControl
      COMMAND = "/remote-control"

      module_function

      def setting(name, default) = Restart.setting("RC_#{name}", default)

      # One visit to an RC session (or one we turned RC off in). Returns :confirmed (restarted
      # and RC back where it was), a restart result (:lost, :failed_send, :held, :waiting,
      # :gone, :unconfirmed with RC still on), or an RC outcome: :menu_unrecognized,
      # :restart_ceiling or :restart_unconfirmed (RC back on, the restart didn't happen),
      # :rc_left_off, or :rc_reconnect_failed (still retried).
      def visit(entry, on_send: nil, now: Time.now.to_i)
        fresh = Claude.current(entry.pid) or return :waiting
        pending = Pending.read(entry.key)
        rc = !fresh[:bridge_id].to_s.empty?
        # RC was on when we began but went off before our Disconnect: the owner's call. Ours to
        # undo is only what we pressed.
        if !rc && pending&.[]("had_rc") && !Pending.ours?(pending)
          Pending.write(entry, "had_rc" => false)
          pending = Pending.read(entry.key)
        end
        if Claude.reached?(fresh, entry)
          return done(entry) if rc || !Pending.ours?(pending)

          return rc_on(entry, pending, now)
        end
        return off_and_restart(entry, pending, now, on_send) if !rc && Pending.ours?(pending)

        unless rc # RC is off, and not by us: a plain restart, and nothing of ours left to undo
          result = Claude.restart(entry, on_send: on_send)
          Pending.delete(entry.key) if result == :confirmed
          return result
        end
        return disconnect_pending(entry, pending, now) if pending&.[]("disconnect_sent")

        rc_off_step(entry, fresh, now, on_send)
      end

      # We pressed Disconnect but RC is still on. For a minute the press stays ours (a slow
      # disconnect that lands then is still ours to undo). After that a menu still up means our
      # Enter never landed: close it. One more try, then an Outcome (RC was never off).
      def disconnect_pending(entry, pending, now)
        return :waiting if now - pending["disconnect_at"].to_i < setting("MENU_WAIT", 60)

        screen = entry.pane && Tmux.capture_pane(entry.pane)
        Menu.key(entry, "Escape") if screen && Menu.closable?(screen)
        tries = pending["disconnect_tries"].to_i + 1
        if tries > 1
          Pending.delete(entry.key)
          return :menu_unrecognized
        end
        Pending.write(entry, "disconnect_sent" => false, "disconnect_tries" => tries)
        :waiting
      end

      # RC on, version behind: wait out a remote user, try `/restart` (it may keep RC one day),
      # then turn RC off.
      def rc_off_step(entry, fresh, now, on_send)
        return :waiting unless quiet?(fresh, now)

        unless Pending.read(entry.key)&.[]("refused")
          typed = false
          result = Claude.restart(entry, on_send: -> { typed = true }, rc: true)
          on_send&.call if typed && result != :refused # a refusal is no try at the update
          # Accepted with RC on (a Claude that allows it) but RC didn't survive: it was on, so
          # it goes back on, as if we had turned it off ourselves.
          if %i[confirmed unconfirmed].include?(result) && !rc_on?(entry)
            Pending.write(entry, "had_rc" => true, "disconnect_sent" => true, "rc_off_at" => now)
            return result == :confirmed ? rc_on(entry, restarted(entry), now) : :waiting
          end
          return result unless result == :refused

          Pending.write(entry, "refused" => true) # facts: RC still on, version unmoved
          return :waiting
        end
        rc_off(entry, now)
      end

      # A phone conversation updates the status every turn: leave a session used remotely in
      # the last few minutes alone.
      def quiet?(fresh, now)
        at = fresh[:status_at]
        at.is_a?(Numeric) && now - (at / 1000) >= setting("QUIET", 300)
      end

      # RC is off by our hand: restart, then RC back on. However the restart ends, RC goes back
      # on before the session is reported: two restarts that don't confirm, or half an hour with
      # no quiet moment.
      def off_and_restart(entry, pending, now, on_send)
        off_at = pending["rc_off_at"]
        unless off_at # RC went off after our confirm window: its clock starts now
          Pending.write(entry, "rc_off_at" => now)
          off_at = now
        end
        return back_on(entry, now, :restart_ceiling) if now - off_at.to_i >= setting("RESTART_CEILING", 1800)
        return back_on(entry, now, :restart_unconfirmed) if pending["restart_tries"].to_i >= 2

        talk = same_talk?(entry, pending) # restart only the conversation whose RC we turned off
        return :rc_left_off if talk == false
        return :waiting if talk.nil?

        result = Claude.restart(entry, on_send: on_send)
        return rc_on(entry, restarted(entry), now) if result == :confirmed
        return result unless result == :unconfirmed

        Pending.write(entry, "restart_tries" => pending["restart_tries"].to_i + 1)
        :waiting # the next visit tries once more, then turns RC back on
      end

      # RC back on first; only then is the restart's failure reported.
      def back_on(entry, now, outcome)
        result = rc_on(entry, Pending.read(entry.key), now)
        result == :confirmed ? outcome : result
      end

      # Type `/remote-control` and take the menu to Disconnect. Pending is written (and read
      # back) before the first key, and `disconnect_sent` before the Enter on Disconnect, so a
      # successor knows whether RC went off by our hand.
      def rc_off(entry, now)
        sid = Claude.current(entry.pid)&.[](:session_id)
        return :waiting unless sid.is_a?(String) && !sid.empty? # no id, no way to bring RC back: leave it
        return :waiting unless Pending.write(entry, "had_rc" => true, "disconnect_sent" => false, "session_id" => sid)

        sent = Claude.send_command(entry, COMMAND, rc: true, before_enter: -> { rc_on?(entry) })
        unless sent == :sent
          Pending.write(entry, "had_rc" => false) unless rc_on?(entry) # gone before Enter: the owner's
          return sent
        end
        Menu.disconnect(entry, now)
      end

      # Turn RC back on (only where we turned it off). Someone else reconnecting it is done too.
      def rc_on(entry, pending, now)
        return done(entry) if rc_on?(entry)

        age = now - (pending&.[]("rc_off_at") || now).to_i
        return :rc_left_off if age >= setting("LEFT_OFF", 14_400)

        talk = same_talk?(entry, pending)
        return :rc_left_off if talk == false # another conversation now: never its RC
        return :waiting if talk.nil? # the session can't be read right now

        sent = Claude.send_command(entry, COMMAND, rc: true,
                                   before_enter: -> { !rc_on?(entry) && same_talk?(entry, pending) })
        return done(entry) if sent == :sent && poll { rc_on?(entry) }
        return sent if %i[lost gone failed_send held waiting].include?(sent) # someone at the pane isn't a failure

        age >= setting("RECONNECT", 900) ? :rc_reconnect_failed : :waiting
      end

      def done(entry)
        Pending.delete(entry.key)
        :confirmed
      end

      def rc_on?(entry) = !Claude.current(entry.pid)&.[](:bridge_id).to_s.empty?

      # Still the conversation whose RC we turned off (an in-process `/resume` into another one
      # must not get it): true, false, or nil while the session can't be read.
      def same_talk?(entry, pending)
        was = pending&.[]("session_id").to_s
        now = Claude.current(entry.pid)&.[](:session_id).to_s
        return nil if now.empty?

        !was.empty? && now == was
      end

      # Our restart confirmed: an empty conversation comes back under a new id, so the id RC
      # goes back to is the one it has now.
      def restarted(entry)
        sid = Claude.current(entry.pid)&.[](:session_id)
        Pending.write(entry, "session_id" => sid) if sid.is_a?(String) && !sid.empty?
        Pending.read(entry.key)
      end

      # RC is off by our hand in this session right now.
      def rc_off?(entry) = Pending.ours?(Pending.read(entry.key))

      # Wait for `cond` for up to RC_CONFIRM seconds.
      def poll(secs = setting("CONFIRM", 15))
        stop = Process.clock_gettime(Process::CLOCK_MONOTONIC) + secs
        loop do
          return true if yield
          return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= stop

          Claude.pause(0.5)
        end
      end

      # At a worker's start: close any RC menu a crashed run left open, under the menu gates,
      # so the next visit sees the prompt again.
      def take_over
        Pending.all.each do |row|
          next if ProcessIdentity.identity(row["pid"], row["proc_start"]) == :different

          entry = Pending.entry(row)
          screen = entry.pane && Tmux.capture_pane(entry.pane)
          Menu.key(entry, "Escape") if screen && Menu.closable?(screen)
        rescue StandardError
          next
        end
      end

      # A session left RC-off by our hand in a run that died: live, RC off, and no worker on its
      # own tmux server. Doctor and --status name each one.
      def orphans
        Pending.all.select do |row|
          Pending.ours?(row) && ProcessIdentity.identity(row["pid"], row["proc_start"]) != :different &&
            Claude.current(row["pid"])&.[](:bridge_id).to_s.empty? &&
            Worker.running(row["socket"] || Requests.socket).nil?
        end
      end

      def orphan_line(row)
        "[rc-off-interrupted] #{row['label']} (pane #{row['pane']}) — Remote Control is off after an interrupted restart; " \
          "run `switchboard restart-stale` or type /remote-control there"
      end

      # What we keep about an RC session mid-cycle, keyed like its Outcome (pid-procStart). Never
      # its bridge id or URL.
      module Pending
        module_function

        def dir = File.join(Restart.dir, ".pending")

        def read(key)
          data = JSON.parse(File.read(File.join(dir, key)))
          data.is_a?(Hash) ? data : nil
        rescue StandardError
          nil
        end

        # Merge `fields` into the row, and read it back: a write we can't confirm is no write.
        def write(entry, fields)
          row = (read(entry.key) || base(entry)).merge(fields)
          KeyedMarkerStore.write!(dir, entry.key, JSON.generate(row)).nil? && read(entry.key) == row
        end

        def base(entry)
          { "pid" => entry.pid, "proc_start" => entry.proc_start, "real" => entry.real, "label" => entry.label,
            "session_id" => entry.session_id, "pane" => entry.pane, "running" => entry.running&.to_s,
            "target" => entry.target&.to_s, "socket" => Requests.socket }
        end

        # RC is off by our hand: we pressed Disconnect (only then do we ever turn it back on).
        def ours?(row) = row.is_a?(Hash) && row["had_rc"] == true && row["disconnect_sent"] == true

        def rc_off?(key) = ours?(read(key))

        def delete(key) = KeyedMarkerStore.delete(dir, key)

        def all
          KeyedMarkerStore.entries(dir).filter_map do |_, content, _|
            data = JSON.parse(content)
            data.is_a?(Hash) && data["pid"].is_a?(Integer) && data["proc_start"].is_a?(String) ? data : nil
          rescue StandardError
            nil
          end
        end

        def entry(row)
          Entry.new(pid: row["pid"], proc_start: row["proc_start"], session_id: row["session_id"], real: row["real"],
                    label: row["label"], pane: row["pane"], running: Restart.parse_version(row["running"]),
                    target: Restart.parse_version(row["target"]), rc: true)
        end
      end

      # The RC menu, read from a `capture-pane -e` screen. Keys go only to a menu that is the
      # bottommost block on screen (an old one in the scrollback above a live dialog never
      # counts) and lists exactly the three known options, its footer directly below them.
      module Menu
        HEADING = "Remote Control"
        FOOTER = "esc to close" # any case: 2.1.341 lowercased it
        OPTIONS = ["Disconnect this session", "Show QR code", "Continue"].freeze
        DISCONNECT = 0
        ROW = /\A {2}(?:❯ | {2})(\S.*)\z/ # `  ❯ Continue` or `    Disconnect this session`
        CROP_LINES = 12 # how far below the heading a capture with no menu shape may look

        module_function

        # The bottommost block when it has the menu's shape: the heading, then the exact options
        # with one cursor, then (blanks aside) the footer line as the last thing on screen.
        # { heading:, footer:, cursor:, known: } or nil. `known`: the footer is the one we know.
        def shape(lines)
          footer = lines.rindex { |l| !l.strip.empty? } or return nil
          heading = lines[0...footer].rindex { |l| l.strip == HEADING } or return nil
          body = lines[(heading + 1)...footer]
          first = body.index { |l| l.match?(ROW) } or return nil
          return nil unless body[first..].all? { |l| l.strip.empty? || l.match?(ROW) }

          rows = body[first..].grep(ROW)
          cursors = rows.each_index.select { |i| rows[i].lstrip.start_with?("❯ ") }
          return nil unless rows.map { |l| l.match(ROW)[1].split(/\s{2,}/).first } == OPTIONS && cursors.size == 1

          { heading: heading, footer: footer, cursor: cursors.first, known: lines[footer].downcase.include?(FOOTER) }
        end

        # The known menu: what every key but Esc needs.
        def present?(screen) = shape(plain(screen))&.[](:known) == true

        # The menu's shape under a footer we don't know that still reads as a key-hint line:
        # enough to close it with Esc, never to pick an option.
        def closable?(screen)
          lines = plain(screen)
          found = shape(lines) or return false
          found[:known] || lines[found[:footer]].match?(/\besc\b/i)
        end

        # { options:, cursor: } or :unrecognized.
        def parse(screen)
          found = shape(plain(screen))
          found&.[](:known) ? { options: OPTIONS, cursor: found[:cursor] } : :unrecognized
        end

        def plain(screen) = PaneKeys::Box.cells(screen).map { |l| l.map(&:first).join.rstrip }

        # What a failed parse keeps, links and session ids cut: the bottommost menu, heading to
        # footer; with no menu shape, the bottommost heading down to its last row naming a known
        # option, within a few lines (never a dialog or conversation under it); else nothing.
        def crop(screen)
          lines = plain(screen)
          if (found = shape(lines))
            from, to = found.values_at(:heading, :footer)
          else
            from = lines.rindex { |l| l.strip == HEADING } or return nil
            last = lines[from, CROP_LINES + 1].rindex { |l| (m = l.match(ROW)) && OPTIONS.include?(m[1].split(/\s{2,}/).first) }
            return nil unless last

            to = from + last
          end
          lines[from..to].join("\n").gsub(%r{https?://\S+}, "<redacted>").gsub(/session_\w+/, "<redacted>")
        end

        # After our Enter on `/remote-control`: wait for the menu, move to Disconnect, press it.
        def disconnect(entry, now)
          screen = await(entry) or return late(entry)
          menu = parse(screen)
          return unrecognized(entry, screen) if menu == :unrecognized

          (OPTIONS.size - 1).times do
            break if menu[:cursor] == DISCONNECT
            return unrecognized(entry, screen) unless key(entry, "Up")

            was = menu[:cursor] # Claude redraws a beat after the key
            RemoteControl.poll(RemoteControl.setting("MENU_REDRAW", 2)) do
              (m = parse(screen = Tmux.capture_pane(entry.pane).to_s)).is_a?(Hash) && m[:cursor] != was
            end
            menu = parse(screen)
            return unrecognized(entry, screen) unless menu.is_a?(Hash) && menu[:cursor] == was - 1
          end
          return unrecognized(entry, screen) unless menu[:cursor] == DISCONNECT
          return unrecognized(entry, screen) unless Pending.write(entry, "disconnect_sent" => true, "disconnect_at" => now)
          unless key(entry, "Enter", disconnect: true) # the cursor re-read on the final capture
            Pending.write(entry, "disconnect_sent" => false)
            key(entry, "Escape")
            return :waiting
          end

          if RemoteControl.poll(RemoteControl.setting("OFF_CONFIRM", 10)) { !RemoteControl.rc_on?(entry) }
            Pending.write(entry, "rc_off_at" => now)
          end
          :waiting # the restart is the next visit's
        end

        # No menu in time. One that opens late would block the prompt: Escape it if it's up by
        # now, else keep the row so the next worker's take_over closes it. RC was never touched.
        def late(entry)
          screen = Tmux.capture_pane(entry.pane)
          capture(entry, screen) if screen
          if screen && closable?(screen) && key(entry, "Escape")
            Pending.delete(entry.key)
          else
            Pending.write(entry, "had_rc" => false, "menu_late" => true)
          end
          :menu_unrecognized
        end

        # The menu on screen, with the session waiting on it (a menu sets `waiting`), or nil.
        def await(entry)
          screen = nil
          ok = RemoteControl.poll(RemoteControl.setting("MENU_APPEAR", 10)) do
            (screen = Tmux.capture_pane(entry.pane)) && present?(screen) &&
              Claude.current(entry.pid)&.[](:status) == ClaudeSessions::WAITING_STATUS
          end
          ok ? screen : nil
        end

        # No Disconnect was pressed: close the menu if `key` allows Esc (never a back-out inside
        # a menu), keep the screen for the next fixture, and drop Pending (RC was never touched).
        def unrecognized(entry, screen, escape: true)
          key(entry, "Escape") if escape
          capture(entry, screen) if screen
          Pending.delete(entry.key)
          :menu_unrecognized
        end

        # Keep the screen for the next fixture; the path waits for this attempt's Outcome.
        def capture(entry, screen)
          text = crop(screen) or return nil
          path = File.join(Restart.dir, ".unrecognized", "#{entry.key}.txt")
          MarkerBlock.atomic_write(path, text, mode: 0o600, follow: false)
          captures[entry.key] = path
        rescue StandardError
          nil
        end

        def captures = (@captures ||= {})

        # The capture this attempt wrote, once: an Outcome never names an older one.
        def take_capture(key) = captures.delete(key)

        # One key into the menu: the same Claude in front, the session waiting on it, nobody at
        # the pane, no tmux mode or synchronized panes, and the menu still the bottommost block
        # (for the Enter on Disconnect: still exactly the known menu, its cursor on Disconnect).
        # Esc alone also goes to the menu's shape under a footer we don't know (`closable?`).
        def key(entry, name, disconnect: false)
          return false if Worker.stopping? && name != "Escape"

          raw = Claude.tty_of(entry.pid) or return false
          tty = Tmux.normalize_tty(raw) or return false
          row = Tmux.panes_by_tty&.[](tty)
          return false unless row && row[:pane] == entry.pane && !Claude.hands_on?(row) &&
                              row[:in_mode] == false && row[:synchronized] == false
          return false unless Claude.current(entry.pid)&.[](:status) == ClaudeSessions::WAITING_STATUS &&
                              Claude.still_claude?(entry.pid, entry.proc_start, tty)
          return false unless (screen = Tmux.capture_pane(entry.pane))
          return false unless name == "Escape" ? closable?(screen) : present?(screen)
          return false if disconnect && parse(screen).then { |m| !m.is_a?(Hash) || m[:cursor] != DISCONNECT }

          Tmux.send_keys(entry.pane, name)
        end
      end
    end
  end
end
