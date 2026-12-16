# frozen_string_literal: true

require "yaml"
require "fileutils"
require "shellwords"
require "timeout"
require_relative "support/paths"

module Switchboard
  # Command dispatch. The sidebar is the one navigator: the bare command (and
  # the tmux key bound to `toggle-sidebar`) shows/hides it; the rest is the
  # config/worktree management surface.
  module CLI
    module_function

    def run(argv)
      case argv.first
      when nil                 then start
      when "toggle-sidebar"    then toggle_sidebar
      when "home"              then Tmux.go_home
      when "install"           then (code = install(argv.drop(1))).zero? || exit(code)
      when "uninstall"         then (code = uninstall(argv.drop(1))).zero? || exit(code)
      when "login-item"        then exit(login_item(argv.drop(1)))
      when "boot"              then exit(boot(argv.drop(1)))
      when "upgrade"           then exit(1) unless Upgrade.run(argv.drop(1))
      when "init"              then init
      when "config", "edit"    then edit_config
      when "add"               then exit_on_failure(add_project(argv.drop(1)))
      when "remove", "rm"      then exit_on_failure(remove_project(argv.drop(1)))
      when "clone"             then exit_on_failure(clone_project(argv.drop(1)))
      when "create"            then exit_on_failure(create_project(argv.drop(1)))
      when "refresh"           then refresh(*refresh_args(argv))
      when "reap-worktree"     then reap_worktree(argv[1], argv[2], argv[3], force_branch: argv[4] == "--force-branch",
                                                  branches: WorkspaceBranches.from_args(argv),
                                                  folder: argv.include?(Workspaces::FOLDER_REAP), files_approved: argv.include?(Workspaces::FILES_APPROVED))
      when "new"               then exit(1) unless new_workspace(argv.drop(1))
      when "projects"          then exit(1) unless list_projects(argv.drop(1))
      when "create-workspace"  then create_workspace(argv[1])
      when "check-update"      then check_update
      when "open-link-worker"  then exit(OpenLink.run(argv.drop(1)))
      when "launch"            then exit(launch(argv[1]))
      when "enable-hooks"      then exit(1) if enable_hooks(argv[1]) == false
      when "disable-hooks"     then exit(1) if disable_hooks(argv[1]) == false
      when "rename"            then exit(1) unless rename(argv[1])
      when "path"              then path(argv[1])
      when "name"              then workspace_name(argv[1])
      when "delete"            then exit(delete(argv.drop(1)))
      when "rename-nudge"      then HookCommands.rename_nudge(argv.drop(1))
      when "sync-session-name" then sync_session_name(argv[1], argv[2])
      when "restart-stale"     then exit(restart_stale(argv.drop(1)))
      when "restart-stale-worker" then restart_stale_worker
      when "monitoring"        then monitoring(argv[1], argv[2])
      when "monitoring-nudge"  then HookCommands.monitoring_nudge(argv.drop(1))
      when "resume-check"      then resume_check(argv[1], argv[2])
      when "resume-all"        then exit(resume_all(argv.drop(1)))
      when "note-live"         then Restore.note_live_now(config)
      when "sound"             then play_sound(argv[1])
      when "sidebar"           then argv[1] == "--check" ? exit(Sidebar.check ? 0 : 1) : Sidebar.run
      when "tank"              then exit(Tank.main(argv.drop(1)))
      when "reload-sidebars"   then reload_sidebars
      when "poke-sidebar"      then Tmux.poke_current_sidebar
      when "reload-config"     then reload_config_poke(argv[1])
      when "sidebar-sync"      then Tmux.sidebar_sync(argv[1])
      when "poke-window"       then Tmux.poke_window(argv[1])
      when "tmux-bind"         then Installer.apply_keybindings
      when "prune"             then prune(argv.drop(1))
      when "sandbox"           then Sandbox.run
      when "quit"              then quit
      when "doctor"            then exit(doctor(argv.drop(1)))
      when "__lan-probe"       then exit(lan_probe)
      when "version", "-v", "--version" then puts("switchboard #{VERSION}")
      when "help", "-h", "--help"       then help
      else
        warn "unknown command: #{argv.first}"
        help
        exit 1
      end
    end

    def config
      @config ||= Config.new
    end

    # Bare `switchboard` — the one command to start or reach switchboard from
    # anywhere. From a plain shell it bootstraps the home session and attaches
    # (go_home execs the attach when TMUX is unset), so launching is a single
    # command with no manual `tmux` first and no key to remember. Already inside
    # tmux it just toggles the sidebar (summon or dismiss, session-wide), like the key.
    def start
      ENV["TMUX"] ? Tmux.toggle_sidebar : (lan_wait_hint || Tmux.go_home)
    end

    # A server started from this terminal while start at login is still waiting on the Local
    # Network prompt keeps the terminal's access for its whole life, so say so first.
    def lan_wait_hint
      rec = BootStatus.last_login
      return nil unless rec && rec["outcome"] == "starting" && rec.dig("lan", "outcome") == "waiting" && Time.now.to_i - rec["at"].to_i < 60

      warn "start at login is still checking Local Network; answer the prompt on this Mac's screen or wait a few seconds, " \
           "so your sessions start under Switchboard (a server started now keeps this terminal's access)"
      nil
    end

    # Summon or dismiss the sidebar session-wide (direction read from the current
    # window) — the bound tmux key (`toggle-sidebar`) lands here. Outside tmux
    # there's no pane to toggle; run
    # bare `switchboard` to start one instead, rather than fail silently.
    def toggle_sidebar
      return warn("switchboard toggle-sidebar runs inside tmux — run `switchboard` to start a session") unless ENV["TMUX"]

      Tmux.toggle_sidebar
    end

    # Stand switchboard up from a fresh clone: PATH symlink + tmux wiring + an
    # empty config. `--no-tmux` skips the tmux.conf edit; `--print-tmux` prints
    # the line instead of writing it; `--tmux-conf PATH` targets a specific conf.
    INSTALL_FLAGS = %w[--no-tmux --print-tmux --codex-hooks --no-codex-hooks --at-login --no-launcher].freeze

    # Exit code. Every flag is checked before anything is touched: a typo never installs
    # (or uninstalls) something other than what was asked.
    def install(args)
      return 2 if unknown_flags?("install", args, INSTALL_FLAGS, "switchboard install [--at-login [--no-launcher]] [--no-tmux] [--print-tmux] " \
                                                                 "[--tmux-conf <file>] [--codex-hooks|--no-codex-hooks]")
      if args.include?("--no-launcher") && !args.include?("--at-login")
        warn "[unknown-flag] install's --no-launcher goes with --at-login; changed: nothing; fix: switchboard install --at-login --no-launcher " \
             "(reference-cli.md#start-at-login-unknown-flag)"
        return 2
      end

      ok = Installer.install(
        no_tmux: args.include?("--no-tmux"),
        print_tmux: args.include?("--print-tmux"),
        conf: flag_value(args, "--tmux-conf"),
        codex_hooks: codex_hooks_flag(args)
      )
      login = args.include?("--at-login") ? login_item_on("the rest of install completed; only start at login was skipped", launcher: args.include?("--no-launcher") ? false : nil) : 0
      ok == false || login != 0 ? 1 : 0
    end

    # `--tmux-conf <file>` takes the next word; anything else not in `known` is refused.
    def unknown_flags?(verb, args, known, usage)
      words = args.each_with_index.reject { |a, i| known.include?(a) || a == "--tmux-conf" || (i.positive? && args[i - 1] == "--tmux-conf") }
      return false if words.empty? && (!args.include?("--tmux-conf") || flag_value(args, "--tmux-conf"))

      bad = words.map(&:first)
      bad = ["--tmux-conf (with no file)"] if bad.empty?
      warn "[unknown-flag] #{verb} doesn't take #{bad.join(' ')}; changed: nothing; fix: #{usage} (reference-cli.md#start-at-login-unknown-flag)"
      true
    end

    # `login-item on|off|status`: switchboard starting at login (macOS). `on` keeps an item's
    # opt-out unless --launcher says otherwise.
    def login_item(args)
      case args
      when ["on"] then login_item_on("nothing")
      when %w[on --launcher] then login_item_on("nothing", launcher: true)
      when %w[on --no-launcher] then login_item_on("nothing", launcher: false)
      when ["off"]
        _code, lines = LoginItem.off
        lines.each { |l| puts l }
        0
      when ["status"], []
        puts login_item_status_line
        0
      else
        warn "[unknown-flag] login-item doesn't take #{args.join(' ')}; changed: nothing; fix: switchboard login-item " \
             "on [--launcher|--no-launcher]|off|status (reference-cli.md#start-at-login-unknown-flag)"
        2
      end
    end

    def login_item_on(changed_on_refusal, launcher: nil)
      code, lines, problems, changed, nonce = LoginItem.on(config, launcher: launcher)
      lines.each { |l| puts l }
      problems.each { |p| warn LoginItem.line(p, changed_on(p, changed_on_refusal)) }
      return code unless code.zero?

      if nonce
        code, ready_out, ready_err = LoginItem.await_ready(nonce)
        ready_out.each { |l| puts l }
        ready_err.each { |l| warn l }
        return code unless code.zero?
      end
      puts LoginItem.macos_chain_note if changed
      puts "Check it with `switchboard doctor`."
      0
    end

    def changed_on(problem, refusal)
      { "login-item-load-failed" => "the item is written", "launcher-missing" => "the item is written in today's shape" }
        .fetch(problem.token, refusal)
    end

    def login_item_status_line
      state = LoginItem.status
      what = { absent: "off", loaded: "on (loaded; starts switchboard at login)", not_loaded: "on, but not loaded yet (loads at your next login)",
               disabled: "switched off in System Settings > General > Login Items" }.fetch(state)
      boot = BootStatus.last_login
      last = boot ? "; last start at login #{Time.at(boot['at'].to_i).strftime('%b %-d %H:%M')}: #{boot['outcome']}" : ""
      drift = state == :loaded && LoginItem.loaded_current? == :stale ? login_item_drift : ""
      "login item: #{what}#{"; #{login_item_shape}" unless state == :absent}#{drift}#{last unless state == :absent}"
    end

    def login_item_drift
      return "; launchd still runs an older copy of it (`switchboard login-item on` reloads it)" unless LoginItem.hold_state == :live

      "; the file changed and loads at your next login (`switchboard login-item on` reloads it now, but #{LoginItem::RELOAD_COST})"
    end

    def login_item_shape
      { launcher: "through Switchboard.app (Local Network access)",
        old: "today's shape, without Local Network access (`switchboard upgrade` moves it onto Switchboard.app)",
        opted_out: "without Switchboard.app (opted out with --no-launcher)",
        missing: "without Local Network access: Switchboard.app is missing at " \
                 "#{File.join(Installer.repo_root, 'launcher', LoginItem::LAUNCHER_SUFFIX)} (brew reinstall wvmitchell/switchboard/switchboard)" }
        .fetch(LoginItem.shape, "unreadable")
    end

    # `doctor [--lan]`: --lan also tests Local Network from inside the tmux server, which can
    # make macOS ask the app that started it, so plain doctor never does.
    def doctor(args)
      unless (args - ["--lan"]).empty?
        warn "[unknown-flag] doctor doesn't take #{(args - ['--lan']).join(' ')}; changed: nothing; fix: switchboard doctor [--lan] " \
             "(reference-cli.md#doctor---lan)"
        return 2
      end

      Doctor.run(config, lan: args.include?("--lan"))
    end

    # Hidden: run by doctor inside the tmux server. Prints one word: 0 (sent), an errno, or
    # offline. Stops itself so a client that gave up can't leave it running.
    def lan_probe
      result = Timeout.timeout(3) { LanProbe.check(budget: 1.0) }
      puts(result["outcome"] == "offline" ? "offline" : (result["errno"] || result["outcome"]).to_s)
      0
    rescue Timeout::Error
      puts "timeout"
      0
    end

    # `boot [--from-login-item]`: start without attaching. The flag is the plist's, saying who ran it.
    def boot(args)
      unless (args - [LoginItem::ORIGIN_FLAG]).empty?
        warn "[unknown-flag] boot doesn't take #{(args - [LoginItem::ORIGIN_FLAG]).join(' ')}; changed: nothing; fix: switchboard boot " \
             "(reference-cli.md#start-at-login-unknown-flag)"
        return 2
      end

      Boot.run(origin: args.include?(LoginItem::ORIGIN_FLAG) ? :login_item : :manual)
    end

    # --codex-hooks ⇒ yes, --no-codex-hooks ⇒ skip, neither ⇒ prompt (Installer decides).
    # The opt-OUT wins if both are passed — never silently write global config on a
    # contradictory invocation.
    def codex_hooks_flag(args)
      return false if args.include?("--no-codex-hooks")
      return true if args.include?("--codex-hooks")

      nil
    end

    def uninstall(args)
      return 2 if unknown_flags?("uninstall", args, [], "switchboard uninstall [--tmux-conf <file>]")

      Installer.uninstall(conf: flag_value(args, "--tmux-conf")) ? 0 : 1
    end

    # Value following a `--flag` in args, or nil.
    def flag_value(args, name)
      i = args.index(name)
      i && args[i + 1]
    end

    # Re-fetch PR badges. With a name, just that project; otherwise all. After
    # fetching, redraw the sidebar (the sidebar passes its own pane via --poke; a
    # hand-run refresh inside tmux pokes the current window's sidebar). The
    # sidebar fires this detached, so the gh call stays off the UI thread.
    def refresh(name = nil, poke_pane = nil)
      projects = name ? config.projects.select { |p| p["name"] == name } : config.projects
      projects.each do |p|
        next if WorkspaceList.folder?(p["path"], p["kind"]) # no git, no PRs

        Pr.refresh(p["name"], p["path"], branch_limit: config.max_branch_history) if Dir.exist?(p["path"])
      end
      poke_after(poke_pane)
    end

    # Background worktree reaper (issue: delete hang). `Sidebar#delete` hides the row
    # via a PendingDelete marker and spawns this DETACHED so the slow `git worktree
    # remove` (an inline rm -rf of node_modules et al.) never blocks the input loop.
    # We daemonize FIRST — Process.daemon setsids into a new session with no
    # controlling terminal, the only thing that survives the pane-teardown SIGHUP when
    # the caller kills its own session (deleting the workspace you're in). Then the
    # removal core clears the marker and repaints every pane from git truth.
    def reap_worktree(repo, path, branch, force_branch: false, branches: nil, folder: false, files_approved: false)
      return unless repo && path

      Process.daemon(true, true) # new session, no ctty; keep the already-/dev/null'd stdio
      return reap_folder!(repo, path, files_approved: files_approved) if folder

      reap_worktree!(repo, path, branch, force_branch: force_branch, branches: branches)
    end

    # A folder session's reap. One that stays (files appeared, a linked checkout) comes back
    # to the tree, and tmux says why: its session is already closed.
    def reap_folder!(repo, path, files_approved: false)
      name = Worktree.new(project: "", path: path).display_name # before the delete forgets it
      why = Workspaces.remove_folder!(repo, path, files_approved: files_approved)
      PendingDelete.clear(path)
      Tmux.broadcast_warm
      Tmux.notify_everyone("switchboard: kept #{name} (#{why}); its session is closed", display_time: Tmux.display_time) if why
    rescue StandardError
      PendingDelete.clear(path)
      nil
    end

    # Background update check (#47; a visible sidebar spawns it when the cache is
    # stale). Daemonized FIRST, so it has no controlling terminal: nothing it runs (git,
    # ssh, a credential helper) can open /dev/tty and prompt into the sidebar pane.
    def check_update
      return if UpdateCheck.disabled_by_env?

      Process.daemon(true, true)
      UpdateCheck.run_child
    rescue StandardError
      nil
    end

    # Every running sidebar swaps in its own binary's current code (#48): what `upgrade`
    # does at the end, by hand — inside `switchboard sandbox`, after editing sidebar code.
    # Any binary may run it: each sidebar re-execs its OWN SWITCHBOARD_BIN, so this can't
    # repoint one at another checkout.
    def reload_sidebars
      counts = CodeReload.reload_all
      return puts("no tmux server running — no sidebars to reload") unless counts

      lines = CodeReload.describe(counts) + HomeTank.describe(HomeTank.respawn_tanks(config: config))
      puts(lines.empty? ? "no sidebars running" : lines.map(&:last))
    end

    # Background dispatch worker (Sidebar#create spawns it). Daemonized like the reaper:
    # setsid'd away from the sidebar's session, so closing that pane mid-build can't
    # SIGHUP it. TMUX stays in the env, which the worker needs to size the session.
    def create_workspace(id)
      return unless id

      Process.daemon(true, true)
      Creator.work(config, id)
    rescue StandardError
      nil
    end

    # Session-name worker (Rename.perform spawns it, inside tmux only). Daemonized like
    # the reaper so the pane that ran the rename can close under it; it may wait up to
    # SessionName::CEILING for a safe moment to type.
    def sync_session_name(dest, name)
      return unless dest && name
      # Typing into panes is only for a switchboard workspace — not a parent dir (which
      # would reach every Claude under it) or anything else this public verb is handed.
      wt = Model.workspace_at(config, dest)
      return unless wt && !wt.primary && Paths.real_or_nil(wt.path) == Paths.real_or_nil(dest)

      Process.daemon(true, true)
      Dir.chdir("/") # it may wait an hour: never sit in the workspace a delete is about to check
      SessionName.work(dest, name)
    rescue StandardError
      nil
    end

    # `switchboard restart-stale`: restart the Claude sessions still on an older binary than
    # the one installed (Restart). Plans and prints here, then hands the typing to a detached
    # worker and returns. Exit codes are a contract the security monitor reads: 0 done or
    # handed off, 2 usage, 3 couldn't plan, 4 the worker didn't start.
    RESTART_USAGE = "usage: switchboard restart-stale [-n|--dry-run] [--all] | --status [--check] | --stop"

    def restart_stale(args)
      opts = restart_args(args) or return (warn(RESTART_USAGE) || 2)
      return restart_status(check: opts[:check]) if opts[:status]
      return restart_stop if opts[:stop]

      plan = Restart.plan(Doctor.workspace_index(config), all: opts[:all])
      case plan.error
      when :sessions_unreadable
        return warn("restart-stale: [sessions-unreadable] couldn't read Claude's sessions files in " \
                    "#{Paths.home_relative(ClaudeSessions.sessions_dir)}; nothing was planned") || 3
      when :tmux_unreadable then return warn("restart-stale: [tmux-unreadable] couldn't list tmux panes; nothing was planned") || 3
      end

      restart_listing(plan, all: opts[:all]).each { |l| puts l }
      owed = plan.owed
      if opts[:dry_run]
        puts owed.empty? ? restart_nothing(plan) : "restart-stale: would restart #{owed.size} session(s) (dry run)"
        return 0
      end

      plan.skipped.each { |e| Restart::Outcome.record(e, e.reason) }
      return puts(restart_nothing(plan)) || 0 if owed.empty?

      socket = Restart::Requests.socket
      request = Restart::Requests.write(socket, all: opts[:all], initiator: ClaudeSessions.ancestor)
      result, cause = request ? Restart::Worker.hand_off(socket, request, spawn: -> { spawn_restart_worker }) : [:failed, "couldn't write its request"]
      if result == :failed
        FileUtils.rm_f(request) if request # never left for a later run to pick up (its --all with it)
        warn "restart-stale: [worker-failed] the restart worker didn't start: #{cause}"
        return 4
      end
      puts "restart-stale: restarting #{owed.size} session(s) in the background [#{result}]; follow with --status"
      0
    end

    def restart_args(args)
      opts = {}
      args.each do |a|
        key = { "-n" => :dry_run, "--dry-run" => :dry_run, "--all" => :all, "--status" => :status,
                "--check" => :check, "--stop" => :stop }[a] or return nil
        opts[key] = true
      end
      return nil if opts[:check] && !opts[:status]
      return nil if (opts[:status] || opts[:stop]) && (opts.keys - %i[status check stop]).any?
      return nil if opts[:status] && opts[:stop]

      opts
    end

    # One line per session the plan found something to say about.
    def restart_listing(plan, all:)
      lines = plan.owed.map do |e|
        rc = e.rc ? " (Remote Control on: turned off for its restart, then back on)" : ""
        "  #{e.label} (pane #{e.pane}): #{e.running} → #{e.target}#{rc}"
      end
      lines += plan.skipped.map do |e|
        what, fix = Restart::Outcome::KINDS.fetch(e.reason.to_s)
        "  #{e.label}: [#{e.reason.to_s.tr('_', '-')}] #{what}; #{fix}"
      end
      lines << "  #{plan.outside} more Claude session(s) outside workspaces (use --all)" if plan.outside.positive? && !all
      lines += plan.unverified.to_a.map do |e|
        "  #{e.label}: on #{e.running}, the newest installed; its own launcher couldn't be checked (#{Restart::BY_HAND} if its footer says an update is installed)"
      end
      if plan.elsewhere.to_i.positive?
        lines << "  #{plan.elsewhere} stale session(s) in another tmux server's panes (run restart-stale from that server)"
      end
      lines
    end

    def restart_nothing(plan)
      on = plan.targets.empty? ? "" : " on #{plan.targets.join(', ')}"
      "restart-stale: nothing to restart (#{plan.current} session(s)#{on})"
    end

    def restart_status(check:)
      st = Restart::Worker.running(Restart::Requests.socket)
      if st
        rows = Array(st["sessions"])
        puts "restart-stale: restarting #{rows.size} session(s) (worker #{st['pid']}, switchboard #{st['version']})"
        rows.each do |r|
          wait = r["since"] ? ", #{humanize_secs(Time.now.to_i - r['since'])} so far, gives up in #{humanize_secs(r['deadline'] - Time.now.to_i)}" : ""
          puts "  #{r['label']} (pane #{r['pane']}): #{r['running']} → #{r['target']} — #{r['step']}#{wait}"
        end
      else
        puts "restart-stale: no restart running"
      end
      outcomes = Restart::Outcome.live
      outcomes.each { |o| puts "  #{Restart::Outcome.line(o)}" }
      orphans = Restart::RemoteControl.orphans
      orphans.each { |row| puts "  #{Restart::RemoteControl.orphan_line(row)}" }
      check && (outcomes.any? || orphans.any?) ? 1 : 0
    end

    def restart_stop
      st = Restart::Worker.running(Restart::Requests.socket)
      return puts("restart-stale: no restart running") || 0 unless st
      # A reused pid is never signalled: only the worker's own pid and start time.
      return puts("restart-stale: couldn't confirm the worker is still pid #{st['pid']}; nothing signalled") || 1 unless ProcessIdentity.same?(st["pid"], st["proc_start"])

      Process.kill("TERM", st["pid"])
      puts "restart-stale: stopping the worker (pid #{st['pid']}); it finishes the key it's on"
      0
    rescue Errno::ESRCH, Errno::EPERM
      puts "restart-stale: no restart running"
      0
    end

    def humanize_secs(secs)
      secs = [secs.to_i, 0].max
      secs < 120 ? "#{secs}s" : "#{secs / 60}m"
    end

    # Detached like the rename worker: the pane that ran restart-stale (often a monitor's
    # Bash tool call) can return under it.
    def spawn_restart_worker
      bin = ENV["SWITCHBOARD_BIN"] or return false
      Process.detach(Process.spawn(bin, "restart-stale-worker", pgroup: true, in: File::NULL, out: File::NULL, err: File::NULL))
      true
    rescue SystemCallError
      false
    end

    def restart_stale_worker
      Process.daemon(true, true)
      Dir.chdir("/")
      %w[TERM INT].each { |sig| trap(sig) { Restart::Worker.stop! } }
      Restart::Worker.run(Restart::Requests.socket, workspaces: -> { Doctor.workspace_index(Config.new) })
    rescue StandardError
      nil
    end

    # `switchboard new <project|.> ["task" | -]`: the sidebar's `n` from the command line,
    # so an agent can start another workspace (same project or another one) when the user
    # asks. Same pipeline: reserve + record, detached worker, broadcast; returns at once and
    # the sidebar chimes. Everything is checked BEFORE a record exists, and every doubt is a
    # refusal: nobody watches the pane this lands in. Never targets an existing workspace
    # (reserve only hands out fresh paths). True on dispatch.
    def new_workspace(args, stdin: $stdin)
      target, task_arg, err = DispatchArgs.parse(args)
      return warn(err) if err

      task = task_arg.to_s # never $SWITCHBOARD_TASK: a dispatched agent's shell carries its own
      if task_arg == "-"
        task, err = DispatchArgs.read_stdin(stdin)
        return warn(err) if err
      end
      err = DispatchArgs.task_error(task)
      return warn(err) if err

      task = task.dup.force_encoding(Encoding::UTF_8) # valid now; a C-locale ARGV is tagged binary

      return warn(config.load_error_message) if config.load_error
      here = Model.workspace_at(config)&.project
      project = dispatch_target(target, here) or return false
      # $TMUX names the server the record and the session belong to; without it the
      # worker would start a headless server nobody is attached to.
      return warn("run this inside tmux: switchboard dispatches onto the tmux server you're on") if ENV["TMUX"].to_s.empty?

      unless task.empty?
        _cmd, note = Creator.agent_command(config.session_command_for(project), task)
        return warn(note) if note # the launcher would drop the brief in a pane nobody's watching
      end

      rec = begin
        Creator.dispatch(config, project, task, brief_from: ("cli" unless task.empty?), via: "cli") # no brief, nothing to label
      rescue SystemCallError, IOError
        nil
      end
      return warn("no free workspace name — try again") if rec == :no_name
      return warn("couldn't record the dispatch") unless rec.is_a?(Hash)
      return warn(Creator::SPAWN_FAILED) unless Creator.spawn_worker(rec["id"])

      Tmux.broadcast_warm
      announce_dispatch(rec, project, here)
      true
    end

    # `.` is the project the cwd is in; anything else is a registered name. Never guessed.
    def dispatch_target(target, here)
      names = config.projects.map { |p| p["name"] }
      if target == "."
        return here if here

        kind, folder = Model.resolve(config, Dir.pwd)
        if kind == :inside # a folder project's own folder is no workspace, so `.` can't say which
          return warn(%(#{folder['name']} is a folder project: name it — switchboard new #{Shellwords.escape(folder['name'])} "<task>"))
        end
        return warn("not inside a registered project — name one: #{names.join(', ')}")
      end
      return target if names.include?(target)

      warn(%(unknown project "#{target}" — registered: #{names.join(', ')}))
    end

    # Judged by where the caller IS, not how the target was spelled, so a same- vs
    # cross-project dispatch can't be misread.
    def announce_dispatch(rec, project, here)
      where = if here.nil? then "in #{project}"
              elsif here == project then "in this project (#{project})"
              else "in ANOTHER project (#{project}, you're in #{here})"
              end
      puts %(dispatched a new workspace #{where}: "#{rec['name']}" (◌ building))
      puts "  path: #{Paths.home_relative(rec['path'])}"
      puts "  id:   #{rec['id']}"
      puts "  delete: switchboard delete --creation #{rec['id']}"
    end

    # `switchboard projects [--names]`: the registered names `new` accepts, `*` on the one
    # the cwd is in. `--names` is the script form (the marker shifts the table's columns).
    def list_projects(args)
      return warn(config.load_error_message) if config.load_error

      projects = config.projects
      if projects.empty?
        puts "no projects registered — `switchboard add <name> <path>`"
        return true
      end
      if args.include?("--names")
        puts(projects.map { |p| p["name"] })
        return true
      end

      here = Model.workspace_at(config)&.project
      name_w = projects.map { |p| p["name"].length }.max
      paths = projects.map { |p| Paths.home_relative(p["path"]) }
      path_w = paths.map(&:length).max
      projects.each_with_index do |p, i|
        mark = p["name"] == here ? "*" : " "
        tail = p["kind"] == "folder" ? "(folder)" : "(base #{p['base_ref']})"
        puts "#{mark} #{p['name'].ljust(name_w)}  #{paths[i].ljust(path_w)}   #{tail}"
      end
      true
    end

    # The one line the worker types into a dispatched workspace's pane.
    def launch(dest)
      return 0 unless dest

      Creator.launch(config, dest)
    end

    # The removal itself, split out so tests exercise it WITHOUT daemonizing (which
    # would detach the test process). `remove_worktree --force` owns all the
    # correctness git already enforces (dirty/submodule, a lock you set, freeing the
    # branch) — it forces past a lock only on our own un-set-up build (`unfinished_at?`).
    # The marker is cleared UNCONDITIONALLY: on success the row is gone from git anyway; on
    # failure the row must REAPPEAR so a delete that didn't take isn't masked. broadcast_warm
    # makes every sidebar rebuild from git truth now instead of lagging to its next tick.
    def reap_worktree!(repo, path, branch, force_branch: false, branches: nil)
      Workspaces.remove!(repo, path, branch, force_branch: force_branch, branches: branches)
      PendingDelete.clear(path)
      Tmux.broadcast_warm
    rescue StandardError
      PendingDelete.clear(path) # never leave the row stuck hidden on an unexpected fault
      nil
    end

    # Parse `refresh [name] [--poke PANE]`: the optional project name (first
    # non-flag arg after the subcommand) and the sidebar pane to redraw.
    def refresh_args(argv)
      name = argv[1] unless argv[1].to_s.start_with?("--")
      [name, flag_value(argv, "--poke")]
    end

    # Redraw after a refresh: the explicit pane the sidebar handed us
    # (deterministic, survives navigation) or, for a hand-run refresh inside
    # tmux, the current window's sidebar. A no-op outside tmux / with no sidebar.
    def poke_after(pane)
      if pane && !pane.empty?
        Tmux.poke(pane)
      elsif ENV["TMUX"]
        Tmux.poke_current_sidebar
      end
    end

    # Reconcile sb/ sessions against the worktrees git has, killing the orphans a
    # deleted/moved/crashed worktree left behind. `--dry-run`/`-n` only reports.
    # No tmux-guard: this talks to the tmux *server*, so cleaning stale sessions
    # from a plain shell (the usual recovery context) must work.
    def prune(args)
      dry = args.include?("--dry-run") || args.include?("-n")
      report = Reconcile.prune(config, dry_run: dry)
      reaped = Reconcile.reap_sidebars(dry_run: dry)
      puts prune_summary(report, reaped, dry, Leftovers.clear(config, dry_run: dry))
    end

    # Format a reconcile report for a human. Distinguishes "couldn't reach tmux"
    # from "nothing orphaned" so a failed shell-out never reads as success, and
    # (dry run) ends with the next step. (doctor's orphan line reuses the same
    # Reconcile.prune Report, but formats its own row — not this method.) `reaped`
    # is the orphaned-sidebar-process pids prune also cleared — a separate axis from
    # the session orphans (process-with-no-pane vs session-with-no-worktree), so it
    # gets its own appended line and never suppresses the session summary.
    def prune_summary(report, reaped, dry, leftovers = {})
      [session_prune_summary(report, dry), sidebar_reap_summary(reaped, dry), names_prune_summary(report.names, dry),
       leftovers_prune_summary(leftovers, dry)].compact.join("\n")
    end

    def session_prune_summary(report, dry)
      return "no tmux server — sessions not reconciled" unless report.reachable
      return "no sb/ sessions found" if report.sb_count.zero?
      return "#{report.sb_count} sb/ session(s), none orphaned" if report.orphans.empty?

      verb = dry ? "would kill" : "killed"
      lines = ["#{verb} #{report.orphans.size} orphaned session(s):", *report.orphans.map { |n| "  #{n}" }]
      lines << "run `switchboard prune` to remove these" if dry
      lines.join("\n")
    end

    # nil (no line) when nothing was orphaned, so a clean run reads as just the
    # session summary.
    def sidebar_reap_summary(reaped, dry)
      return if reaped.empty?

      "#{dry ? 'would reap' : 'reaped'} #{reaped.size} orphaned sidebar process(es)"
    end

    # Stored names whose folder has been gone long enough to drop (see Reconcile.prune_names).
    def names_prune_summary(dropped, dry)
      return unless dropped&.positive?

      "#{dry ? 'would drop' : 'dropped'} #{dropped} stored name(s) for workspaces gone #{Names::MISSING_TTL / 86_400} days"
    end

    # Files deleted workspaces left in switchboard's stores (Leftovers), by store.
    def leftovers_prune_summary(counts, dry)
      counts = counts.reject { |_, n| n.zero? }
      return if counts.empty?

      "#{dry ? 'would clear' : 'cleared'} #{counts.values.sum} leftover file(s) from deleted workspaces (#{Leftovers.breakdown(counts)})"
    end

    # Tear down switchboard: kill every sb/ session, the one you're in last (so
    # it never orphans the others). Like prune, works outside tmux.
    def quit
      will, wont = Workspaces.prepare_quit(config)
      # Before the kill: the pane running this may be one of the sessions.
      puts "#{will} agent#{'s' unless will == 1} will resume the next time switchboard starts (resume_on_restart)" if will.positive?
      wont.each { |wt, code| puts "  #{wt.project}/#{wt.display_name} won't: #{Resume.describe(code)}" unless code == :no_record }
      $stdout.flush
      killed = Workspaces.quit_all
      puts(killed.empty? ? "no switchboard sessions to close" : "closed #{killed.size} switchboard session(s)")
    end

    RESUME_ALL_FLAGS = %w[--dry-run --no-wait].freeze
    RESUME_ALL_STARTERS = { "sidebar" => :sidebar, "boot" => :booted }.freeze

    # `resume-all [--dry-run] [--no-wait]`. `--started-by=sidebar|boot` is private: who
    # started the run decides how long it waits for the network (Restore::WAITS).
    def resume_all(args)
      starter = args.filter_map { |a| a.delete_prefix("--started-by=") if a.start_with?("--started-by=") }.last
      unknown = args.reject { |a| RESUME_ALL_FLAGS.include?(a) || a.start_with?("--started-by=") }
      unless unknown.empty? && (starter.nil? || RESUME_ALL_STARTERS.key?(starter))
        warn "[unknown-flag] resume-all doesn't take #{(unknown.empty? ? ["--started-by=#{starter}"] : unknown).join(' ')}; " \
             "changed: nothing; fix: switchboard resume-all [--dry-run] [--no-wait] (reference-cli.md#start-at-login-unknown-flag)"
        return 2
      end

      mode = args.include?("--no-wait") ? :none : RESUME_ALL_STARTERS.fetch(starter, :manual)
      Restore.run(config, dry_run: args.include?("--dry-run"), mode: mode).first
    end

    # `monitoring on [ttl] | off` (bare = status): declare or clear that a background
    # monitor / recurring loop is running in THIS worktree, so the sidebar shows a steady
    # ∞ instead of reading as done/idle. Agent- or human-invoked; resolves the worktree
    # from cwd like the rename nudge. Re-running `on` re-affirms (refreshes the liveness
    # clock) — that's how a live monitor keeps its dot up across cycles; a stopped agent
    # that stops re-affirming lets the marker age out. The optional `ttl` (seconds) sizes
    # that liveness window: a loop slower than the ~10-min default passes its own cadence
    # (e.g. `monitoring on 2400` for a 30-min tick) so the dot doesn't go dark between ticks.
    def monitoring(sub, ttl_arg = nil)
      wt = Model.workspace_at(config)
      if wt.nil? || wt.primary
        puts "not inside a switchboard workspace — nothing to mark"
        return
      end

      leaf = wt.display_name
      case sub
      when "on"
        ttl = Monitoring.positive_int(ttl_arg) # nil => default window; garbage falls back too
        Monitoring.mark(wt.path, ttl: ttl)
        Monitoring.own(wt.path, ClaudeSessions.ancestor)
        Resume.monitoring_on(wt.path)
        Restore.note_seen(wt.path)
        puts "monitoring on#{" (ttl #{ttl}s)" if ttl}: #{leaf}"
      when "off"
        Monitoring.clear(wt.path)
        Resume.monitoring_off(wt.path)
        puts "monitoring off: #{leaf}"
      when "notify"
        # Declared "come look — this cycle surfaced something." Gated to a monitored
        # workspace (the verb lives under `monitoring`, and it's the ONE exception to
        # monitoring's :done suppression). Writes both markers: Attention for the
        # persistent bold (direct, so an away user still gets it), Notify for the
        # announce-gated sound/sparkle the sidebar rings on its next scan. The direct
        # Attention.mark deliberately bypasses the edge's "don't bold the workspace you're
        # viewing" skip (the CLI can't cheaply know the focused pane) — so a notify fired
        # while you're sitting IN this workspace briefly bolds its own row; the viewing
        # sidebar's next reload runs locate and clears it, so it self-heals within a tick.
        if Monitoring.monitored([wt.path]).empty?
          puts "not monitoring — run `monitoring on` first: #{leaf}"
        else
          Attention.mark(wt.path)
          Notify.mark(wt.path)
          puts "monitoring notify: #{leaf}"
        end
      when nil, "status"
        puts "monitoring #{Monitoring.monitored([wt.path]).any? ? 'on' : 'off'}: #{leaf}"
      else
        puts "usage: switchboard monitoring on [ttl_seconds] | off | notify"
      end
    end

    # Internal: a resumed agent's launch check, spawned detached when a workspace opens with a
    # resume (Resume.launched). Prints nothing.
    def resume_check(path, attempt)
      wt = path && Model.workspace_at(config, path)
      Resume.check_launch(wt, attempt.to_s) if wt && !wt.primary
    rescue StandardError
      nil
    end

    # Create an empty config (no projects yet). Add your first project from the
    # sidebar (`a`) or `switchboard add`; `install` runs this for you.
    def init
      if Config.exist?
        puts "config already exists: #{Config.path}"
        return
      end

      Config.scaffold
      puts "wrote #{Config.path}"
      puts "add a project from the sidebar (`a`) or `switchboard add <name> <path>`."
    end

    # Open the config in $EDITOR in the current terminal. The sidebar's `e` opens
    # it in a dedicated pane beside the home tree instead (Sidebar#edit_config); a
    # shell invocation edits right where you typed it — the "edit in place" escape
    # hatch. Scaffolds a minimal stub first so there's always a real file to edit.
    def edit_config
      Config.scaffold
      warn("could not launch editor: #{Editor.command}") unless system("#{Editor.command} #{Shellwords.escape(Config.path)}")
      # DX1: if we're inside tmux, a changed tmux_keys takes effect right away.
      Installer.apply_keybindings(announce: true) if ENV["TMUX"]
    end

    # Run from `e`'s throwaway editor pane after :q (see Sidebar#edit_config):
    # switch the client back to the session `e` was pressed from (origin, if it's
    # still alive), then poke THAT sidebar to re-read config and redraw. Origin
    # blank/home ⇒ poke home in place. A dedicated path (the Ctrl-R poke), so the
    # cheap C-l session-switch poke never re-reads config. No-op outside tmux.
    def reload_config_poke(origin)
      return unless ENV["TMUX"]

      target = origin.to_s.empty? ? Tmux::HOME : origin
      Tmux.switch(target) if target != Tmux.session_of
      Tmux.poke_sidebar_of(target, reload_config: true) ||
        Tmux.poke_sidebar_of(Tmux::HOME, reload_config: true)
      # A `e` edit can add/remove a project too, so poke every OTHER sidebar to
      # re-read the changed config (their rebuild's refresh_config picks it up),
      # not just the origin session we C-r'd above — else the new project only
      # shows in the session you edited from until the others respawn.
      Tmux.broadcast_warm(except: Tmux.window_sidebar_pane(target))
      # DX1/DX2: re-apply tmux_keys so a changed toggle/home takes effect on save
      # (like every other knob), and announce the result so the user sees it.
      Installer.apply_keybindings(announce: true)
    end

    # The project commands (add, clone, create, remove) answer like `delete`: an exit code
    # per refusal class (Registrar::EXIT) and one stderr line an agent can act on.
    REGISTER_USAGE = {
      "add" => "switchboard add <name> <path> [base-ref] | switchboard add <folder-project-path>",
      "clone" => "switchboard clone <git-url> [name]",
      "create" => "switchboard create [--folder] <name>"
    }.freeze

    # Every argument checked before anything is touched: an option this release doesn't
    # know, or one too many, is usage (64), never a name or a base ref.
    # "" would mean "here"; bytes that aren't UTF-8 can't be a name or a URL.
    def unusable_arg?(arg)
      utf8 = arg.dup.force_encoding(Encoding::UTF_8)
      !utf8.valid_encoding? || utf8.strip.empty? || utf8.start_with?("-")
    end

    def project_args(args, max:, flags: [])
      rest = args.dup
      found = flags.select { |f| rest.delete(f) }
      return nil if rest.empty? || rest.size > max || rest.any? { |a| unusable_arg?(a) }

      [rest, found]
    end

    def exit_on_failure(code) = code.zero? || exit(code)

    def register_usage(command, what = "bad arguments")
      report_refusal(Registrar::Refusal.new("usage", what, fix: REGISTER_USAGE.fetch(command)), "register", Registrar::EXIT)
    end

    def report_refusal(err, table, exits)
      warn Deletion.escape("[#{err.token}] #{err}; changed: #{err.changed}; fix: #{err.fix} (reference-cli.md##{table}-#{err.token})")
      exits.fetch(err.token)
    end

    # [entry, err, already] → an exit code, printing the outcome.
    def report_registered(result, verb)
      entry, err, already = result
      return report_refusal(err, "register", Registrar::EXIT) if err

      puts(already ? "ok, #{entry['name']} is already registered -> #{entry['path']}" : "#{verb} #{entry['name']} -> #{entry['path']}")
      0
    end

    # One argument re-adds a folder project's folder (named after it), as `remove` left it.
    def add_project(args)
      parsed, = project_args(args, max: 3)
      return register_usage("add") unless parsed

      name, path, base = parsed
      name, path = nil, name if path.nil? && FolderMarkers.project?(File.expand_path(name))
      return register_usage("add", "a path is required") if path.nil?

      report_registered(Registrar.register(config, path, name: name, base: base), "added")
    end

    # Drop a project from the registry — the CLI twin of the sidebar's `d` on a
    # project row, minus the tmux session teardown (a shell invocation isn't
    # inside a session, and `prune` cleans the leftovers). The repo on disk is
    # untouched; you can re-add it anytime.
    def remove_project(args)
      parsed, = project_args(args, max: 1)
      unless parsed
        return report_refusal(Registrar::Refusal.new("usage", "bad arguments", fix: "switchboard remove <name>"), "remove", Registrar::REMOVE_EXIT)
      end

      name = parsed.first
      _, err = Registrar.unregister(config, name)
      return report_refusal(err, "remove", Registrar::REMOVE_EXIT) if err

      puts "removed #{name} (its repo on disk is untouched)"
      0
    end

    # Clone a repo under `projects_root` and register it (realizes the v2
    # roadmap item). Name defaults to the URL's basename.
    def clone_project(args)
      parsed, = project_args(args, max: 2)
      return register_usage("clone") unless parsed

      url, name = parsed
      report_registered(Registrar.clone(config, url, name: name), "cloned + added")
    end

    # Create a brand-new empty repo under `projects_root` and register it — the
    # CLI twin of the sidebar's add → [n] new. The repo is born with an empty
    # initial commit so `n` (a worktree) works right away.
    # `create --folder <name>` (the flag either side of the name) makes a folder project: no
    # git, its sessions are its subfolders.
    def create_project(args)
      parsed, flags = project_args(args, max: 1, flags: ["--folder"])
      return register_usage("create") unless parsed

      name = parsed.first
      return report_registered(Registrar.create_folder(config, name), "created folder project") if flags.any?

      report_registered(Registrar.create(config, name), "created + added")
    end

    # Wire agent-state hooks into a single worktree's local agent settings
    # (scoped, never global). Defaults to the worktree you're standing in.
    # The CLI reads the config anyway, so a folder project that lost every marker still
    # resolves to it, never to a repo around it. Shared wiring (the reporter every hooked
    # worktree runs, the global codex block) is only replaced by the installed binary; a
    # checkout wires its worktree and says what it left alone. False (exit 1) only when the
    # worktree wasn't wired, or the installed binary's own codex repair was refused.
    def enable_hooks(path = nil)
      target = path || "."
      worktree = Model.hook_root(target, config: config)
      unless worktree
        warn "not inside a git worktree or a folder session: #{File.expand_path(target)} (pass a path)"
        return false
      end

      own = Installer.installed_bin?
      reporter = HookFile.script_path
      had, ran = File.file?(reporter), File.executable?(reporter)
      AgentHooks.enable(worktree, shared: own)
      # current?, not enabled?: an older release's hooks would still read as enabled after a
      # rewrite that failed (an unparseable or unwritable file).
      unless ClaudeHook.current?(worktree)
        Installer.bad "claude hooks not enabled in #{worktree} — fix #{ClaudeHook.settings_path(worktree)}, then re-run"
        return false
      end
      unless own ? HookFile.script_current? : (File.file?(reporter) && File.executable?(reporter))
        Installer.bad Installer.reporter_unwritable
        return false
      end
      puts "enabled agent-state hooks in #{worktree}"
      puts "  reporter: #{reporter}#{reporter_note(had, ran)}"
      puts "  claude: #{ClaudeHook.settings_path(worktree)} — a running claude picks it up on its own"
      enable_codex_hooks(own)
    end

    def reporter_note(had, ran)
      return " — created from #{ENV['SWITCHBOARD_BIN'] || 'switchboard'}" unless had
      return " — kept (another release's, expected from a checkout; the installed switchboard refreshes it)" unless HookFile.script_current?

      ran ? "" : " — permissions repaired"
    end

    # Codex is GLOBAL (one ~/.codex/config.toml block — codex can't see project hooks in
    # linked worktrees). The installed binary re-ensures it if already opted in (self-heal);
    # any other binary leaves it alone, and never fails the worktree it just wired over it.
    def enable_codex_hooks(own)
      path = CodexHook.config_path
      return puts("  codex:  couldn't read #{path} — check its permissions") if File.exist?(path) && !File.readable?(path)
      return puts("  codex:  not enabled — `switchboard install --codex-hooks` adds the global block") unless CodexHook.installed?
      return puts("  codex:  #{path} (global) — not touched inside the sandbox") if ENV["SWITCHBOARD_SANDBOX"]

      unless own
        state = CodexHook.block_state # structural problems only: every block reads stale from here
        if %i[unsafe collision].include?(state)
          Installer.report_codex_install(state, reensure: true, command: Installer.installed_command("install"))
        else
          puts "  codex:  #{path} (global) — left alone: #{Installer.binaries} (its doctor checks it)"
        end
        return nil
      end
      result = CodexHook.install_global(mode: :refresh, replace_reporter: true)
      if result == path
        puts "  codex:  #{path} (global) — run `/hooks` in codex to approve"
      else
        Installer.report_codex_install(result, reensure: true, verb: "enable-hooks") # a refusal must not read as success
        false # …nor exit 0 (claude's hooks above are still wired)
      end
    end

    # The per-worktree opt-out: every new worktree gets the hooks, so this is how one goes
    # without. False (exit 1) when they're still there, since disable swallows a failed write.
    def disable_hooks(path = nil)
      worktree = Model.hook_root(path || ".", config: config) or return warn("not inside a git worktree or a folder session (pass a path)")

      AgentHooks.disable(worktree) # claude, per-worktree
      # disable leaves a file it can't parse or read untouched, and enabled? reads that as off:
      # not proof. Fail only while switchboard's hooks may still be there (a broken file of
      # your own, or a committed link to a file without them, has nothing of ours to remove).
      if ClaudeHook.enabled?(worktree) || ClaudeHook.corrupt?(worktree) || ClaudeHook.unreadable?(worktree)
        Installer.bad "couldn't remove claude hooks in #{worktree} — fix #{ClaudeHook.settings_path(worktree)}, then re-run"
        return false
      end
      puts "disabled switchboard's hooks in #{worktree} (this worktree only; new worktrees still get them)"
      puts "  (codex hooks are global — `switchboard uninstall` removes them)" if CodexHook.installed?
    end

    # Rename the workspace the cwd is in — the agent verb: a running agent has the best
    # context for a good name, so let it name its own live workspace. Resolves the
    # workspace from cwd, refuses the primary checkout, then runs the shared Rename core.
    # The folder never moves, so there's nothing to cd into afterwards. Returns true on
    # success so `run` can exit non-zero on failure.
    def rename(newname)
      wt = Model.workspace_at(config)
      return warn("not inside a switchboard-managed worktree (cd into one first)") unless wt
      return warn("can't rename the primary checkout") if wt.primary
      return warn(%(usage: switchboard rename <newname> (this workspace is "#{wt.display_name}"))) if newname.nil?

      report_rename(Rename.perform(config, wt.project, wt.path, newname))
    end

    # Map a Rename::Result to output, true on success. Written for the agent that usually
    # runs it: every failure is one stderr line led by a stable [token], with the values,
    # what was committed, and what to do next.
    def report_rename(result)
      ok = %i[ok unchanged].include?(result.status)
      if ok || result.status == :partial
        puts(result.status == :unchanged ? "already named #{result.name}" : "renamed to #{result.name}")
        puts "folder (unchanged): #{result.dest}" unless result.status == :unchanged
        announce_session_sync(result)
        Tmux.poke_current_sidebar if ENV["TMUX"] && result.status != :unchanged
      end
      warn(rename_failure(result)) unless ok
      ok
    end

    def rename_failure(result)
      d = result.detail
      case result.status
      when :partial
        "[partial] name saved as #{result.name}; the tmux session kept its old name; switching to the " \
          "workspace renames it (retrying rename won't); nothing else to do"
      when :exists
        "[exists] #{result.name} is taken by #{d}; nothing changed; pick another name"
      when :branch_exists
        "[branch-exists] a branch named #{d} already exists; nothing changed; pick another name"
      when :invalid
        "[invalid] that name sanitizes to nothing usable; use letters, digits, . - _ (no /) that make a valid git branch"
      when :building
        "[building] this workspace is still being created; nothing changed; rename it once it's ready"
      when :deleting
        "[deleting] switchboard delete is removing this workspace; nothing changed"
      when :stale_peers
        "[stale-peers] nothing renamed: sidebar pane(s) #{d.join(' ')} run code that doesn't know stored names; " \
          "run switchboard reload-sidebars, then retry; if a pane stays listed, close it"
      when :panes_unknown
        "[panes-unknown] tmux couldn't list its panes, so switchboard can't tell whether an older sidebar is " \
          "running; nothing changed; retry, and if it persists check `tmux list-panes -a`"
      when :names_unreadable
        "[names-unreadable] can't read the names store #{d}; nothing changed; fix its permissions and retry"
      when :listing_failed
        "[listing-failed] can't list the worktrees of #{d}; nothing changed; run git worktree list there to see why, then retry"
      when :rollback_failed
        err, now, was = d
        "[rollback-failed] couldn't save the name (#{err}) and couldn't restore the branch: it is now #{now}, the name is " \
          "still #{result.name}; run git branch -m #{Shellwords.escape(now)} #{Shellwords.escape(was)} in #{result.dest}, then retry"
      else
        "[failed] couldn't save the name to #{Names.dir}: #{d}; the branch is unchanged; nothing changed; fix the folder's permissions and retry"
      end
    end

    # Usually an agent ran the rename, and it's about to see Claude's "session renamed"
    # note appear as if the user typed /rename — say up front that it's switchboard's.
    def announce_session_sync(result)
      return unless result.spawned

      puts "  any live Claude session here will be renamed to #{result.name} too, #{SessionName::WHEN} — " \
           "a note that the session was named #{result.name} is switchboard syncing it, not a new request"
    end

    # `switchboard path <name>` (or <project>/<name>, or a folder name): the folder a
    # workspace lives in, for shells and scripts. Exactly one absolute path on stdout, or
    # empty stdout and a [token] on stderr: 1 not found, 2 ambiguous, 3 names unreadable.
    # `switchboard delete <name> | <project>/<name> [--creation <id>] [--force] [--dry-run|-n]`.
    # Prints what it removed and kept; every refusal is one stderr line led by a [token].
    # Returns the exit code.
    def delete(args)
      opts = delete_args(args)
      result = opts.is_a?(Deletion::Result) ? opts : Deletion.run(config, **opts)
      puts result.lines if result.lines
      warn Deletion.message(result) unless result.ok?
      result.exit_code
    end

    def delete_args(args)
      opts = { name: nil, creation: nil, force: false, dry_run: false }
      rest = args.dup
      until rest.empty?
        arg = rest.shift
        case arg
        when "--force" then opts[:force] = true
        when "--dry-run", "-n" then opts[:dry_run] = true
        when "--creation"
          opts[:creation] = rest.shift
          return Deletion.usage("--creation needs the id `switchboard new` printed") if opts[:creation].to_s.empty?
        when /\A-/ then return Deletion.usage("unknown flag #{arg}")
        else
          return Deletion.usage("one workspace at a time") if opts[:name]

          opts[:name] = arg
        end
      end
      opts
    end

    def path(arg)
      return warn("usage: switchboard path <name> | <project>/<name>") || exit(1) if arg.to_s.empty?

      status, map, err = Names.read_all
      unless status == :ok
        warn "[names-unreadable] #{map}: #{err}"
        exit 3
      end
      project, name = arg.include?("/") ? arg.split("/", 2) : [nil, arg]
      hits = Model.new(config, with_dirty: false).projects.flat_map do |p|
        next [] if project && p.name != project

        p.worktrees.reject(&:primary).select { |w| w.display_name == name || w.folder_name == name }.map { |w| [p.name, w] }
      end
      hits = hits.uniq { |_, w| w.real_path }
      case hits.size
      when 1 then puts hits.first.last.path
      when 0
        warn "[not-found] no workspace called #{name} (try: switchboard path <project>/<name>)"
        exit 1
      else
        warn "[ambiguous] #{name} is in several projects:"
        hits.each { |p, w| warn "#{p}/#{w.display_name}" }
        exit 2
      end
    end

    # `switchboard name [path]`: `path` the other way round. The workspace a folder (default:
    # the cwd) belongs to, as the `project/name` that `path` and `delete` accept; the nearest
    # git checkout above it decides. Failures as `path`'s: empty stdout and a [token] on
    # stderr: 1 not found, 3 names unreadable, 4 a project's own checkout.
    def workspace_name(arg)
      dir = begin
        File.expand_path(arg.to_s.empty? ? "." : arg)
      rescue ArgumentError # `~someone` with no such user, or `~` with no HOME
        arg
      end
      unless File.exist?(dir)
        warn "[not-found] no such folder: #{dir}"
        exit 1
      end
      status, map, err = Names.read_all
      unless status == :ok
        warn "[names-unreadable] #{map}: #{err}"
        exit 3
      end
      wt = Model.workspace_at(config, File.directory?(dir) ? dir : File.dirname(dir))
      unless wt
        warn "[not-found] no workspace owns #{dir} (no registered project's git lists it)"
        exit 1
      end
      if wt.primary
        warn "[primary] #{dir} is in #{wt.project}'s own checkout, not a workspace"
        exit 4
      end
      puts "#{wt.project}/#{wt.display_name}"
    end

    # Play a configured sound, for trying audio out / picking sounds (and showing
    # it off). `switchboard sound [done|waiting|alert]` — defaults to done. Uses the
    # GLOBAL sound config (no project context), blocks until it finishes, and
    # reports WHY nothing played (muted / no player / unresolvable spec) so a
    # silent run is never mistaken for success.
    def play_sound(state = nil)
      state = state || "done"
      return warn("usage: switchboard sound [done|waiting|alert|failed]") unless %w[done waiting alert failed].include?(state)

      spec = config.sound_for(nil, state.to_sym)
      return warn("sounds are muted for #{state} (set `sounds: { enabled: true }`)") if spec.nil?
      return warn("no audio player on PATH (need afplay, paplay, aplay, or ffplay)") unless Sound.player_argv

      case Sound.status(spec)
      when :ok then Sound.play(spec, wait: true)
      when :missing_file then warn("sound #{state}: file not found — #{spec}")
      when :macos_only then warn("sound #{state}: '#{spec}' is a macOS system-sound name, not available on this OS")
      when :missing_system_sound then warn("sound #{state}: no system sound named '#{spec}'")
      else warn("sound #{state}: couldn't resolve '#{spec}'")
      end
    end

    def help
      puts <<~HELP
        switchboard — keyboard-only worktree switcher + creator

        usage
          switchboard              start switchboard — attach the home session from a shell, or toggle the sidebar inside tmux
          sb                       alias for `switchboard` (installed on PATH)
          switchboard home         attach to the persistent home session (anchor + settings)
          switchboard install      symlink onto PATH + wire tmux bindings + empty config
                                     (--no-tmux | --print-tmux | --tmux-conf PATH | --at-login: also start at login, macOS)
          switchboard uninstall    reverse install (symlink + tmux bindings + the login item)
          switchboard login-item on|off|status   start switchboard at login (macOS, Homebrew), and bring back what was running;
                                   it starts through Switchboard.app (Local Network access); on --no-launcher leaves it out,
                                   on --launcher puts it back
          switchboard boot         start switchboard without attaching a terminal (the login item runs this)
          switchboard upgrade      update to the newest release (Homebrew, or a fast-forward pull in a clone) and re-wire tmux + hooks
          switchboard init         create an empty config (no projects yet)
          switchboard config       edit config.yml in $EDITOR (per-project settings)
          switchboard add N P [B]  register an existing repo (name, path, base ref); `add P` re-adds a folder project
          switchboard remove N     unregister a project (its repo on disk stays; alias: rm)
          switchboard clone U [N]  clone a repo under projects_root, then register
          switchboard create N     create a brand-new empty repo under projects_root, then register
          switchboard create --folder N  a folder project: no git, each session its own subfolder (docs/howto-folder-projects.md)
          switchboard new P [TASK|-]  dispatch a new workspace in project P (`.` = this one) with an agent on TASK (- reads it from stdin), like `n`
          switchboard projects     list registered projects (* = the one you're in; --names for names only)
          switchboard refresh      re-fetch PR badges from gh (normally automatic)
          switchboard enable-hooks [P]   wire agent-state dots in a worktree (default: cwd)
          switchboard disable-hooks [P]  remove them from that worktree
          switchboard rename NAME    rename the current workspace (name + branch + tmux session + Claude session name; the folder never moves)
          switchboard path NAME      print the folder of the workspace called NAME (or PROJECT/NAME): p=$(switchboard path x) && cd -- "$p"
          switchboard name [PATH]    print the PROJECT/NAME of the workspace a folder (default: here) belongs to
          switchboard delete NAME    delete a workspace and everything switchboard kept for it; refuses anything that could lose work (-n: the plan; --creation ID: the one `new` built; --force: a human's override)
          switchboard restart-stale  restart Claude sessions still on an older version than the installed one, in the background (-n: the plan; --all: outside workspaces too; --status [--check]; --stop)
          switchboard monitoring on [secs]|off  flag this workspace as running a background monitor (∞; optional secs = liveness ttl for slow loops; bare = status)
          switchboard monitoring notify  (from a monitored workspace) surface this cycle's output — bold + a distinct alert sound, even though routine ticks stay silent
          switchboard sound [done|waiting|alert]  play a state's sound (try audio / pick sounds)
          switchboard prune        kill orphaned sb/ sessions + reap orphaned sidebar processes (--dry-run / -n previews)
          switchboard sandbox      dogfood THIS checkout's sidebar in a throwaway, isolated tmux (auto-torn-down on detach)
          switchboard reload-sidebars  every running sidebar swaps in its switchboard's current code, in place (upgrade does this itself)
          switchboard tank         home's aquarium: every workspace a creature that moves like its dot (home runs it; ↵ in it gives a shell)
          switchboard quit         close ALL switchboard sessions (full teardown — kills the one you're in too); their agents resume the next time switchboard starts
          switchboard resume-all [--dry-run] [--no-wait]  bring back the workspaces that were running before switchboard last went down (runs on its own at start; waits up to 2 min for the network unless --no-wait; --dry-run: say what would come back)
          switchboard doctor [--lan]  check dependencies + config; --lan also tests the tmux server's Local Network access
          switchboard help         show this help

        in the sidebar
          ↑↓ ^N/^P move (projects, workspaces, and a workspace's branches)
          /        search — highlight matches by name (n/N step, ↵ then ↵ open, esc end)
          ↵        switch to the workspace's tmux session (or collapse a project)
          a        add a project (register a local repo, clone a URL, create a new one, or a folder project)
          n        create a new worktree in the highlighted project
          o        open the highlighted PR in the browser (gh pr view --web)
          R        refresh PR badges now (catch a PR merged/closed on GitHub)
          r        rename a workspace
          d        remove the highlighted row — delete a workspace, or unregister a project (+ close its sessions)
          e        edit config (opens beside the home tree, the tank shrinking to a waterline; returns you on quit)
          ~        go to the home session (the tank)
          q        quit switchboard — tear down every sb/ session (confirms first)
          (prefix-s toggles the sidebar: summon + focus when hidden, dismiss when visible)
      HELP
    end
  end
end
