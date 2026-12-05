# frozen_string_literal: true

require "fileutils"
require_relative "../support/keyed_marker_store"

module Switchboard
  # Typing into an agent's pane without ever landing a key anywhere else: the gates the
  # session-name sync proved out (see SessionName's header for the rules), shared with
  # anything else that types a command into Claude. A caller `extend`s this module, so
  # every check runs through the caller's own methods: it can override a hook
  # (`deliverable_statuses`, `pause`) and tests can stub a single gate on the caller.
  # The per-pid typing lock lives in one directory for every caller, so two workers
  # never type into the same session at once.
  module PaneKeys
    extend self

    SETTLE = 0.15       # between re-captures after typing
    SETTLE_TRIES = 8    # ~1.2 s for the box to show what we typed (the spike saw ~130 ms)
    LEFTOVER_MS = 10_000 # how long the leftover notice holds (a key still clears it, like any notice)
    BOX_CHROME = 5      # `❯`, its NBSP pad, the cursor cell, and a 2-column margin against a wrap
    # Backspaces may go to a box that's mid-turn (that's usually why we back out), never to a
    # permission modal or a status we don't know.
    BACKSPACEABLE = %w[idle busy shell].freeze
    # The typing locks sit under the session-name state dir, where they have always been.
    STATE_ENV = "SWITCHBOARD_SESSION_NAME_DIR"
    STATE_DIR = "session-name"

    # The statuses a key may go to. A caller narrows or widens it.
    def deliverable_statuses = %w[idle]

    def pause(secs)
      sleep(secs)
    end

    # Someone may be keying into this pane (unknown counts).
    def hands_on?(row)
      row[:focused] != false || row[:recent_input] != false
    end

    # Nobody at the keyboard (focus, not visibility: after the sidebar's `r` the pane is in
    # view but the keyboard is on the sidebar; and no client input just now), not in a tmux
    # mode, not synchronized (tmux would copy our keys into every sibling pane), and our line
    # fits on one row of the box.
    def typeable?(pane, text)
      !hands_on?(pane) && pane[:in_mode] == false && pane[:synchronized] == false &&
        pane[:width].is_a?(Integer) && text.length + BOX_CHROME <= pane[:width]
    end

    # The recipient is still Claude's own pane: nobody at its keyboard, no tmux mode, not
    # synchronized, the same %id on its tty, and Claude holding the foreground.
    def safe_to_key?(pid, pane, tty, text)
      still_typeable?(pane, tty, text) && foreground?(pid, tty)
    end

    def still_claude?(pid, start, tty)
      ProcessIdentity.same?(pid, start) && foreground?(pid, tty)
    end

    # Backspaces may go only where nobody has touched a key since our line went in: the same %id
    # on its tty, no tmux mode, not synchronized, not focused, and no client input (keys or
    # mouse, anywhere) since `sent_at`. One rule closes every way backspaces could eat a key: a
    # key drawn late, a trailing space Box.parse can't see, focus moving in and out during the
    # checks. A key in the same second as our send counts (whole seconds; it fails closed), and
    # unreadable is no. last_input counts session activity, which outlives a client that typed and
    # detached; every session there at the send must still be. Anything else leaves our line and says so.
    def untouched?(pane, tty, sent_at, here)
      row = Tmux.panes_by_tty&.[](tty)
      !row.nil? && row[:pane] == pane && row[:in_mode] == false && row[:synchronized] == false &&
        row[:focused] == false && row[:last_input].is_a?(Integer) && row[:last_input] < sent_at &&
        here.is_a?(Array) && row[:sessions].is_a?(Array) && (here - row[:sessions]).empty?
    end

    def backspaceable?(pid)
      BACKSPACEABLE.include?(current(pid)&.[](:status))
    end

    def box_empty?(pane)
      (screen = Tmux.capture_pane(pane)) && Box.parse(screen) == :empty
    end

    def box_reads?(pane, text)
      (screen = Tmux.capture_pane(pane)) && Box.parse(screen) == [:text, text]
    end

    # The box once it shows our whole line, or something that can't be on its way to
    # it. Still empty, or a prefix, is a render in flight: keep looking (~1.2 s).
    def settled_box(pane, text)
      poll_box(pane) { |box| settled?(box, text) }
    end

    # A nil capture (a transient tmux failure) is no answer: keep looking.
    def settled?(box, text)
      return false if box.nil?

      box == [:text, text] || !(box == :empty || typed_prefix?(box, text))
    end

    # Remove only what we typed: only a box holding exactly our line gets backspaces, and
    # only a box seen empty again afterwards counts as clean — the session can be tried
    # again. Anything else is left alone and spends the session: a prefix still showing
    # after the full settle can't be told from someone's own `/re…` typed during a visit,
    # nor can the user's edits, keys that never reached the box, or backspaces that didn't
    # clear it.
    def back_out(pid, start, pane, tty, text, sent_at, here)
      result = take_back(pid, start, pane, tty, text, sent_at, here)
      warn_leftover(pane, text) if result == :failed_send
      result
    end

    # Text we couldn't take back sits in a prompt someone may be about to send — with their
    # own words appended, Enter would run `/rename <name><their text>`. doctor is too late for
    # that, so say it on the status line now, whoever is looking.
    def warn_leftover(pane, text)
      screen = Tmux.capture_pane(pane) or return
      region = Box.region_text(screen)
      # A command with an argument is known by its word and a space (any worker's `/rename x`);
      # a bare one, by the whole of it.
      needle = text.include?(" ") ? "#{text.split.first} " : text
      return unless region&.include?(needle) || typed_prefix?(Box.parse(screen), text)

      Tmux.notify_everyone("switchboard: '#{text}' is still in a Claude prompt; clear it before you send",
                           display_time: LEFTOVER_MS.to_s)
    end

    def take_back(pid, start, pane, tty, text, sent_at, here)
      box = poll_box(pane) { |b| settled?(b, text) }
      return :failed_send unless box == [:text, text]
      # Backspaces are keys too, re-read like the Enter gate: nobody has touched a key since our
      # send (untouched?: the pane unfocused, no client input since sent_at), the box (exactly
      # our line), the status (never a modal or an unknown one), the same Claude holding the
      # terminal (a ^Z leaves its frame above a shell), then untouched? again, last. Any miss
      # leaves the text (and warn_leftover says so).
      return :failed_send unless untouched?(pane, tty, sent_at, here) && box_reads?(pane, text) &&
                                 backspaceable?(pid) && still_claude?(pid, start, tty) &&
                                 untouched?(pane, tty, sent_at, here)

      Tmux.send_keys(pane, *Array.new(text.length, "BSpace"))
      poll_box(pane) { |b| b == :empty } == :empty ? :backed_out : :failed_send
    end

    # Re-capture every SETTLE until `done` holds for the parsed box (or the tries run
    # out); returns the last box seen.
    def poll_box(pane, &done)
      box = nil
      SETTLE_TRIES.times do
        pause(SETTLE)
        box = (screen = Tmux.capture_pane(pane)) && Box.parse(screen)
        break if done.call(box)
      end
      box
    end

    def typed_prefix?(box, text)
      box.is_a?(Array) && box[0] == :text && !box[1].empty? && text.start_with?(box[1])
    end

    def deliverable?(pid)
      s = current(pid)
      !s.nil? && deliverable_statuses.include?(s[:status])
    end

    # Re-read before Enter: the user may have moved into the pane or scrolled it into
    # copy mode, and tmux recycles %ids, so the tty must still name the same pane.
    def still_typeable?(pane, tty, text)
      row = Tmux.panes_by_tty&.[](tty)
      !row.nil? && row[:pane] == pane && typeable?(row, text)
    end

    # The session's file re-read now (Claude names it by pid), or nil.
    def current(pid)
      ClaudeSessions.record(ClaudeSessions.read_json(File.join(ClaudeSessions.sessions_dir, "#{pid}.json")))
    end

    # The pid's tty as ps prints it ("??" for none), or nil when ps couldn't say.
    def tty_of(pid)
      out = IO.popen(["ps", "-o", "tty=", "-p", pid.to_s], err: File::NULL, &:read).to_s
      $?.success? ? out : nil
    rescue StandardError
      nil
    end

    # Is the pid on `tty`, in that terminal's foreground process group? A suspended Claude
    # (^Z) or a program run in front of it isn't, and its last box can still be on screen.
    def foreground?(pid, tty)
      out = IO.popen(["ps", "-o", "tty=,stat=,pgid=,tpgid=", "-p", pid.to_s], err: File::NULL, &:read).to_s
      now, stat, pgid, tpgid = out.split
      # Still on OUR pane's terminal too: a Claude moved to another one (reptyr) owns that
      # terminal's foreground while its old frame still sits in the pane we'd key into. And
      # running: a Claude stopped alone (an outside SIGSTOP, a tracer) keeps its group in
      # front, but our keys would queue for whatever reads the terminal next. An allowlist of
      # run states (macOS + Linux), so one we don't know fails closed.
      $?.success? && !tty.nil? && Tmux.normalize_tty(now) == tty && stat.to_s.match?(/\A[RSDIU]/) &&
        pgid.to_s.match?(/\A\d+\z/) && pgid == tpgid
    rescue StandardError
      false
    end

    # Run the block holding this session's typing lock, or return nil without
    # running it when another worker holds it. Never waits. Locks of dead pids are
    # swept first, so the dir can't grow without bound.
    def locked(pid)
      dir = locks_dir
      FileUtils.mkdir_p(dir)
      sweep_locks(dir)
      File.open(lock_path(pid), File::RDWR | File::CREAT, 0o600) do |f|
        return nil unless f.flock(File::LOCK_EX | File::LOCK_NB)

        yield
      end
    end

    def locks_dir = File.join(KeyedMarkerStore.dir(STATE_ENV, STATE_DIR), ".locks")

    def lock_path(pid) = File.join(locks_dir, pid.to_s)

    def sweep_locks(dir = locks_dir)
      # A live pid's lock is never taken, even for a moment: its worker's non-blocking
      # flock would fail and skip its one Enter.
      Dir.children(dir).each do |f|
        drop_lock(f.to_i) if f.match?(/\A\d+\z/) && !ProcessIdentity.alive?(f.to_i)
      rescue StandardError # one bad name (a number no pid can be) never stops the sweep
        nil
      end
    end

    # Unlink `pid`'s lock only while holding it, and only once `gone` (by default: the pid
    # is dead) still holds: a recycled pid's new worker may hold the lock and be typing, and
    # a plain unlink would let a second worker create a fresh file and type beside it.
    # True when the file is gone.
    def drop_lock(pid, gone: -> { !ProcessIdentity.alive?(pid) })
      path = lock_path(pid)
      File.open(path, File::RDWR) do |f|
        return false unless f.flock(File::LOCK_EX | File::LOCK_NB) && gone.call

        File.delete(path)
      end
      true
    rescue Errno::ENOENT
      true
    rescue StandardError
      false
    end

    # Claude's prompt box, read from a `capture-pane -e` screen: the region between the
    # LAST two divider lines (the upper one carries the session name once set). Returns
    # :empty (bare `❯`, or only the dim placeholder), [:text, s] for one line of typed
    # text, :draft for anything longer, or :unrecognized when there's no box.
    module Box
      DIVIDER = /\A─{8,}(?: .+ ─+)?\z/
      PROMPT = "❯"
      NBSP = "\u00A0"
      VIM = /-- (?:INSERT|NORMAL|VISUAL)/ # vim editor mode: typed keys would run as commands

      module_function

      def parse(screen)
        lines = cells(screen)
        plain = lines.map { |l| l.map(&:first).join.rstrip }
        dividers = plain.each_index.select { |i| plain[i].match?(DIVIDER) }
        return :unrecognized if dividers.size < 2

        top, bottom = dividers.last(2)
        region = lines[(top + 1)...bottom]
        return :unrecognized if region.empty? || plain[top + 1][0] != PROMPT
        return :unrecognized if plain.drop(bottom + 1).any? { |l| l.match?(VIM) }
        # gstack-shortcut(dec-2679bd5a): a Claude dialog with a text input drawn like the main
        # prompt (unverified) would pass here; upgrade when a capture of one exists — then also
        # require the main prompt's footer below the bottom divider.
        return :draft if region.size > 1

        content = region.first.drop(1)
        content = content.drop(1) if [" ", NBSP].include?(content.first&.first) # Claude pads `❯` with an NBSP
        content.pop while content.last && content.last.first.match?(/[[:space:]]/)
        return :empty if content.empty? || content.all? { |_, dim| dim }
        return :draft if content.any? { |_, dim| dim }

        [:text, content.map(&:first).join]
      end

      # The prompt box's typed text, every row joined (a wrapped or multi-line prompt too), dim
      # placeholder cells dropped; nil when there's no box. For the leftover warning only — the
      # back-out itself still needs parse's exact one-line read.
      def region_text(screen)
        lines = cells(screen)
        plain = lines.map { |l| l.map(&:first).join.rstrip }
        dividers = plain.each_index.select { |i| plain[i].match?(DIVIDER) }
        return nil if dividers.size < 2

        top, bottom = dividers.last(2)
        lines[(top + 1)...bottom].map { |l| l.reject { |_, dim| dim }.map(&:first).join }.join.delete(PROMPT).delete(NBSP)
      end

      # Each line as [[char, dim?], …], tracking SGR state ACROSS lines: tmux carries
      # attributes over a line break (the placeholder's dim is reset at the START of
      # the next line).
      def cells(screen)
        dim = false
        lines = [[]]
        # CSI, then OSC (an OSC 8 hyperlink runs to BEL or ST), then any 2-byte escape.
        screen.to_s.scan(/\e\[[0-9;:?]*[A-Za-z]|\e\][^\a\e]*(?:\a|\e\\)?|\e.|\n|./m) do |tok|
          if tok == "\n" then lines << []
          elsif tok.start_with?("\e[") && tok.end_with?("m") then dim = sgr_dim(tok[2..-2], dim)
          elsif !tok.start_with?("\e") then lines.last << [tok, dim]
          end
        end
        lines
      end

      # The dim flag after one SGR sequence's params. 38/48/58 carry a color
      # (5;n or 2;r;g;b) whose numbers aren't attributes.
      def sgr_dim(params, dim)
        list = params.split(";", -1)
        list = [""] if list.empty?
        i = 0
        while i < list.size
          case list[i]
          when "", "0", "22" then dim = false
          when "2" then dim = true
          when "38", "48", "58" then i += list[i + 1] == "5" ? 2 : 4
          end
          i += 1
        end
        dim
      end
    end
  end
end
