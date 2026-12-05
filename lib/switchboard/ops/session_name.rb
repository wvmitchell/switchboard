# frozen_string_literal: true

require "fileutils"
require_relative "../support/keyed_marker_store"
require_relative "../support/paths"
require_relative "pane_keys"

module Switchboard
  # After a workspace rename, give its live agent session the same name — the one the
  # resume picker and the phone's session list show (Claude names a session after the
  # workspace's FIRST name and never follows a rename). No agent exposes a rename API,
  # so a detached worker (`switchboard sync-session-name`, spawned by Rename.perform)
  # types the agent's own command into its pane, `/rename <name>` for Claude.
  #
  # Typing into someone's terminal is only safe under a narrow rule (spike notes:
  # Claude Code 2.1.310), so every step fails closed — when anything is unclear the
  # worker waits, never guesses:
  #   • between turns only (status idle/shell). Mid-turn a permission modal can open
  #     in the instant before our Enter, and Enter approves it; from idle, a modal
  #     needs a model round trip first.
  #   • Claude owns its terminal (foreground process group — not suspended, nothing in
  #     front of it), the pane isn't in a tmux mode (copy mode would eat the keys), and
  #     nobody is at its keyboard: no client has the pane focused, and no tmux client on the
  #     server had input in the last INPUT_QUIET seconds (an unparseable reply = maybe).
  #   • the prompt box is provably empty (bare `❯`, or only the dim placeholder),
  #     parsed between its divider lines — a modal's cursor draws `❯` too — and our
  #     line fits on one row of it.
  #   • Enter only if the box then reads exactly `❯ /rename <name>` and every gate
  #     still holds; otherwise back out only what we typed, or leave it (failed_send).
  # At most ONE Enter per session per worker: an attempt is retried only after a clean
  # back-out. A session whose text we couldn't remove (failed_send) or whose Enter Claude
  # never confirmed (unconfirmed) is spent, and doctor says so; only a retry you run
  # (a same-name rename, a new worker) tries it again. Latest wins: a newer rename
  # moves `dest` (leaving a bridge symlink), and a newer worker for the same workspace
  # takes its claim; either way the older worker exits.
  module SessionName
    FAST = 2        # seconds between polls at first…
    FAST_FOR = 300  # …for this long (a switch away is often what lets it land), then doubling…
    SLOW_CAP = 30   # …up to this (and how often a held worker still runs a full pass)
    CEILING = 3600  # give up (and tell doctor) after an hour
    DELIVERABLE = %w[idle shell].freeze
    # Backspaces may go to a box that's mid-turn (that's usually why we back out), never to a
    # permission modal or a status we don't know.
    BACKSPACEABLE = PaneKeys::BACKSPACEABLE
    SPENT = %i[failed_send unconfirmed].freeze # attempts that end a session's turn
    # What an hour of waiting means, from what the last pass saw: an unreadable box, or
    # a `/rename` of ours (any worker's) still sitting in it.
    CEILING_VERDICT = { unrecognized: :unrecognized, leftover: :failed_send }.freeze
    WHEN = "once Claude is between turns and nobody is at its pane" # the notices' promise, shared so they can't drift
    NAME = /\A\w[\w.-]*\z/ # what Rename hands us (Placeholder.sanitize); anything else never reaches a pane

    module_function

    # The worker loop. Returns why it stopped (for tests): :done (every live session
    # carries the name), :gone (no session twice running), :superseded, :invalid,
    # :error, or at the ceiling the verdict it left: :failed_send / :unconfirmed (a
    # session is spent) or :ceiling. A spent session is never typed into again, but the
    # worker keeps watching until the ceiling, so a late confirmation still ends as done.
    # Doctor's marker is this worker's verdict, decided by what it saw — the newest
    # worker's verdict wins.
    def work(dest, name, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, sleeper: ->(s) { pause(s) })
      return :invalid unless name.to_s.match?(NAME)
      # Renamed again before we booted: the stored name moved on.
      return :superseded if superseded?(dest, name)

      # Keyed once, by the canonical path checked to still carry our name: a rename landing
      # between the check above and here must not let this worker take the newer one's claim.
      real = Outcome.realpath(dest)
      return :superseded unless display_name(real) == name

      token = Owner.claim(real)
      run(dest, name, token, real, clock, sleeper)
    rescue StandardError
      Outcome.record_real(real, :error, name) if real && token && Owner.mine?(real, token) # never silent
      :error
    end

    def run(dest, name, token, real, clock, sleeper)
      start = clock.call
      delay = FAST
      spent = {}
      cooldown = {} # [pid, procStart] => { n: clean back-outs, skip: passes left } (see Claude.sync)
      held = [] # ttys of sessions blocked only by someone at the keyboard, from the last full pass
      last_full = nil
      empty_scans = 0
      loop do
        return :superseded if superseded?(dest, name) || !Owner.mine?(real, token)

        # While every pending session is held only by someone at the keyboard (its pane
        # focused, or input just now), one pane read (list-panes + list-clients) says whether
        # that's still so, instead of a full pass of ps and lsof per session every poll. A full pass still runs every
        # SLOW_CAP: a session can exit or start meanwhile.
        state = if held.any? && clock.call - last_full < SLOW_CAP && Claude.still_held?(held)
                  :held
                else
                  last_full = clock.call
                  Claude.sync(dest, name, spent, held, cooldown)
                end
        # Renamed again, or a newer worker took over, mid-pass (a pass can take seconds
        # per session): the verdict isn't ours to write any more.
        return :superseded if superseded?(dest, name) || !Owner.mine?(real, token)

        elapsed = clock.call - start
        case state
        when :done
          Outcome.forget(real)
          return :done
        when :none # one empty scan can be a torn read; two in a row (or one at the end) is nobody here
          if (empty_scans += 1) >= 2 || elapsed >= CEILING
            Outcome.forget(real) # nothing left to rename means nothing failed
            return :gone
          end
        else
          empty_scans = 0
        end
        # One verdict per pass from this worker's own evidence: a spent session tells
        # doctor now, even while another is still pending, and leftover text comes first.
        verdict = SPENT.find { |kind| spent.value?(kind) }
        Outcome.record_real(real, verdict, name) if verdict

        if elapsed >= CEILING
          Outcome.record_real(real, verdict || CEILING_VERDICT.fetch(state, :ceiling), name)
          return verdict || :ceiling
        end
        delay = [delay * 2, SLOW_CAP].min if elapsed >= FAST_FOR
        sleeper.call(state == :held ? FAST : delay) # a held poll is cheap, and it's what notices you leave
      end
    end

    # A newer rename gave the workspace another name (or it's gone), so this worker's
    # name is stale. The folder never moves; the name lives in Names.
    def superseded?(dest, name)
      real = Paths.real_or_self(dest)
      !File.directory?(real) || display_name(real) != name
    end

    def display_name(real) = Names.name_for(real) || File.basename(real)

    # Every wait — between polls and inside one delivery. The unit tests stub it.
    def pause(secs)
      sleep(secs)
    end

    # Claude Code's adapter. Codex is a TODO (TODOS.md): its app-server has a
    # thread/name/set RPC, a better route than typing.
    module Claude
      extend PaneKeys

      COMMAND = "/rename"
      SETTLE = PaneKeys::SETTLE
      CONFIRM_POLL = 0.25
      CONFIRM_TRIES = 40  # ~10 s for the session file to show the new name
      BACKOFF_CAP = 30    # full passes a backed-off session skips at most (~1 min at 2 s polls, longer once polls slow)
      LEFTOVER_MS = PaneKeys::LEFTOVER_MS
      BOX_CHROME = PaneKeys::BOX_CHROME

      module_function

      # A rename may go to a session running a background shell too (PaneKeys' typing gates).
      def deliverable_statuses = DELIVERABLE

      # Every wait goes through SessionName.pause, which the unit tests stub.
      def pause(secs) = SessionName.pause(secs)

      # One pass over every live session in the workspace. `spent` (owned by the worker)
      # maps [pid, procStart] => the attempt that spent it. :none when there's no session;
      # :done when every session is named or not ours to type into; a SPENT state once
      # nothing is left to try; else :unrecognized, :leftover (a /rename already sits in a
      # box), :waiting, or :held (only someone at the keyboard stands in the way; `held`
      # gets their ttys, for the worker's cheap re-checks).
      def sync(dest, name, spent = {}, held = [], cooldown = {})
        held.clear
        sessions = ClaudeSessions.sessions_in(dest) or return :waiting # couldn't tell: wait, don't quit
        live = ->(key, _) { sessions.any? { |s| key == [s[:pid], s[:proc_start]] } }
        spent.select!(&live) # exited ones say nothing now
        cooldown.select!(&live)
        return :none if sessions.empty?

        panes = Tmux.panes_by_tty
        states = sessions.map do |s|
          key = [s[:pid], s[:proc_start]]
          spent.delete(key) if spent[key] == :unconfirmed && s[:name] == name # Claude caught up late
          next spent[key] if spent.key?(key)

          # Backing off, unless it was renamed meanwhile (by hand, or Claude caught up).
          next(s[:name] == name ? :done : cool(cooldown, key)) if cooldown[key] && cooldown[key][:skip].positive?

          state = panes ? deliver(s, name, panes, dest, held) : :waiting
          spent[key] = state if SPENT.include?(state)
          state == :backed_out ? back_off(cooldown, key) : state
        end
        result = %i[unrecognized leftover waiting held].find { |st| states.include?(st) } ||
                 SPENT.find { |st| states.include?(st) } || :done
        held.clear unless result == :held # anything else pending needs a full pass
        result
      end

      # After a clean back-out (someone touched a key somewhere in the second after our line
      # landed), skip that session for 2, 4, 8… full passes, capped at BACKOFF_CAP: a burst of typing
      # elsewhere then costs one visible try, not a type-and-erase every poll. Nothing is spent.
      def back_off(cooldown, key)
        n = (cooldown[key]&.[](:n) || 0) + 1
        cooldown[key] = { n: n, skip: [2**n, BACKOFF_CAP].min }
        :waiting
      end

      def cool(cooldown, key)
        cooldown[key][:skip] -= 1
        :waiting
      end

      # Every held pane still reads focused or freshly touched: nothing to try this poll.
      def still_held?(held)
        panes = Tmux.panes_by_tty or return false
        held.all? { |tty| (row = panes[tty]) && hands_on?(row) }
      end

      # One session: :done (named), :skip (not ours to type into), :waiting, :held (its tty
      # pushed onto `held`), :unrecognized, :leftover, or a SPENT state.
      def deliver(session, name, panes, dest, held = [])
        return :done if session[:name] == name

        locked(session[:pid]) do
          next :waiting if SessionName.superseded?(dest, name)
          next :waiting unless ProcessIdentity.same?(session[:pid], session[:proc_start])

          fresh = current(session[:pid])
          next :done if fresh && fresh[:name] == name
          next :waiting unless fresh && DELIVERABLE.include?(fresh[:status])

          raw = tty_of(session[:pid]) or next :waiting
          tty = Tmux.normalize_tty(raw) or next :skip # no terminal at all
          pane = panes[tty] or next :skip # a terminal tmux doesn't own
          text = "#{COMMAND} #{name}"
          if hands_on?(pane)
            # Reading the screen sends no keys, so our own line left in the box still gets
            # reported (doctor's failed_send, not a ceiling) while someone sits at the pane. Only
            # our exact line: a /rename they're typing themselves is theirs.
            box = (screen = Tmux.capture_pane(pane[:pane])) && Box.parse(screen)
            next :leftover if box == [:text, text]

            held << tty
            next :held
          end

          next :waiting unless typeable?(pane, text) && foreground?(session[:pid], tty)

          screen = Tmux.capture_pane(pane[:pane]) or next :waiting
          box = Box.parse(screen)
          next :unrecognized if box == :unrecognized
          next :leftover if rename_line?(box)
          next :waiting unless box == :empty
          # The pass's snapshot can be seconds old in a multi-session workspace, and the checks
          # above take a moment: a turn can start meanwhile and open a permission prompt that our
          # keys would answer (a digit picks an option). So re-read like the Enter gate — pane,
          # box, then the status (after the capture: tmux can hand back the last frame while the
          # file already says `waiting`), not renamed again since the lock, the same Claude
          # holding the terminal, then the pane once more: focus is the gate most likely to move
          # (one key or a click), so it's read again after the slow ps checks.
          next :waiting unless still_typeable?(pane[:pane], tty, text) && box_empty?(pane[:pane]) &&
                               deliverable?(session[:pid]) && !SessionName.superseded?(dest, name) &&
                               still_claude?(session[:pid], session[:proc_start], tty) &&
                               still_typeable?(pane[:pane], tty, text)

          type_rename(session[:pid], session[:proc_start], pane[:pane], tty, text, name, dest)
        end || :waiting # the lock is held: another worker is typing into this session
      rescue SystemCallError
        :waiting # the lock dir is unwritable; the ceiling reports it
      end

      # Type, check, Enter — or back out. The ensure guarantees a crash between typing
      # and Enter still cleans up.
      def type_rename(pid, start, pane, tty, text, name, dest)
        settled = false
        sent_at = Time.now.to_i # whole seconds, like tmux's client_activity
        # The sessions as we send: a key in one that's killed afterwards takes its activity with it,
        # so untouched? also needs every one of these still here.
        here = Tmux.panes_by_tty&.dig(tty, :sessions)
        unless here.is_a?(Array) && Tmux.send_literal(pane, text)
          settled = true # send-keys failed: nothing was typed, so nothing to back out
          return :waiting
        end
        # Every gate is re-read: the box and status after the slower checks (a turn could start
        # and open a permission prompt that Enter would approve), that the same Claude still
        # holds the terminal (a ^Z or crash would hand Enter to a shell, and a dead Claude's
        # frame and file both outlive it), then the pane once more, after those ps checks, and nobody
        # having touched a key since the send (a key Box.parse can't see, like a trailing space, would
        # otherwise go in with our Enter).
        if settled_box(pane, text) == [:text, text] && !SessionName.superseded?(dest, name) &&
           safe_to_key?(pid, pane, tty, text) && box_reads?(pane, text) && deliverable?(pid) &&
           still_claude?(pid, start, tty) && still_typeable?(pane, tty, text) && deliverable?(pid) &&
           untouched?(pane, tty, sent_at, here)
          settled = true
          # gstack-shortcut(dec-32768b9c): if Claude fires UserPromptSubmit for this local command,
          # the hooked dot reads "thinking" until PRESENCE_TTL; upgrade when a sandbox rename shows it.
          Tmux.send_keys(pane, "Enter")
          return confirmed?(pid, name) ? :done : :unconfirmed
        end
        settled = true # before, not after: a raise once the backspaces are out must not send a second round
        back_out(pid, start, pane, tty, text, sent_at, here)
      ensure
        back_out(pid, start, pane, tty, text, sent_at, here) unless settled
      end

      # A `/rename …` (any worker's, any name) sits in the box.
      def rename_line?(box)
        box.is_a?(Array) && box[1].start_with?("#{COMMAND} ")
      end

      def confirmed?(pid, name)
        CONFIRM_TRIES.times do
          return true if current(pid)&.dig(:name) == name

          SessionName.pause(CONFIRM_POLL)
        end
        false
      end
    end

    # Claude's prompt box reader (PaneKeys::Box): the name the rename code and its tests use.
    Box = PaneKeys::Box

    # What a worker couldn't do, for `doctor` — one marker per workspace (realpath
    # keyed, KeyedMarkerStore like Attention): the newest worker's verdict, cleared by a
    # success. Each is decided by evidence the worker saw, so no ranking between workers:
    #   failed_send   our /rename text is in the box (it couldn't back out, or an hour
    #                 passed with a /rename — any worker's — still sitting there)
    #   unconfirmed   pressed Enter, but the session file never showed the name
    #   unrecognized  never found a prompt box it could read (Claude's UI changed?)
    #   ceiling       an hour passed without a safe moment
    #   error         the worker crashed (never a silent exit)
    module Outcome
      FAILED_SEND = "failed_send" # the kind whose retry needs the prompt cleared first
      MESSAGES = {
        FAILED_SEND => "couldn't finish typing /rename (text may be left in the prompt)",
        "unconfirmed" => "pressed Enter on /rename but Claude never showed the new name " \
                         "(did Claude change /rename?)",
        "unrecognized" => "couldn't read Claude's prompt box (its screen layout may have changed)",
        "ceiling" => "never found a safe moment within #{CEILING / 60} minutes " \
                     "(Claude between turns, nobody at its pane, its prompt empty)",
        "error" => "the sync worker stopped on an unexpected error"
      }.freeze

      module_function

      def record(dest, kind, name)
        record_real(realpath(dest), kind, name)
      end

      # By an already-canonical path — the worker keys by the realpath it started with.
      # A gone folder is refused, so a worker outliving its workspace can't re-seed one.
      def record_real(real, kind, name)
        return unless Dir.exist?(real.to_s)

        KeyedMarkerStore.write(dir, KeyedMarkerStore.key(real), [real, kind, name].join("\t"))
      end

      def clear(dest)
        forget(realpath(dest))
      end

      # Clear by an already-canonical path, without resolving it again — Rename passes
      # the pre-move realpath, which the bridge symlink now resolves to the NEW dir.
      def forget(real)
        KeyedMarkerStore.delete(dir, KeyedMarkerStore.key(real))
      end

      # [{ path:, kind:, name: }, …] for workspaces that still exist. Read-only: doctor
      # calls it, and one whose folder is gone is a leftover prune clears.
      def all
        KeyedMarkerStore.entries(dir).map { |_, c, _| c }.select { |c| Dir.exist?(c.split("\t").first.to_s) }.map do |c|
          path, kind, name = c.split("\t", 3)
          { path: path, kind: kind.to_s, name: name.to_s }
        end.sort_by { |o| o[:path] }
      end

      def dir
        KeyedMarkerStore.dir("SWITCHBOARD_SESSION_NAME_DIR", "session-name")
      end

      def realpath(path) = Paths.real_or_self(path)
    end

    # One worker per workspace: each claims `dest` at start, and an older worker that no
    # longer holds the claim exits — so retrying a rename (doctor's advice) replaces the
    # running worker instead of stacking another hour-long one beside it. Claims are never
    # deleted by their owner (a check-then-delete would race a newer claim); a claim whose
    # pid is dead is swept by the next claim instead.
    module Owner
      module_function

      def claim(dest)
        sweep
        token = "#{Process.pid}-#{rand(2**32)}"
        KeyedMarkerStore.write(dir, KeyedMarkerStore.key(Outcome.realpath(dest)), token) && token
      end

      # Fails open on a missing or unreadable claim (another workspace's sweep can race a
      # fresh one away): superseded? still ends a stale worker, and the per-session lock
      # keeps two from typing at once. Only a DIFFERENT live claim retires us.
      def mine?(dest, token)
        return true unless token

        File.read(file(dest)) == token
      rescue StandardError
        true
      end

      def sweep
        Dir.glob(File.join(dir, "*")).each do |f|
          pid = File.read(f)[/\A\d+/]
          File.delete(f) if pid && !ProcessIdentity.alive?(pid.to_i)
        rescue StandardError
          nil
        end
      end

      def file(dest)
        File.join(dir, KeyedMarkerStore.key(Outcome.realpath(dest)))
      end

      def dir
        File.join(Outcome.dir, ".workers")
      end
    end
  end
end
