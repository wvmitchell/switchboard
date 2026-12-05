# frozen_string_literal: true

require "securerandom"
require "timeout"

module Switchboard
  # Home's work pane as the tank: the command that launches it, restarting running tanks
  # onto new code, and what doctor says about it.
  #
  # The pane's command is one fixed POSIX launcher (an argv, so the user's shell never
  # parses it). It bumps the pane's boot counter, runs the tank, and then: 75 (Enter)
  # execs a login shell once; 0 (a signal) lets the pane close so home regrows a tank;
  # anything else logs one bounded line, untags the pane, resets the terminal and
  # execs a login shell, so a tank that can't start leaves today's home. Nothing
  # user-controlled is interpolated: bin, log and server arrive as positional arguments.
  module HomeTank
    LAUNCHER = <<~'SH'
      # sb-tank-launcher v1
      p="$TMUX_PANE"
      b=$(tmux -u show-options -p -q -v -t "$p" @sb_tank_boot 2>/dev/null)
      b=$(( ${b:-0} + 1 ))
      tmux -u set-option -p -t "$p" @sb_tank_boot "$b" 2>/dev/null
      "$1" tank
      rc=$?
      [ "$rc" -eq 75 ] && exec "${SHELL:-/bin/sh}" -l
      [ "$rc" -eq 0 ] && exit 0
      code=TANK_EXITED
      { [ "$rc" -eq 126 ] || [ "$rc" -eq 127 ]; } && code=TANK_START_FAILED
      mkdir -p "$(dirname "$2")" 2>/dev/null
      [ -f "$2" ] && [ "$(wc -c < "$2")" -gt 65536 ] && : > "$2"
      printf '%s %s pane=%s boot=%s state=shell cause=rc=%s bin=%s server=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$code" "$p" "$b" "$rc" "$1" "$3" >> "$2" 2>/dev/null
      tmux -u set-option -p -u -t "$p" @sb_tank 2>/dev/null
      tmux -u set-option -p -u -t "$p" @sb_tank_bin 2>/dev/null
      tmux -u select-pane -t "$p" -T "" 2>/dev/null
      printf '\033[?1049l\033[?25h\033[?2004l\033[0m'
      stty sane 2>/dev/null
      exec "${SHELL:-/bin/sh}" -l
    SH
    TMUX_MIN = [3, 0].freeze
    PREFLIGHT_SECS = 3
    HANDSHAKE_SECS = 0.25 # longer than the tank's input poll, so an Enter in flight lands first
    RETAG_SECS = 5

    module_function

    # The launch argv for home's work pane, or nil for a plain shell: home_tank off,
    # SWITCHBOARD_NO_TANK set, no baked binary, or a tmux too old to take an argv.
    def command(config: nil, bin: ENV["SWITCHBOARD_BIN"])
      return nil if bin.to_s.empty? || !enabled?(config) || !tmux_ok?

      ["/bin/sh", "-c", LAUNCHER, "sb-tank", bin, TankSnapshot.log_path, TankSnapshot.server_tag]
    end

    def enabled?(config = nil)
      return false unless ENV["SWITCHBOARD_NO_TANK"].to_s.empty?

      (config || Config.new).home_tank?
    rescue StandardError
      false
    end

    def tmux_ok?
      @tmux_ok = tmux_version_ok?(Tmux.query("-V")) if @tmux_ok.nil?
      @tmux_ok
    end

    def tmux_version_ok?(reply)
      major, minor = reply.to_s[/(\d+)\.(\d+)/, 0].to_s.split(".").map(&:to_i)
      major ? ([major, minor] <=> TMUX_MIN) >= 0 : false
    end

    # Every pane with a tank tag: { id:, pane_pid:, title:, tank_pid:, bin:, boot: }.
    def tagged_panes
      fmt = "#\{pane_id}\t#\{pane_pid}\t#\{pane_title}\t#\{@sb_tank}\t#\{@sb_tank_bin}\t#\{@sb_tank_boot}"
      out = Tmux.query("list-panes", "-a", "-F", fmt) or return []
      out.lines.filter_map do |l|
        id, pane_pid, title, tank, bin, boot = l.chomp.split("\t", 6)
        next if tank.to_s.empty?

        { id: id, pane_pid: pane_pid.to_i, title: title.to_s, tank_pid: tank.to_i, bin: bin.to_s, boot: boot.to_i }
      end
    end

    def live?(pane) = pane[:title] == Tmux::TANK_TITLE && pane[:tank_pid].positive? && Tmux.parent_pid(pane[:tank_pid]) == pane[:pane_pid]

    # After reload-sidebars / upgrade: restart each live tank on its OWN binary, after
    # that binary passes `tank --check`; or, with home_tank off, give the pane back as a
    # login shell. Returns counts for `describe`.
    def respawn_tanks(config: nil, preflight: method(:preflight), pause: ->(s) { sleep(s) })
      counts = { restarted: 0, reverted: 0, failed: [], late: [], hint: false }
      tanks = tagged_panes.select { |p| live?(p) }
      counts[:hint] = untagged_home_shell? if tanks.empty? && enabled?(config) && tmux_ok?
      return counts if tanks.empty?

      unless enabled?(config)
        shell = login_shell
        tanks.each do |p|
          claimed(p, pause) do
            # An explicit shell: a bare respawn-pane would rerun the pane's own command, the launcher.
            next unless Tmux.run("respawn-pane", "-k", "-t", p[:id], shell, "-l")

            Tmux.untag_tank(p[:id])
            counts[:reverted] += 1
          end
        end
        return counts
      end

      verdicts = {}
      tanks.group_by { |p| StablePath.resolve(p[:bin]) }.each do |bin, panes|
        ok, rc, line = verdicts[bin] ||= preflight.call(bin)
        unless ok
          counts[:failed] << [bin, rc, line, panes.size]
          TankLog.write(:preflight, code: rc == :timeout ? "TANK_PREFLIGHT_TIMEOUT" : "TANK_PREFLIGHT_FAILED",
                                      pane: panes.first[:id], boot: panes.first[:boot], state: "old code",
                                      cause: "rc=#{rc} bin=#{bin} #{line}")
          next
        end
        panes.each { |p| restart(p, bin, counts, pause) }
      end
      counts
    end

    def restart(pane, bin, counts, pause)
      respawned = claimed(pane, pause) do
        argv = command(bin: bin)
        argv && Tmux.run("respawn-pane", "-k", "-t", pane[:id], *argv)
      end
      return unless respawned

      # Outside the claim: the new tank's Enter must not wait on our token while it retags.
      if retagged?(pane, pause)
        counts[:restarted] += 1
      else
        counts[:late] << pane[:id]
      end
    end

    # The handshake with Enter, before anything replaces a tank's pane: set a token, wait
    # out the tank's input poll, and yield only if the same tank still owns the pane (an
    # Enter meanwhile untagged it: it's someone's shell now). Returns the block's value,
    # or false. The token is cleared as soon as the block returns, whatever happened, so a
    # failed respawn never leaves Enter answering "restarting…"; and only while it's still
    # ours, so one reload never erases another's claim.
    def claimed(pane, pause)
      token = SecureRandom.hex(4)
      Tmux.set_pane_option(pane[:id], "@sb_tank_respawn", token)
      pause.call(HANDSHAKE_SECS)
      now = tagged_panes.find { |p| p[:id] == pane[:id] }
      same = now && now[:pane_pid] == pane[:pane_pid] && now[:tank_pid] == pane[:tank_pid] && live?(now) &&
             Tmux.pane_option(pane[:id], "@sb_tank_respawn") == token
      same ? yield : false
    ensure
      if token && Tmux.pane_option(pane[:id], "@sb_tank_respawn") == token
        Tmux.run("set-option", "-p", "-u", "-t", pane[:id], "@sb_tank_respawn")
      end
    end

    def retagged?(pane, pause)
      (RETAG_SECS * 10).times do
        now = tagged_panes.find { |p| p[:id] == pane[:id] }
        return true if now && now[:boot] > pane[:boot] && now[:tank_pid] != pane[:tank_pid]

        pause.call(0.1)
      end
      false
    end

    # [ok, rc, first stderr line]: the binary loads its code and reads the snapshot.
    # SB_REEXEC is cleared as CodeReload's preflight does: inherited, it would stop the
    # binary's own re-exec onto a modern Ruby and fail a working install.
    def preflight(bin)
      r, w = IO.pipe
      pid = Process.spawn({ "SB_REEXEC" => nil }, bin, "tank", "--check", in: File::NULL, out: File::NULL, err: w)
      w.close
      status = Timeout.timeout(PREFLIGHT_SECS) { Process.wait2(pid).last }
      line = r.read_nonblock(4096, exception: false).to_s.lines.first.to_s.strip
      [status.success?, status.exitstatus, line]
    rescue Timeout::Error
      Process.kill("KILL", pid) rescue nil
      Process.wait(pid) rescue nil
      [false, :timeout, "no answer in #{PREFLIGHT_SECS}s"]
    rescue SystemCallError => e
      [false, 127, e.message]
    ensure
      r&.close
      w&.close unless w&.closed?
    end

    # Home's work pane is a plain untagged shell (a home from before the tank), and
    # `exit` in it would regrow a tank: just the sidebar and that shell in the window,
    # and remain-on-exit off (a dead pane would block the regrow).
    def untagged_home_shell?
      work = home_work_pane or return false
      work[:tank].to_s.empty? && shell?(work[:command]) && work[:panes] == 2 && !remain_on_exit?(work[:id])
    end

    def remain_on_exit?(pane)
      %w[-p -w].any? { |scope| Tmux.query("show-options", "-A", scope, "-v", "-t", pane, "remain-on-exit").to_s.strip == "on" }
    end

    # The non-sidebar pane of home's active window: { id:, command:, tank:, dead:, panes: }.
    def home_work_pane
      fmt = "#\{pane_id}\t#\{pane_title}\t#\{pane_current_command}\t#\{@sb_tank}\t#\{pane_dead}"
      out = Tmux.query("list-panes", "-t", Tmux::HOME, "-F", fmt) or return nil
      panes = out.lines.map { |l| l.chomp.split("\t", 5) }.reject { |_, title, *| title == Tmux::SIDEBAR_TITLE }
      id, _title, command, tank, dead = panes.find { |*, d| d != "1" } || panes.first
      id && { id: id, command: command.to_s, tank: tank.to_s, dead: dead == "1", panes: out.lines.size }
    end

    def login_shell
      shell = Tmux.query("show-options", "-g", "-v", "default-shell").to_s.strip
      shell.empty? ? (ENV["SHELL"].to_s.empty? ? "/bin/sh" : ENV["SHELL"]) : shell
    end

    def shell?(command)
      %w[sh bash zsh fish dash ksh tcsh csh].include?(command.to_s.delete_prefix("-")) ||
        command.to_s.delete_prefix("-") == File.basename(ENV["SHELL"].to_s)
    end

    # Doctor's "home tank" row: facts in, one line out (pure). facts: { server:, home:,
    # pane: { tank:, live:, still:, command:, start_failed:, exit_safe: } or nil,
    # still_line:, tagged_live: }. First match wins.
    def status(facts, home_tank:)
      unless home_tank
        return facts[:tagged_live] ? "off (tank running until next reload-sidebars; run: switchboard reload-sidebars)" : "off"
      end
      return "no home session" unless facts[:server] && facts[:home]

      pane = facts[:pane] or return "no home session"
      if pane[:live]
        return pane[:still] ? "running (still frame: #{facts[:still_line] || 'see the tank log'})" : "running"
      end
      if pane[:tank].to_s.empty? && shell?(pane[:command])
        return "shell (start failed: #{pane[:start_failed]})" if pane[:start_failed]

        return pane[:exit_safe] ? "shell (type exit there for a tank; that ends the shell)" :
                 "shell (restore the sidebar (prefix-s) and close extra panes in home first)"
      end
      "work pane busy (#{pane[:command]})"
    end

    # The live facts behind `status`.
    def status_facts
      server = !Tmux.query("list-sessions", "-F", "x").nil?
      home = server && Tmux.has_session?(Tmux::HOME)
      tagged = tagged_panes
      facts = { server: server, home: home, tagged_live: tagged.any? { |p| live?(p) } }
      return facts unless home

      mine = tagged.find { |p| Tmux.session_of(p[:id]) == Tmux::HOME }
      work = home_work_pane
      editor = Editor.live_editor_pane rescue nil
      id = mine ? mine[:id] : work && work[:id] != editor ? work[:id] : nil
      return facts unless id

      boot = mine ? mine[:boot] : Tmux.pane_option(id, "@sb_tank_boot").to_i
      still = !Tmux.pane_option(id, "@sb_tank_still").nil?
      command = Tmux.query("display-message", "-p", "-t", id, "#\{pane_current_command}").to_s.strip
      failed = TankLog.last_for(id, boot)
      failed = nil unless failed&.include?("TANK_START_FAILED") || failed&.include?("TANK_EXITED")
      facts.merge(pane: { tank: mine ? mine[:tank_pid].to_s : "", live: mine ? live?(mine) : false, still: still,
                          command: command, start_failed: failed && TankLog.clean(failed),
                          exit_safe: !mine && untagged_home_shell? },
                  still_line: still && (line = TankLog.last_for(id, boot)) ? TankLog.clean(line) : nil)
    end

    def status_line(config)
      status(status_facts, home_tank: enabled?(config))
    rescue StandardError
      nil
    end

    # The reload summary's tank lines, in CodeReload.describe's [kind, line] shape.
    def describe(counts)
      lines = []
      lines << [:ok, "#{counts[:restarted]} tank#{'s' unless counts[:restarted] == 1} restarted"] if counts[:restarted].positive?
      lines << [:ok, "#{counts[:reverted]} tank#{'s' unless counts[:reverted] == 1} turned back into a shell (home_tank: false)"] if counts[:reverted].positive?
      counts[:failed].each do |bin, rc, _line, n|
        lines << [:note, "#{n} tank#{'s' unless n == 1} left running old code: tank --check failed for " \
                         "#{Paths.home_relative(bin)} (rc #{rc}; see #{Paths.home_relative(TankSnapshot.log_path)})"]
      end
      counts[:late].each { |pane| lines << [:note, "tank in #{pane} didn't come back yet; switchboard doctor"] }
      lines << [:note, "home has a shell, not the tank: type `exit` in home's shell to get the tank (that ends the shell)"] if counts[:hint]
      lines
    end
  end
end
