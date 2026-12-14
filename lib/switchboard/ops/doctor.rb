# frozen_string_literal: true

require "open3"
require "shellwords"
require "timeout"
require_relative "../support/marks"

module Switchboard
  # `switchboard doctor`: read-only checks of the dependencies, config, install wiring, hooks
  # and running state, one row each. The config comes in as an argument, and the cwd's hook
  # root comes from Model.hook_root (its git root, registered or not), so a repo that isn't
  # a project still gets its hook rows.
  module Doctor
    module_function

    # Present AND parseable (#14): a broken file reads as no projects, so a green row here
    # would vouch for the very thing that emptied the tree.
    def doctor_config(config)
      return puts(row(false, "no config — run `switchboard install`")) unless File.exist?(config.file)

      err = config.load_error_message
      puts row(err.nil?, err ? "config: #{config.file} — #{err}" : "config: #{config.file}")
    end

    # The exit code: 0, except `--lan`'s, which follows its result token.
    def run(config, lan: false)
      index = workspace_index(config)
      %w[tmux git gh].each do |tool|
        puts row(!`command -v #{tool} 2>/dev/null`.strip.empty?, tool)
      end
      doctor_version
      doctor_config(config)
      doctor_unknown_keys(config)
      doctor_max_branch_history(config)
      doctor_install(config)
      doctor_sidebar_keys(config)
      doctor_sidebar_clicks(config)
      doctor_home_tank(config)
      doctor_hooks(config, index)
      doctor_prs(config)
      doctor_sounds(config)
      doctor_sessions(config)
      doctor_names(config)
      doctor_leftovers(config)
      doctor_folder_projects(config)
      doctor_remote_links
      doctor_session_names(index)
      doctor_restarts
      doctor_resume(config)
      doctor_login_item(config)
      doctor_orphan_sidebars
      doctor_reload_failures
      lan ? doctor_lan : 0
    end

    # Whether a click on a sidebar row acts, and which gate stops it: an info row, never a
    # failure (a click is optional). Doctor runs outside the sidebar's pane, so it reads
    # tmux's global `mouse` and names any sb/ session that overrides it. Silent with no server.
    def doctor_sidebar_clicks(config)
      on, overrides = Tmux.mouse_states
      return if on.nil?

      msg = if !config.sidebar_mouse?
              tmux_ok = on || overrides.values.any?
              "off (sidebar_mouse: false in #{config.file}; #{tmux_ok ? 'remove it to turn them on' : 'tmux mouse is off too'})"
            elsif on then "on (global tmux mouse on)"
            else "off (global tmux mouse off; `set -g mouse on` enables them)"
            end
      differs = config.sidebar_mouse? ? overrides.map { |name, val| "#{val ? 'on' : 'off'} in #{name} by a session override" } : []
      puts "  #{Marks.note} sidebar clicks: #{[msg, *differs].join('; ')}"
    end

    # Home's work pane: the tank, a shell, or something else. Informational, never red;
    # silent with no tmux server. A non-boolean home_tank is read as true, so it warns.
    def doctor_home_tank(config)
      raw = config.home_tank_raw
      unless raw.nil? || raw == true || raw == false
        puts row(false, "home_tank: expected true/false, got #{raw.inspect} (treated as true)")
      end
      line = HomeTank.status_line(config) or return
      return if line == "no home session" && Tmux.query("list-sessions", "-F", "x").nil?

      puts "  #{Marks.note} home tank: #{line}"
    end

    # Every workspace by its real path, built once per run, so a per-workspace line can lead
    # with the name the sidebar shows rather than a folder nobody sees.
    def workspace_index(config = nil)
      Model.new(config || Config.new, with_dirty: false).projects.flat_map(&:worktrees).to_h { |w| [w.real_path, w] }
    rescue StandardError
      {}
    end

    # `app/oauth-fix (~/worktrees/app/brave-finch-9468)`, or nil when no workspace owns path.
    def label(index, path)
      w = index[Paths.real_or_self(path)]
      w && labelled(w)
    end

    def labelled(w) = "#{w.project}/#{w.display_name} (#{Paths.home_relative(w.path)})"

    # A sidebar whose code reload failed keeps running its old code (#48); it flags its
    # pane. Silent when none did.
    def doctor_reload_failures
      failed = CodeReload.sidebar_reload_targets.to_a.select(&:failed)
      return if failed.empty?

      puts row(false, "#{failed.size} sidebar(s) still on old code after a failed reload (pane #{failed.map(&:pane).join(', ')}) — " \
                      "run `switchboard reload-sidebars`, or press your toggle key twice in that session")
    end

    # Session-name sync types into Claude's pane, so it reports what it couldn't do
    # (SessionName::Outcome) and canaries the session-file fields it relies on: `status`
    # (it gates on it) and `name` (it confirms by it). Silent when there's nothing to say.
    def doctor_session_names(index = nil)
      index ||= workspace_index
      SessionName::Outcome.all.each do |o|
        retry_hint = "retry with `#{rename_cmd(o[:path], o[:name])}`"
        retry_hint = "clear that prompt, then #{retry_hint}" if o[:kind] == SessionName::Outcome::FAILED_SEND
        puts "  #{Marks.note} session name: #{label(index, o[:path]) || o[:path]} — " \
             "#{SessionName::Outcome::MESSAGES.fetch(o[:kind], o[:kind])}; #{retry_hint}"
      end
      h = RemoteLink.health
      if h[:matched].positive? && h[:unknown_kind] == h[:matched]
        return puts row(false, "session names: no live Claude session reports a kind switchboard knows " \
                               "(#{ClaudeSessions::KINDS.join('/')}) — Claude changed the format; renames won't reach the session")
      end
      return unless h[:verified].positive?

      if h[:odd_status] == h[:verified]
        puts row(false, "session names: no live Claude session reports a status switchboard knows " \
                        "(#{RemoteLink::STATUSES.join('/')}) — Claude changed the format; renames won't reach the session")
      end
      return unless h[:unnamed] == h[:verified]

      puts row(false, "session names: no live Claude session records a name — Claude changed the format; " \
                      "renames can't be confirmed")
    end

    # Conversations that won't resume when their workspace opens, a resume_on_restart that
    # isn't true/false, and a Claude SessionEnd reason we don't know (if it means "killed",
    # every killed session would start fresh). Silent when all is well.
    def doctor_resume(config)
      config.resume_on_restart_oddities.each do |where, value|
        puts "  #{Marks.note} #{where}: #{value.inspect} isn't true or false — reading it as true"
      end
      Resume.blocked(config).each do |wt, reason|
        puts "  #{Marks.note} resume: #{wt.project}/#{wt.display_name} won't resume: #{Resume.describe(reason)}"
      end
      last = Restore.last_run
      puts "  #{Marks.note} resume: the last restore at start failed (#{last['error']}); details in #{Restore.last_file}" if last&.dig("error")
      doctor_pending_restore(last)
      reason = Resume.unknown_reason
      return unless reason

      puts "  #{Marks.note} resume: Claude ended a session with reason #{reason.inspect}, which switchboard doesn't know; " \
           "it forgets that conversation (fails toward a fresh start)"
    end

    # Workspaces a restore couldn't settle yet (provider unreachable, projects unreadable), with
    # why, while no run is working on them.
    def doctor_pending_restore(last)
      waiting = Restore.pending.keys
      return if waiting.empty? || Restore.in_progress

      why = (last&.dig("results") || []).select { |r| waiting.include?(r["workspace"]) }.map { |r| Resume.code(r["code"]) }.uniq
      puts "  #{Marks.note} resume: #{waiting.size} workspace#{'s' unless waiting.size == 1} still waiting to come back after a restart" \
           "#{" (#{why.join(', ')})" unless why.empty?}; `switchboard resume-all` tries again now"
    end

    # Start at login: the item's state, what the last start at login did, and (in
    # doctor_restored_monitors) whether the monitors it brought back are looping again.
    # Silent when there's no item.
    def doctor_login_item(config)
      state = LoginItem.status
      return if state == :absent

      data = LoginItem.read
      args = data&.dig("ProgramArguments") || []
      bin = LoginItem.started_bin(data)
      shell = LoginItem.shell_of(args)
      launcher = args.first if LoginItem.launcher?(args.first)
      # The app first: a missing app would otherwise surface as a misleading shell row.
      if launcher && !File.executable?(launcher)
        puts row(false, "login item: starts through Switchboard.app at #{launcher}, which is gone — run `switchboard login-item on` " \
                        "from the installed switchboard, or `switchboard login-item off`")
      elsif shell && !File.executable?(shell)
        puts row(false, "login item: starts through #{shell}, which is gone — run `switchboard login-item on` from your current shell")
      elsif bin && !File.executable?(bin)
        puts row(false, "login item: starts #{bin}, which is gone — run `switchboard login-item off`, or `switchboard install --at-login` from the switchboard you use")
      else
        puts login_item_row(state, launcher)
      end
      doctor_login_item_shape(data, launcher)
      if state == :loaded && LoginItem.loaded_current?(data) == :stale
        if LoginItem.hold_state == :live
          puts "  #{Marks.note} login item: the file changed and loads at your next login; `switchboard login-item on` reloads it " \
               "now, but #{LoginItem::RELOAD_COST}"
        else
          puts row(false, "login item: launchd still runs an older copy of it than the file — run `switchboard login-item on` to reload it")
        end
      end
      job = launchd_job
      doctor_hold(job)
      doctor_last_exit(job[:exit])
      puts "  #{Marks.note} login item: run `switchboard doctor --lan` to test Local Network from the tmux server" if launcher
      doctor_restored_monitors(config)
    end

    # A finished launcher boot that started the server stays running beside it (Boot#held),
    # because macOS 27 credits the server with Switchboard.app's access only while the app
    # lives. So a running job is healthy then, and a stopped one has cost the server its access.
    # The job counts as the hold only when launchd's pid is the launcher boot recorded: a later
    # job of the item (a reload stuck in its login shell) is neither healthy nor the hold.
    def doctor_hold(job)
      hold = LoginItem.hold_state
      if job[:state] == "running" && hold == :live
        puts row(true, "login item: Switchboard.app runs beside the tmux server it started, keeping that server's Local Network access")
      elsif job[:state] == "running"
        puts "  #{Marks.note} login item: still running after login (#{job[:state]}): the login shell may be waiting for input " \
             "(or waiting on the Local Network prompt); test `#{LoginItem.shell} -l -c true </dev/null`; log: #{LoginItem.log_path}"
      end
      puts "  #{Marks.note} login item: #{HOLD_LOST}; check with `switchboard doctor --lan`" if hold == :lost
    end

    HOLD_LOST = "Switchboard.app no longer runs beside the tmux server it started (the login item was reloaded or stopped " \
                "since), and on macOS 27 and later the server's Local Network access ends with it"

    # Did this server's hold end? Only a fact when the last login item start held this server.
    def hold_lost? = LoginItem.hold_state == :lost

    # 126/127 come from zsh too (it couldn't exec switchboard), so only the launcher's own
    # token in the log names the launcher; its fix is today's, not the one frozen into the C.
    def doctor_last_exit(code)
      return if code.nil? || code == "0" || code == "(never exited)"

      if %w[126 127].include?(code) && LoginItem.spawn_failed?
        puts row(false, "login item: [launcher-spawn-failed] Switchboard.app couldn't start the login shell (exit #{code}) — " \
                        "run `switchboard login-item on`, which reruns it; if a policy blocks the launcher itself, " \
                        "`switchboard login-item on --no-launcher`; log: #{LoginItem.log_path}")
      else
        puts row(false, "login item: its last run exited #{code}; log: #{LoginItem.log_path}")
      end
    end

    # The item's shape against this install: pre-feature (no launcher, no marker, the app
    # present), a launcher whose bytes changed since it was loaded (hashed from the item's own
    # path, so a clone's doctor never compares against the checkout), or a missing app. An
    # opted-out item never shows a row.
    def doctor_login_item_shape(data, launcher)
      upgrade = Installer.homebrew? && Installer.installed_bin? ? "run `switchboard upgrade`" : "run `switchboard upgrade` from the installed switchboard"
      case LoginItem.shape(data)
      when :old
        puts row(false, "login item: uses the old shape, so sessions started at login can't reach your local network — #{upgrade}")
      when :missing
        puts row(false, "login item: Switchboard.app is missing, so sessions started at login can't reach your local network — " \
                        "brew reinstall wvmitchell/switchboard/switchboard, then switchboard login-item on")
      when :launcher
        now = File.executable?(launcher.to_s) && LoginItem.revision(launcher)
        loaded = data.dig("EnvironmentVariables", LoginItem::ID_VAR)
        puts row(false, "login item: the launcher changed since it was loaded — #{upgrade} to reload it (macOS may ask again)") if now && now != loaded
      end
    end

    def login_item_row(state, launcher = nil)
      boot = BootStatus.last_login
      last = boot ? "; last start at login #{Time.at(boot['at'].to_i).strftime('%b %-d %H:%M')}: #{boot['outcome']}" : "; no start at login yet"
      retry_with = launcher ? "switchboard login-item on" : "switchboard boot"
      last += " (#{boot['error']}; retry with `#{retry_with}`)" if boot&.dig("outcome") == "failed"
      case state
      when :loaded then row(boot&.dig("outcome") != "failed", "login item: on (starts switchboard at login)#{last}")
      when :not_loaded then "  #{Marks.note} login item: written, loads at your next login#{last}"
      else row(false, "login item: switched off in System Settings > General > Login Items — switch it on, then rerun `switchboard login-item on`")
      end
    end

    # ---- `doctor --lan`: does this tmux server have Local Network access? ----

    LAN_CAP = 5 # seconds doctor waits for the probe; it stops itself at 3

    # Tests from inside the server (doctor itself runs under the terminal, which proves
    # nothing about the panes). Ends with one result token, and returns its exit code.
    def doctor_lan(probe: -> { LanProbe.in_server(LAN_CAP) })
      return lan_result("unchecked", "not macOS: Local Network permission is macOS only") unless LoginItem.macos?
      return lan_result("unchecked", "no tmux server running; nothing to test (start one with `switchboard`)") unless Tmux.server_identity

      word = probe.call
      case word
      when "0"
        puts row(true, "local network: this tmux server may use your local network (a test packet was allowed)")
        lan_result("sent", "a test packet from this tmux server was allowed")
      when "65" then lan_refused
      when "offline", "50", "51", "49" then lan_result("unchecked", "offline, Local Network not checked")
      when /\A\d+\z/ then lan_result("unchecked", "the test packet failed with errno #{word}, which isn't the permission's answer")
      else
        lan_result("unchecked", "no answer from the probe (#{word.to_s.empty? ? 'nothing' : word}) in the server at #{tmux_socket} " \
                                "(#{`tmux -u -V 2>/dev/null`.strip}); check that it answers: `tmux -u -S #{tmux_socket} run-shell 'echo ok'`, " \
                                "then rerun `switchboard doctor --lan`")
      end
    end

    def lan_refused
      puts row(false, "local network: a test packet from this tmux server to the local network was refused (errno 65); usually " \
                      "that's macOS Local Network permission, but a VPN route can do the same — first retry your real destination")
      lan_fix.each { |l| puts "    #{l}" }
      lan_result("refused", "the test packet was refused")
    end

    # The first line from facts doctor knows; otherwise the remedies, a tmux restart last.
    def lan_fix
      data = LoginItem.read
      args = data&.dig("ProgramArguments") || []
      shape = LoginItem.shape(data)
      upgrade = Installer.homebrew? && Installer.installed_bin? ? "`switchboard upgrade`" : "`switchboard upgrade` from the installed switchboard"
      return ["the login item uses the old shape: run #{upgrade}"] if shape == :old
      return ["Switchboard.app is missing: brew reinstall wvmitchell/switchboard/switchboard"] if shape == :missing
      if hold_lost?
        return ["#{HOLD_LOST}: it comes back when the login item starts the tmux server again: log out and in, or, when " \
                "nothing in tmux needs to keep running, `tmux kill-server` then `launchctl kickstart -k #{LoginItem.service}`"]
      end
      if shape == :launcher && File.executable?(args.first)
        now = LoginItem.revision(args.first)
        return ["the launcher changed: run #{upgrade} to reload it (macOS may ask again)"] if now && now != data.dig("EnvironmentVariables", LoginItem::ID_VAR)
      end

      ["if switchboard started at login: in System Settings > Privacy & Security > Local Network, switch Switchboard off " \
       "and on (it can show on while denied)",
       "if you started it from a terminal: do the same for that terminal app",
       "either way it applies from the next start of the tmux server, not the running one: log out and in, or restart " \
       "tmux when nothing in it needs to keep running"]
    end

    def lan_result(kind, why)
      puts "[lan-#{kind}] #{why} (reference-cli.md#doctor-lan-#{kind})"
      kind == "sent" ? 0 : 1
    end

    def tmux_socket = `tmux -u display-message -p '\#{socket_path}' 2>/dev/null`.strip

    # launchd's view of the job: its state and last exit code, from `launchctl print`.
    def launchd_job
      out, _err, st = LoginItem.launchctl("print", LoginItem.service)
      return {} unless st&.success?

      { state: out[/^\s*state = (\S+)/, 1], exit: out[/^\s*last exit code = (.+)$/, 1]&.strip }
    end

    # Monitors the last restore brought back that haven't declared their loop (∞) since.
    def doctor_restored_monitors(config)
      last = Restore.last_run or return
      monitors = (last["results"] || []).select { |r| r["monitor"] && r["code"] == "resumed" }
      return if monitors.empty?

      looping = Monitoring.monitored(monitors.map { |r| r["workspace"] })
      names = Model.new(config, with_dirty: false).projects.flat_map(&:worktrees)
                   .to_h { |wt| [Paths.real_or_self(wt.path), "#{wt.project}/#{wt.display_name}"] }
      quiet = monitors.reject { |r| looping.include?(r["workspace"]) }.map { |r| names.fetch(r["workspace"], "(a removed workspace)") }
      if quiet.empty?
        puts row(true, "restored monitors: all #{monitors.size} looping again")
      else
        puts "  #{Marks.note} restored monitors not looping yet: #{quiet.join(', ')} (resumed #{Time.at(last['at'].to_i).strftime('%b %-d %H:%M')}; open them to check)"
      end
    end

    # What `switchboard restart-stale` couldn't do, one line per session that still needs it
    # (Restart::Outcome re-checks each: one restarted by hand, or gone, isn't shown).
    def doctor_restarts
      Restart::Outcome.live.each { |o| puts "  #{Marks.note} agent restart: #{Restart::Outcome.line(o)}" }
      Restart::RemoteControl.orphans.each { |row| puts "  #{Marks.note} agent restart: #{Restart::RemoteControl.orphan_line(row)}" }
    end

    # The ⇅ glyph reads Claude's UNDOCUMENTED per-session files, and degrades to "no
    # glyph" on anything it doesn't recognize — so doctor is the canary for a Claude
    # update that moved or reshaped them. It can catch a moved dir (0 files while Claude
    # runs — 0 with nothing open is normal, Claude removes its file on exit), a changed
    # shape (files, none parse), and a drifted start-time format (EVERY live Claude pid
    # failing the match; one is a recycled pid). A RENAMED bridge key can't be told from "nothing linked".
    # Silent for someone without Claude Code installed.
    def doctor_remote_links
      doctor_remote_link_status
      doctor_claude_config_dir # on every path: a mismatch is the likely CAUSE of the failures above
    end

    def doctor_remote_link_status
      h = RemoteLink.health
      if h[:files].zero?
        return if `command -v claude 2>/dev/null`.strip.empty?
        # Claude removes its file on exit, so no files with nothing open is the normal state
        return puts row(true, "remote links (⇅): no live Claude sessions") unless RemoteLink.claude_running?

        return puts "  #{Marks.note} remote links (⇅): Claude is running but there are no session files in #{h[:dir]} — a Claude update may have moved them"
      end
      if h[:shaped].zero?
        return puts row(false, "remote links (⇅): #{h[:files]} session files in #{h[:dir]}, none in the shape switchboard reads — Claude changed the format; the ⇅ won't show")
      end
      if h[:alive].positive? && h[:drift] == h[:alive] # every live one: a format change, not a recycled pid
        return puts row(false, "remote links (⇅): #{h[:drift]} live session(s) fail the start-time check — Claude changed procStart; the ⇅ won't show")
      end

      puts row(true, "remote links (⇅): #{h[:linked]} linked (#{h[:files]} Claude sessions in #{h[:dir]})")
    end

    # Sidebars are spawned by tmux, which never reads your shell rc — so a
    # CLAUDE_CONFIG_DIR exported only in .zshrc points Claude (started from that shell)
    # at one dir while every sidebar reads ~/.claude: no ⇅, ever, and the row above
    # (read from THIS shell) looks fine. Only checkable from inside tmux.
    def doctor_claude_config_dir
      return unless ENV["TMUX"]

      mine = ENV["CLAUDE_CONFIG_DIR"].to_s
      theirs = tmux_global_env("CLAUDE_CONFIG_DIR").to_s
      # Resolved dirs, not raw strings: unset vs ~/.claude (or a trailing /) is the same dir
      return if File.expand_path(ClaudeSessions.claude_root(mine)) == File.expand_path(ClaudeSessions.claude_root(theirs))

      puts "  #{Marks.note} remote links (⇅): CLAUDE_CONFIG_DIR is #{mine.empty? ? 'unset' : mine.inspect} here but " \
           "#{theirs.empty? ? 'unset' : theirs.inspect} in tmux, where sidebars run — export it in .zshenv " \
           "or `tmux set-environment -g CLAUDE_CONFIG_DIR …` so the ⇅ reads the right dir"
    end

    # A tmux global environment value, or nil when unset (`-NAME` / unknown variable).
    def tmux_global_env(name)
      out = IO.popen(["tmux", "-u", "show-environment", "-g", name], err: File::NULL, &:read).to_s.strip
      out.start_with?("#{name}=") ? out.delete_prefix("#{name}=") : nil
    rescue StandardError
      nil
    end

    # Flag top-level config keys switchboard doesn't recognize. The cause this catches
    # for new users: a nested key uncommented from the scaffold that lost its
    # parent/indent (e.g. `new_workspace: w` at the margin instead of under
    # `sidebar_keys:`). It parses fine but is never read, so the setting silently does
    # nothing — the exact trap that motivated this check. A stray key that's actually a
    # sidebar action gets the precise fix; anything else gets the generic hint. Silent
    # for a clean/default config.
    def doctor_unknown_keys(config)
      unknown = config.unknown_keys
      return if unknown.empty?

      actions = Keymap::ACTIONS.map { |a| a.name.to_s }
      unknown.each do |key|
        hint = if Config::RETIRED_KEYS.key?(key)
                 Config::RETIRED_KEYS[key]
               elsif actions.include?(key)
                 "a sidebar key — nest it under `sidebar_keys:`, indented two spaces"
               else
                 "unrecognized — a typo, or a nested key that lost its parent/indent"
               end
        puts "  #{Marks.note} config key #{key.inspect} at the top level does nothing: #{hint}"
      end
    end

    # The sidebar quietly uses the default for a bad value, so doctor is where it shows.
    def doctor_max_branch_history(config)
      raw = config.raw_max_branch_history
      return if raw.nil? || config.valid_max_branch_history?(raw)

      puts "  #{Marks.note} max_branch_history #{raw.inspect} isn't a whole number above 0 — using #{Config::BRANCH_HISTORY_DEFAULT}"
    end

    # Surface a bad `sidebar_keys` remap (issue #108) so a binding that didn't take
    # isn't a silent mystery — the sidebar degrades to defaults rather than erroring,
    # so doctor is where it shows. Two cases: a value that isn't a single printable
    # key (fell back to the default), and an action whose key clashes with another's
    # (the loser is left unbound — its arrow/ctrl aliases still fire). Silent for the
    # default layout (nothing remapped); a clean customization gets one confirming row.
    def doctor_sidebar_keys(config)
      # Capture [action, raw] pairs in one lookup each, skipping unset actions.
      overridden = Keymap::ACTIONS.filter_map do |a|
        raw = config.raw_sidebar_key(a.name)
        [a, raw] unless raw.nil?
      end
      return if overridden.empty?

      ok = true
      overridden.each do |a, raw|
        next if config.valid_sidebar_key?(raw)

        ok = false
        puts "  #{Marks.note} sidebar_keys.#{a.name} #{raw.inspect} isn't a single printable key — using #{a.default.inspect}"
      end
      Keymap.collisions(config).each do |c|
        ok = false
        action = Keymap::ACTIONS.find { |a| a.name == c[:action] }
        what = if config.valid_sidebar_key?(config.raw_sidebar_key(c[:action]))
                 "(#{c[:key].inspect}) clashes with #{c[:winner]} — left unbound"
               else # no remap took (none set, or an invalid one): its default lost
                 "its default #{c[:key].inspect} is taken by #{c[:winner]} — left unbound; set sidebar_keys.#{c[:action]} to reach it"
               end
        what += "; its arrow/ctrl aliases still work" if action && !action.aliases.empty?
        puts "  #{Marks.note} sidebar_keys.#{c[:action]} #{what}"
      end
      puts row(true, "sidebar_keys: #{overridden.size} remapped, no clashes") if ok
    end

    # PR badges come from gh and are cached on disk; the sidebar degrades SILENTLY if
    # that path breaks (gh auth lapses → badges just freeze, no error). doctor is
    # where that surfaces: whether gh is authenticated, and how stale each project's
    # cached badge set is — so "why are my badges old?" has an answer instead of a
    # shrug. Skipped when gh isn't installed (already flagged above).
    def doctor_prs(config)
      return if `command -v gh 2>/dev/null`.strip.empty?

      authed = Pr.authenticated?
      puts row(authed, authed ? "gh authenticated" : "gh not authenticated — PR badges silently stop updating; run `gh auth login`")
      config.projects.each do |project|
        next if WorkspaceList.folder?(project["path"].to_s, project["kind"]) # no git, no PRs: refresh skips it too

        age = Pr.cache_age(project["name"])
        if age.nil?
          puts "  #{Marks.note} PR badges #{project['name']}: never fetched (auto-refreshes on switch/idle)"
        else
          puts row(true, "PR badges #{project['name']}: refreshed #{humanize_age(age)} ago")
        end
      end
    end

    # Compact age for a doctor line: 45s / 2m / 3h / 5d.
    def humanize_age(seconds)
      s = seconds.to_i
      return "#{s}s" if s < 60
      return "#{s / 60}m" if s < 3600
      return "#{s / 3600}h" if s < 86_400

      "#{s / 86_400}d"
    end

    # Report sound wiring: an audio player on PATH, and whether each state's
    # configured (or default) spec resolves to something playable.
    def doctor_sounds(config)
      player = Sound.player_argv
      puts row(!player.nil?, player ? "audio player: #{player.first}" : "no audio player (afplay/paplay/aplay/ffplay) — sounds stay silent")
      %w[done waiting alert].each do |state|
        spec = config.sound_for(nil, state.to_sym)
        if spec.nil?
          puts "  #{Marks.note} sound #{state}: muted"
          next
        end

        st = Sound.status(spec)
        puts row(st == :ok, "sound #{state}: #{spec}#{sound_note(st)}")
      end
    end

    # Trailing clause explaining a non-:ok sound status (empty when :ok).
    def sound_note(status)
      case status
      when :missing_file then " (file not found)"
      when :macos_only then " (macOS-only name, not on this OS)"
      when :missing_system_sound then " (no such system sound)"
      when :ok then ""
      else " (unresolved)"
      end
    end

    # Surface orphaned sessions where the problem is detected, with the fix
    # inline (the sidebar tree is git-worktree-based, so orphan sessions never
    # show there — doctor is the discovery surface). Silent outside tmux / with
    # no server: nothing to assert.
    def doctor_sessions(config)
      report = Reconcile.prune(config, dry_run: true)
      return unless report.reachable

      if report.orphans.empty?
        puts row(true, "no orphaned sb/ sessions")
      else
        puts row(false, "#{report.orphans.size} orphaned sb/ session(s) — run `switchboard prune` (--dry-run to preview)")
      end
    end

    # Files deleted workspaces left in switchboard's stores, counted once they're over an
    # hour old (a sidebar scan may still be about to GC a fresher one), and folders under
    # the worktree root git no longer lists. Both are fixable, so both are ✗.
    def doctor_leftovers(config)
      counts = Leftovers.settled(Leftovers.scan(config))
      if counts.empty?
        puts row(true, "no leftovers from deleted workspaces")
      else
        puts row(false, "#{counts.values.sum} leftover file(s) from deleted workspaces (#{Leftovers.breakdown(counts)}) — " \
                        "run `switchboard prune` to clear them")
      end
      Leftovers.interrupted(config).each do |r|
        puts row(false, "interrupted delete of #{r['project']}/#{r['name']} (#{Paths.home_relative(r['path'])}) — run `switchboard delete #{Shellwords.escape("#{r['project']}/#{r['name']}")}` to finish it")
      end
      left = Leftovers.files_left(config)
      strays = Leftovers.stray_folders(config).reject { |dir| left.any? { |l| Paths.real_or_self(l) == Paths.real_or_self(dir) } }
      running = running_in(left + strays)
      left.each do |dir|
        puts row(false, "#{dir} still has files a delete left — #{running.call(dir)}if nothing in it is needed, " \
                        "run `rm -rf #{Shellwords.escape(dir)}`, then `switchboard prune`")
      end
      strays.each do |dir|
        puts row(false, "#{dir}: a folder no workspace owns (git doesn't list it, so it has no name) — #{running.call(dir)}if nothing in it is needed, " \
                        "run `rm -rf #{Shellwords.escape(dir)}`")
      end
    rescue StandardError
      nil
    end

    # Folder projects (no git): the filesystem is their only record, so a lost marker is
    # named here. Nothing in one is ever offered for `rm -rf`: a subfolder without its
    # session marker may be a session whose agent cleaned it away.
    def doctor_folder_projects(config)
      folders = config.projects.select { |p| WorkspaceList.folder?(p["path"].to_s, p["kind"]) }
      return if folders.empty?

      folders.each do |p|
        if !Dir.exist?(p["path"])
          puts row(false, "folder project #{p['name']}: its folder #{p['path']} is missing — restore it, or `switchboard remove #{Shellwords.escape(p['name'])}`")
        elsif !FolderMarkers.project?(p["path"])
          marker = File.join(p["path"], FolderMarkers::PROJECT_MARKER)
          puts row(false, "folder project #{p['name']}: its marker #{marker} is missing, so its sessions can't be listed — " \
                          "restore it: `printf '{\"v\":1}\\n' > #{Shellwords.escape(marker)}`")
        else
          sessions = WorkspaceList.trees(p["path"], kind: "folder").size
          puts row(true, "folder project #{p['name']}: #{sessions} session(s)")
        end
      end
      Leftovers.unmarked_folders(config).each do |dir|
        puts row(false, "#{Deletion.escape(dir)}: a folder in a folder project with no session marker (a session that lost it, " \
                        "or a folder put there) — look at what's in it; it isn't a workspace until it's marked")
      end
    rescue StandardError
      nil
    end

    # A process still running in a folder doctor would have you remove re-creates it (a dev
    # server writing its cache): name it first. One process scan per doctor run, and none
    # without such a folder. A scan that fails adds nothing; the rm -rf advice stands.
    def running_in(dirs)
      return ->(_dir) { "" } if dirs.empty?

      table = Processes.table
      cwds = table && Processes.cwds(table)
      lambda do |dir|
        procs = Processes.in_tree(Paths.real_or_self(dir), table: table, cwds: cwds) || []
        stop, person = procs.partition { |p| Processes.detached?(p) && p[:uid] == Process.uid }
        names = ->(ps) { ps.first(3).map { |p| "#{p[:pid]} (#{p[:comm]})" }.join(", ") + (ps.size > 3 ? ", …" : "") }
        hint = +""
        hint << "a terminal is open in it (process #{names.call(person)}): close it or `cd` out first, then " if person.any?
        if stop.any?
          hint << "process #{names.call(stop)} #{stop.size == 1 ? 'is' : 'are'} still running in it: stop " \
                  "#{stop.size == 1 ? 'it' : 'them'} first (`kill #{stop.map { |p| p[:pid] }.join(' ')}`), then "
        end
        hint
      end
    end

    # Stored workspace names (Names). Info lines only, each with the command that fixes
    # it; never prompts. Silent when every name is in order.
    def doctor_names(config)
      info = ->(msg) { puts "  #{Marks.note} #{msg}" }
      status, map, err = Names.read_all
      return puts(row(false, "names store #{map}: #{err} — renames are refused until it's readable")) unless status == :ok

      Names.invalid.each { |f| info["unusable stored name #{f} (bad format or name); delete it, then rename the workspace again"] }
      projects = Model.new(config, with_dirty: false).projects
      workspaces = projects.flat_map(&:worktrees)
      by_real = workspaces.to_h { |w| [w.real_path, w] }
      map.each_value { |e| doctor_name_entry(e, by_real, map, info) }
      # Only switchboard's own workspaces (under worktree_root, not a primary checkout).
      root = "#{Paths.real_or_self(config.worktree_root)}/"
      primaries = projects.map { |p| Paths.real_or_self(p.path) }
      ours = workspaces.select { |w| w.real_path.start_with?(root) && !primaries.include?(w.real_path) }
      ours.each { |w| doctor_name_drift(config, w, map, info) }
      doctor_unadvertised_sidebars
    rescue StandardError
      nil
    end

    def doctor_name_entry(entry, by_real, map, info)
      if !by_real.key?(entry.real)
        moved = by_real.values.find { |w| !map.key?(w.real_path) && !entry.branch.empty? && w.branch == entry.branch }
        hint = moved ? "it looks like it moved to #{labelled(moved)}: run `#{rename_cmd(moved.path, entry.name)}`" : "if you moved it, run `cd <its new folder> && switchboard rename #{Shellwords.escape(entry.name)}`"
        info["#{"#{entry.project}/" unless entry.project.to_s.empty?}#{entry.name}: its folder #{entry.real} is gone; #{hint}"]
      elsif Names.clash?(entry, map)
        info["#{labelled(by_real[entry.real])}: its stored name `#{entry.name}` clashes with another workspace in that folder, so it shows its folder name; rename one of them"]
      end
    end

    # A workspace whose live session or branch says a different name than it's shown with:
    # a rename interrupted between the branch and the store, or a name lost with the store.
    def doctor_name_drift(config, w, map, info)
      return if map.key?(w.real_path)

      session = Tmux.session_for(w)
      leaf = session&.delete_prefix(Tmux.session_prefix(w.project))
      if leaf && leaf != Tmux.session_name(w).delete_prefix(Tmux.session_prefix(w.project))
        info["#{labelled(w)}: its session is called `#{leaf}` but it has no stored name; to keep it, run `#{rename_cmd(w.path, leaf)}`"]
      elsif w.branch.to_s != "" && File.basename(w.branch) != w.folder_name &&
            w.branch == Rename.branch_for(config, File.basename(w.branch)) && !Git.pushed?(w.path, w.branch)
        info["#{labelled(w)}: branch `#{w.branch}` doesn't match its name `#{w.display_name}`; if a rename was interrupted, run `#{rename_cmd(w.path, File.basename(w.branch))}`"]
      end
    end

    def rename_cmd(folder, name) = "cd #{Shellwords.escape(folder)} && switchboard rename #{Shellwords.escape(name)}"

    # Sidebars that don't advertise reading stored names make rename refuse ([stale-peers]).
    def doctor_unadvertised_sidebars
      stale = Rename.stale_peers
      return puts(row(false, "tmux couldn't list its panes, so renames are refused until it can — check `tmux list-panes -a`")) if stale.nil?
      return if stale.empty?

      puts row(false, "#{stale.size} sidebar(s) running code that doesn't know stored names (pane #{stale.join(', ')}) — " \
                      "renames are refused until you run `switchboard reload-sidebars`")
    end

    # Surface orphaned sidebar *processes* — a `switchboard sidebar` that outlived
    # its pane (tmux closed the pane but the process didn't exit). They're harmless
    # to the UI but, because tmux recycles pane ids, a straggler can end up reading
    # a different live pane and double-fire completion sounds — so it's worth
    # seeing. Detection is a count diff: how many sidebar processes are running vs
    # how many sidebar panes tmux actually has. Skipped silently when pgrep is
    # absent or tmux is unreachable (no count to compare).
    def doctor_orphan_sidebars
      return if `command -v pgrep 2>/dev/null`.strip.empty?

      panes = Tmux.sidebar_pane_count
      return if panes.nil?

      procs = `pgrep -f 'switchboard sidebar' 2>/dev/null`.lines.size
      orphans = orphan_sidebar_count(procs, panes)
      if orphans.zero?
        puts row(true, "no orphaned sidebars (#{procs} process(es), #{panes} pane(s))")
      else
        puts row(false, "#{orphans} orphaned sidebar process(es) (#{procs} running vs #{panes} pane(s)) — " \
                        "stale sidebars whose pane is gone; a recycled pane id can make one double-ring — " \
                        "run `switchboard prune` to reap them")
      end
    end

    # Pure: how many sidebar processes have no pane. Clamped at 0 — more panes than
    # processes is a transient (a pane mid-spawn, or a dead-but-displayed pane), not
    # an orphan. Split out so the arithmetic is unit-testable without pgrep/tmux.
    def orphan_sidebar_count(procs, panes)
      [procs - panes, 0].max
    end

    # Report install wiring: the PATH entry (symlinks, or brew's bin under Homebrew),
    # which install tmux.conf is wired to, and a tmux new enough for the
    # session-switch refresh. Read-only; logic lives in Installer.
    def doctor_install(config)
      doctor_symlinks
      doctor_tmux_wired
      doctor_binding_live(config)
      doctor_hooks_live
      v = Installer.tmux_version
      puts row(!v.nil? && v >= 3.0, v ? "tmux #{v} (>= 3.0 for the session-switch refresh)" : "tmux not found")
    end

    # Wired to this install ✓; to another install that still exists, a note (a dev
    # running a worktree's bin, or a clone left behind after moving to brew); to one
    # that's gone, ✗ — the toggle and hooks would fail silently.
    def doctor_tmux_wired
      return puts(row(false, "tmux bindings wired (switchboard.tmux)")) unless Installer.tmux_wired?

      wired = Installer.wired_fragment
      if !wired
        puts row(false, "tmux.conf has a switchboard block but no line it recognizes — re-run `switchboard install`")
      elsif File.identical?(wired, Installer.fragment_path)
        puts row(true, "tmux bindings wired (switchboard.tmux)")
      elsif File.exist?(wired)
        puts "  #{Marks.note} tmux is wired to another install (#{wired}) — `switchboard install` re-wires it to this one"
      else
        puts row(false, "tmux is wired to a missing install (#{wired}) — re-run `switchboard install`")
      end
    end

    # Is the toggle key actually bound to toggle-sidebar in the running server? The sibling
    # of doctor_hooks_live for the BINDING: an upgrade that hasn't re-sourced the
    # fragment can leave the toggle key unbound (or on an ancient binding) while the config
    # still looks wired — the "toggle key stopped working after a pull" case. Skipped
    # when there's no server to ask.
    def doctor_binding_live(config)
      doctor_key_config(config)
      toggle = Installer.bound_toggle_key(config: config) # the key actually bound, as upgrade checks it (a rejected one fell back)
      live = Installer.toggle_key_live?(toggle)
      unless live.nil?
        puts row(live, live ? "prefix-#{toggle} bound (toggle-sidebar)" : "prefix-#{toggle} NOT bound — running tmux is stale; run `switchboard upgrade` (or reload tmux)")
      end
      doctor_key_drift(config, skip_toggle: live == false) # the NOT-bound row above already covers it
      doctor_clobber
    end

    # A tmux_keys edit made in config.yml by hand (not via `e` / `switchboard config`, which
    # rebind at once) stays unapplied until tmux reloads; the bound key still works, so the
    # row above reads green.
    def doctor_key_drift(config, skip_toggle: false)
      return unless Installer.tmux_wired? # unwired (--no-tmux): switchboard manages no keys to drift
      %w[toggle home].each do |role|
        next if role == "toggle" && skip_toggle
        if (refused = Installer.refused_key(role, config: config))
          why = role == "home" ? "tmux refused it, or the toggle fell back onto it" : "tmux refused it"
          puts "  #{Marks.note} tmux_keys.#{role} is #{refused} in config, but it isn't bound (#{why}) — pick another key"
          next
        end
        next unless Installer.key_drift?(role, config: config)

        bound = Installer.tmux_option("@switchboard-#{role}-key")
        puts "  #{Marks.note} tmux_keys.#{role} is #{config.tmux_key(role) || 'unbound'} in config, but tmux has " \
             "#{bound ? "prefix-#{bound}" : 'nothing'} bound — run `switchboard upgrade` (or reload tmux) to apply it"
      end
    end

    # Surface a bad `tmux_keys` config so it isn't silently ignored: a config that
    # failed to parse (the bound keys stay; defaults only if none were), a value that isn't
    # a usable key, and a home key that collides with the toggle (so home was left unbound).
    def doctor_key_config(config)
      if config.load_error
        kept = %w[toggle home].any? { |role| Installer.tmux_option("@switchboard-#{role}-key") }
        puts "  #{Marks.note} tmux_keys: #{kept ? 'keeping the keys already bound' : 'using the default keys'} " \
             "(config.yml didn't parse — see above)"
      end
      %w[toggle home].each do |role|
        raw = config.raw_tmux_key(role)
        next if raw.nil? || config.valid_tmux_key?(raw)

        puts "  #{Marks.note} tmux_keys.#{role} #{raw.inspect} isn't a usable key — using #{config.tmux_key(role) || 'unbound'}"
      end
      home_raw = config.raw_tmux_key("home")
      return unless config.valid_tmux_key?(home_raw) && config.tmux_key("home").nil?

      puts "  #{Marks.note} tmux_keys.home #{home_raw.inspect} collides with the toggle key — home left unbound"
    end

    # If tmux-bind clobbered a prior non-switchboard binding on the chosen key (it
    # records the displaced binding in @switchboard-<role>-clobbered), say so — the
    # interactive install prints a "was:" note, but a live reload is otherwise silent.
    def doctor_clobber
      %w[toggle home].each do |role|
        prev = Installer.tmux_option("@switchboard-#{role}-clobbered")
        next unless prev

        puts "  #{Marks.note} prefix-#{Installer.tmux_option("@switchboard-#{role}-key")} (#{role}) replaced a prior binding: #{prev}"
      end
    end

    # tmux_wired? checks the config FRAGMENT is sourced; this checks the hooks are
    # actually LIVE in the running server. They diverge right after a `git pull`
    # upgrade: the new fragment is on disk but the running tmux still has the old
    # hooks until it reloads its config — so a freshly-added hook (e.g. the
    # window-switch poke) is silently inert until then. Surface that with the fix.
    # nil = no server to ask (doctor from a plain shell, no tmux running): skip.
    def doctor_hooks_live
      live = Installer.live_hooks
      return if live.nil?

      missing = live.reject { |_slot, on| on }.keys
      if missing.empty?
        puts row(true, "tmux hooks live (#{live.size} slots)")
      else
        puts row(false, "tmux hooks not live: #{missing.join(', ')} — run `switchboard upgrade` (or reload tmux)")
      end
    end

    # The `switchboard` command symlink is required (✓/✗); the `sb` shorthand is
    # optional, so a missing one reads as a soft note (–), not a ✗ that would
    # imply switchboard is broken — matching install, which skips a collided
    # shorthand rather than failing.
    def doctor_symlinks
      return doctor_homebrew_path if Installer.homebrew?

      Installer.symlink_targets.each do |link, optional|
        if Installer.linked?(link)
          puts row(true, "PATH symlink: #{link}")
        elsif optional
          puts "  #{Marks.note} PATH symlink: #{link} (optional shorthand, not linked)"
        else
          puts row(false, "PATH symlink: #{link}")
        end
      end
    end

    # Homebrew owns PATH: `switchboard` must resolve to brew's copy, `sb` should. A clone's
    # leftover link ahead of brew's is reported with an rm for just that link (the clone's
    # `uninstall` would also strip the tmux/codex wiring brew now owns). Some other program
    # named `sb` is left alone: the shorthand is optional, as in clone mode.
    def doctor_homebrew_path
      Installer::SYMLINK_NAMES.each do |name|
        found = `command -v #{name} 2>/dev/null`.strip
        required = name == Installer::COMMAND_NAME
        if found.empty?
          puts(required ? row(false, "Homebrew install, but `switchboard` isn't on PATH — run `brew link switchboard`")
                        : "  #{Marks.note} `#{name}` isn't on PATH (optional shorthand)")
        elsif File.identical?(found, Installer.bin_path)
          puts row(true, "on PATH via Homebrew: #{found}")
        elsif switchboard_bin?(found) && File.symlink?(found)
          puts row(false, "`#{name}` on PATH is #{found}, which shadows Homebrew's — delete that link (`rm #{Shellwords.escape(found)}`)")
        elsif switchboard_bin?(found) # a clone's own launcher: deleting it would break the clone
          puts row(false, "`#{name}` on PATH is #{found}, which shadows Homebrew's — take #{File.dirname(found)} off your PATH")
        elsif required
          puts row(false, "`switchboard` on PATH is #{found}, another program — put Homebrew's bin earlier on PATH")
        else
          puts "  #{Marks.note} `#{name}` on PATH is #{found} (another program; optional shorthand)"
        end
      end
    end

    # A switchboard launcher (a clone's bin/switchboard, or a link to one): its checkout
    # sits beside it with lib/switchboard.rb.
    def switchboard_bin?(path)
      real = File.realpath(path)
      File.basename(real) == "switchboard" && File.file?(File.expand_path("../lib/switchboard.rb", File.dirname(real)))
    rescue SystemCallError
      false
    end

    # The running version against what `upgrade` would fetch: release tags for Homebrew
    # (bounded, LatestRelease::DEADLINE, so offline it says so), else the branch followed.
    def doctor_version
      # Only a Homebrew install follows release tags; a clone and --HEAD follow a branch.
      unless (method = Upgrade.install_method) == :brew
        follows = method == :clone ? "your clone's branch" : "main (--HEAD)"
        puts row(true, "switchboard #{VERSION} — follows #{follows}; `switchboard upgrade` pulls it")
        return
      end

      latest = LatestRelease.latest
      if latest.nil?
        puts "  #{Marks.note} switchboard #{VERSION} — couldn't check for a newer release (offline?)"
      elsif LatestRelease.compare(latest, VERSION).positive?
        puts "  #{Marks.note} switchboard #{latest} is available (you have #{VERSION}) — `switchboard upgrade`"
      else
        puts row(true, "switchboard #{VERSION} (latest)")
      end
    end

    # The shared reporter script, read the way `upgrade` reads it (HookFile.script_state).
    def doctor_reporter
      script = HookFile.script_path
      case HookFile.script_state
      when :current then puts row(true, "agent-state reporter: #{script}")
      when :stale
        # Another binary's SCRIPT may differ from the installed one's; only that one can judge.
        puts(Installer.installed_bin? ? "  #{Marks.note} agent-state reporter is from another release — `switchboard upgrade`" : "  #{Marks.note} agent-state reporter: #{script}")
      else
        if Installer.reporter_needed?
          puts row(false, "agent-state reporter missing (#{script}) — hooked agents can't report; `switchboard upgrade`")
        else
          puts "  #{Marks.note} agent-state reporter not materialized yet (created on first worktree/enable-hooks)"
        end
      end
    end

    # ✓/✗ status line shared by the doctor checks.
    def row(ok, msg)
      format("  %s %s", ok ? Marks.ok : Marks.bad, msg)
    end

    # Some setups launch codex with the trust bypass in their session_command, never
    # approving in /hooks — for them N/M < total is expected, not dead dots. Only when EVERY
    # codex-launching command (global or a project's) bypasses: one bypassing project must
    # not hide the warning for the others.
    def codex_bypasses_trust?(config)
      cmds = ([config.session_command] + config.projects.map { |p| p["session_command"] }).map(&:to_s)
      codex = cmds.select { |cmd| cmd.match?(/(?:\A|[\s\/;&|])codex(?:\s|\z)/) }
      codex.any? && codex.all? { |cmd| cmd.include?("--dangerously-bypass-hook-trust") }
    end

    # Report the materialized reporter, then claude (per-worktree) and codex (global)
    # status. A present hook file/block isn't proof the agent runs it — Codex needs a
    # one-time `/hooks` trust — so a bare "enabled" line would be false confidence.
    def doctor_hooks(config, index = nil)
      doctor_reporter
      here = Model.hook_root(Dir.pwd, config: config)
      if here && (w = (index || workspace_index(config))[Paths.real_or_self(here)])
        at = " (#{w.primary ? w.project : "#{w.project}/#{w.display_name}"})"
      end
      AgentHooks::ADAPTERS.each do |adapter| # claude, per-worktree
        next unless here # the codex block below is global, so it reports from any shell

        # Present isn't enough: hooks written by an older release miss its new entries. Only
        # the installed binary can judge that: hooks call back into the binary that wrote them.
        if adapter.unreadable?(here)
          puts row(false, "#{adapter.label} hooks here#{at}: can't read #{adapter.settings_path(here)}")
        elsif adapter.unparseable?(here) # ours or not: enable-hooks refuses either
          puts row(false, "#{adapter.label} hooks here#{at}: #{adapter.corrupt_reason(here)} — fix it, then `switchboard enable-hooks`")
        elsif !adapter.enabled?(here)
          puts "  #{Marks.note} #{adapter.label} hooks off here#{at} — `switchboard enable-hooks`"
        elsif !Installer.installed_bin?
          puts "  #{Marks.note} #{adapter.label} hooks here#{at}: #{adapter.settings_path(here)} (run the installed `switchboard doctor` to check they're current)"
        elsif adapter.current?(here)
          puts "  #{Marks.ok} #{adapter.label} hooks here#{at}: #{adapter.settings_path(here)}"
        elsif Installer.configured_worktrees.any? { |wt| File.identical?(wt, here) }
          puts "  #{Marks.note} #{adapter.label} hooks here#{at} are out of date — `switchboard upgrade` (or `switchboard enable-hooks`)"
        else # upgrade only refreshes configured projects
          puts "  #{Marks.note} #{adapter.label} hooks here#{at} are out of date — `switchboard enable-hooks` (not a configured project, so `upgrade` skips it)"
        end
      end

      if CodexHook.installed? # codex, global
        trusted, total = CodexHook.trust_status
        state = CodexHook.block_state
        if state == :collision
          puts "  #{Marks.alert} codex hooks (global): #{CodexHook.config_path} already has its own [hooks] config " \
               "outside switchboard's block — two [hooks] tables are invalid TOML; merge yours into one place"
        elsif state == :unsafe
          puts "  #{Marks.alert} codex hooks (global): #{CodexHook.config_path} — can't be rewritten safely: " \
               "#{CodexHook::UNSAFE_ADVICE} `switchboard install`"
        elsif state == :stale
          puts "  #{Marks.alert} codex hooks (global): #{CodexHook.config_path} — the block doesn't match what this " \
               "switchboard (#{CodexHook.bin}) writes — re-run `switchboard install` " \
               "from the install you use, then trust the hooks in codex `/hooks`"
        elsif trusted == total
          puts "  #{Marks.ok} codex hooks (global): #{CodexHook.config_path} — #{trusted}/#{total} trusted"
        elsif codex_bypasses_trust?(config)
          puts "  #{Marks.ok} codex hooks (global): #{CodexHook.config_path} — #{trusted}/#{total} trusted, " \
               "but your session_command runs codex with --dangerously-bypass-hook-trust, so they run anyway"
        else
          puts "  #{Marks.alert} codex hooks (global): #{CodexHook.config_path} — #{trusted}/#{total} trusted"
          puts "      codex never runs an untrusted hook, so its dots won't move — run `/hooks` in codex and trust " \
               "the switchboard hooks (or start codex with --dangerously-bypass-hook-trust)"
        end
      else
        # From a home shell this would nag everyone who declined it at install.
        puts "  #{Marks.note} codex hooks (global) not installed — `switchboard install --codex-hooks`" if here
      end
    end
  end
end
