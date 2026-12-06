# frozen_string_literal: true

require "fileutils"
require "securerandom"
require "shellwords"

module Switchboard
  # `switchboard delete`: remove a workspace and leave nothing switchboard owns behind,
  # safely enough for an agent to run unattended. Every check runs before anything changes
  # (a refusal changes nothing); then the receipt claims it, the session closes, the
  # checks run again, git removes the folder, and only once git no longer lists it does
  # `forget` drop its name, branches, record and every store entry. The sidebar's reaper
  # shares `forget` through Workspaces.remove!. A crash at any point leaves a receipt the
  # next delete (or prune) finishes.
  module Deletion
    ID = /\A\d{14}-\h{6}\z/
    TOKEN_FILE = "switchboard-creation"
    DOCS = "reference-cli.md#delete-"
    MAX_DETAIL = 20
    POST_CLOSE_WAIT = 5.0 # for the session's sidebars and agents to exit after the kill (SIGHUP takes a moment)
    RESUME_EXCEPT = %i[pending_delete delete_receipt creation names].freeze

    EXIT = {
      "not-found" => 1, "ambiguous" => 2, "names-unreadable" => 3,
      "primary" => 4, "inside" => 4, "not-yours" => 4, "building" => 4, "locked" => 4, "deleting" => 4,
      "listing-failed" => 4, "other-server" => 4, "tmux-unknown" => 4,
      "linked-worktree" => 4,
      "dirty" => 5, "unpushed" => 5, "branches-unknown" => 5, "busy" => 5, "has-files" => 5,
      "remove-failed" => 6, "partial" => 7, "session-alive" => 8, "process-alive" => 8, "changed-during-delete" => 8,
      "usage" => 64, "failed" => 70
    }.freeze
    FORCEABLE = %w[dirty unpushed branches-unknown busy has-files].freeze
    HAS_FILES_FIX = "move what you want to keep out of the folder, or ask a human (only a human approves --force)"

    # token nil is success. lines: the plan (dry run) or what was removed and kept.
    Result = Struct.new(:token, :what, :changed, :fix, :details, :lines, keyword_init: true) do
      def ok? = token.nil?
      def exit_code = ok? ? 0 : EXIT.fetch(token)
    end

    # Everything preflight learned, captured before anything goes (the realpath stops
    # resolving once the folder is gone).
    Target = Struct.new(:project, :repo, :base, :path, :real, :name, :rec, :branches, :sessions,
                        :sidebars, :head, :force, :agents, :stored_name, :markers, :ignored, :panes, :pane_procs, :escaped,
                        :folder, :marker, keyword_init: true)

    # What forget settled, each a list of subjects ("name x", "branch y", "record z"):
    # removed now, kept on purpose, already gone before this run reached it, or failed.
    # markers: { row => count } removed across both passes; locks_kept: agent pids whose
    # typing lock stayed because the agent may still be running.
    Forgot = Struct.new(:removed, :kept, :gone, :failed, :markers, :locks_kept, keyword_init: true)

    # How the run before forget went: the folder (:removed, or :gone for a resumed delete)
    # and each session by name (:removed, or :gone when it had exited before the kill).
    Ran = Struct.new(:folder, :sessions, keyword_init: true)

    module_function

    def run(config, name: nil, creation: nil, force: false, dry_run: false)
      return usage("name a workspace, or pass --creation <id>") if name.to_s.empty? && creation.nil?
      return usage("--creation takes the id `switchboard new` printed, like 20261116135217-a1b2c3") if creation && !creation.match?(ID)

      status, map, err = Names.read_all
      unless status == :ok
        return refuse("names-unreadable", "can't read the names store #{map}: #{err}", fix: "fix the permissions of #{map}, then retry")
      end

      listed = listings(config)
      return listing_failed(config, listed) if listed.is_a?(String)

      # A live workspace always wins; only a name or record that no longer resolves can
      # mean a delete that stopped after its folder (or record) was gone.
      target = resolve(config, listed, name, creation)
      if target.is_a?(Result)
        return target unless %w[not-found not-yours].include?(target.token)

        interrupted = interrupted_for(listed, name, creation)
        return interrupted || target unless interrupted.is_a?(Hash)

        if DeleteReceipt.owner_alive?(interrupted)
          return refuse("deleting", "another delete of #{interrupted['path']} is running (pid #{interrupted['owner_pid']})",
                        fix: "retry at the next check (a dead owner's delete is taken over automatically)")
        end
        return dry_run ? Result.new(lines: ["would finish an interrupted delete of #{interrupted['path']}"]) : resume(interrupted)
      end

      target.force = force
      refusal = preflight(target)
      return refusal if refusal
      return Result.new(lines: plan_lines(target)) if dry_run

      execute(target)
    rescue StandardError => e
      crashed(e, target)
    end

    # --- resolution ---------------------------------------------------------------

    # { project name => [{ path:, real:, branch: }] } from strict listings, or the name of a
    # project whose listing failed (a failed listing could hide a second match).
    def listings(config)
      config.projects.each_with_object({}) do |p, out|
        next unless p["path"] && Dir.exist?(p["path"])

        trees = WorkspaceList.trees(p["path"], strict: true, kind: p["kind"])
        return p["name"] unless trees

        out[p["name"]] = trees.reject { |w| w[:bare] }.map { |w| w.merge(real: Paths.real_or_self(w[:path])) }
      end
    end

    def listing_failed(config, name)
      path = config.project(name)&.dig("path")
      if WorkspaceList.folder?(path.to_s, config.project(name)&.dig("kind"))
        return refuse("listing-failed", "couldn't list the sessions of folder project #{name} (#{path})",
                      fix: "run `switchboard doctor` to see why, then retry")
      end
      refuse("listing-failed", "couldn't list #{name}'s worktrees", fix: "run `git worktree list` in #{name} to see why, then retry")
    end

    # The receipt of a delete that stopped once git no longer listed its workspace, matched
    # by record id or by name; nil when none, a refusal when the name matches several.
    def interrupted_for(listed, name, creation)
      gone = DeleteReceipt.all.reject { |r| listed.values.flatten.any? { |w| w[:real] == r["real"] } }
      hits = gone.select do |r|
        next r["record"] == creation if creation

        project, leaf = name.include?("/") ? name.split("/", 2) : [nil, name]
        (project.nil? || r["project"] == project) && [r["name"], File.basename(r["path"])].include?(leaf)
      end
      return hits.first if hits.size <= 1

      refuse("ambiguous", "#{name} matches several interrupted deletes", fix: "name it as <project>/<name>",
                                                                        details: hits.map { |r| "#{r['project']}/#{r['name']}" })
    end

    def resolve(config, listed, name, creation)
      rec = nil
      if creation
        rec = Creation.find(creation)
        return refuse("not-yours", "no record #{creation} (already deleted, or never yours)", fix: "don't fall back to deleting by name; ask a human") unless rec
      end
      hits = name.to_s.empty? ? by_record(config, listed, rec) : by_name(config, listed, name)
      lost = name.to_s.empty? ? [] : unmarked_matches(config, listed, name)
      if lost == :unreadable
        return refuse("listing-failed", "couldn't read every folder project to check #{name} isn't also a session there",
                      fix: "run `switchboard doctor` to see why, then retry")
      end
      unless lost.empty?
        refusal = lost_marker(name, hits, lost)
        return refusal if refusal
      end
      return refuse("not-found", "no workspace called #{name || creation}", fix: "check `switchboard path <project>/<name>`") if hits.empty?
      if hits.size > 1
        return refuse("ambiguous", "#{name} is in several projects", fix: "name it as <project>/<name>",
                                                                     details: hits.map { |t| "#{t.project}/#{t.name}" })
      end

      target = hits.first
      if target.real == Paths.real_or_self(target.repo)
        return refuse("primary", "#{target.path} is #{target.project}'s own checkout, not a workspace", fix: "ask a human")
      end

      if target.folder && !target.marker.is_a?(Hash)
        return refuse("not-yours", "#{target.path} has a session marker switchboard can't read", fix: "ask a human")
      end

      rec ||= Creation.for_path(target.real)
      if creation
        mismatch = rec["project"] != target.project || Paths.real_or_self(rec["path"].to_s) != target.real
        return refuse("not-yours", "record #{creation} built #{rec['project']}/#{File.basename(rec['path'].to_s)}, not #{target.path}", fix: "don't fall back to deleting by name; ask a human") if mismatch
        return refuse("not-yours", "record #{creation} predates delete --creation", fix: "ask a human") if rec["token"].to_s.empty?
        return refuse("not-yours", "#{target.path} isn't the tree record #{creation} built", fix: "don't fall back to deleting by name; ask a human") unless token_matches?(target.path, rec)
      end
      target.rec = rec
      target
    end

    # A folder session that lost its marker drops out of the listing, so without these a
    # same-named workspace in another project would be the only match. A folder an
    # interrupted delete left (its receipt finishes it) counts toward the ambiguity too,
    # but alone it isn't refused: the receipt's resume takes it from there.
    Unmarked = Struct.new(:label, :interrupted) # interrupted: :receipt, :unreadable (a receipt that can't be read) or nil
    LOST_WHY = { receipt: "an interrupted delete", unreadable: "a delete receipt that can't be read", nil => "no session marker" }.freeze

    def unmarked_matches(config, listed, arg)
      project, leaf = arg.include?("/") ? arg.split("/", 2) : [nil, arg]
      config.projects.flat_map do |p|
        next [] unless listed.key?(p["name"]) && (project.nil? || p["name"] == project)
        next [] unless WorkspaceList.folder?(p["path"].to_s, p["kind"])

        dirs = WorkspaceList.unmarked(p["path"]) or return :unreadable
        dirs.filter_map do |dir|
          real = Paths.real_or_self(dir)
          receipt = DeleteReceipt.read(real)
          blind = receipt.nil? && File.exist?(DeleteReceipt.file(real)) # its name can't be known: it may be the one meant
          next unless blind || [File.basename(dir), Names.name_for(real), receipt&.dig("name")].include?(leaf)

          Unmarked.new("#{p['name']}/#{File.basename(dir)}", receipt ? :receipt : (:unreadable if blind))
        end
      end
    end

    # nil when only an interrupted delete matched (it resumes as before), else a refusal.
    def lost_marker(name, hits, lost)
      if hits.size + lost.size > 1
        details = hits.map { |t| "#{t.project}/#{t.name}" } +
                  lost.map { |l| "#{l.label} (#{LOST_WHY.fetch(l.interrupted)})" }
        fix = name.include?("/") ? "ask a human: more than one folder in that project goes by that name" : "name it as <project>/<name>"
        return refuse("ambiguous", "#{name} is in several projects (one has no session marker)", fix: fix, details: details)
      end
      return nil if lost.first.interrupted == :receipt

      refuse("not-yours", "#{lost.first.label} has no session marker, so switchboard can't tell it's a session it made", fix: "ask a human")
    end

    def by_name(config, listed, arg)
      project, name = arg.include?("/") ? arg.split("/", 2) : [nil, arg]
      targets(config, listed).select do |t|
        (project.nil? || t.project == project) && [t.name, File.basename(t.path)].include?(name)
      end.uniq(&:real)
    end

    def by_record(config, listed, rec)
      real = Paths.real_or_self(rec["path"].to_s)
      targets(config, listed).select { |t| t.project == rec["project"] && t.real == real }
    end

    def targets(config, listed)
      listed.flat_map do |project, trees|
        p = config.project(project)
        trees.map do |w|
          wt = Worktree.new(project: project, path: w[:path], branch: w[:branch])
          Target.new(project: project, repo: p["path"], base: p["base_ref"], path: w[:path], real: w[:real], name: wt.display_name,
                     folder: w[:folder] ? true : false, marker: (FolderMarkers.read_session(w[:path]) if w[:folder]))
        end
      end
    end

    # The live tree carries the token its record was stamped with: a tree re-created at
    # the same path can't, since git removes the whole admin dir with the worktree.
    def token_matches?(path, rec)
      if WorkspaceList.folder?(File.dirname(path)) || rec["kind"] == "folder"
        marker = FolderMarkers.read_session(path)
        return marker.is_a?(Hash) && !rec["token"].to_s.empty? && marker["token"] == rec["token"]
      end

      admin = Git.admin_dir(path) or return false
      File.read(File.join(admin, TOKEN_FILE)).strip == rec["token"].to_s
    rescue StandardError
      false
    end

    # --- preflight ----------------------------------------------------------------

    # nil when it may proceed; otherwise the refusal. Changes nothing.
    def preflight(t)
      sessions = Tmux.sessions_strict
      return refuse("tmux-unknown", "tmux is running but couldn't list its sessions", fix: "check `tmux ls`, then retry") if sessions.nil?

      t.sessions = sessions.select { |s| s[:path] && Paths.real_or_nil(s[:path]) == t.real }
      panes = t.sessions.map { |s| Tmux.session_panes(s[:id]) }
      return refuse("tmux-unknown", "tmux couldn't list the panes of #{t.name}'s session", fix: "check `tmux ls`, then retry") if panes.any?(&:nil?)

      panes = panes.flatten
      t.panes = panes.map { |p| p[:pid] }
      t.sidebars = panes.select { |p| p[:sidebar] }.map { |p| [p[:pid], ProcessIdentity.start_of(p[:pid])] }
      inside = inside?(t, panes)
      return refuse("inside", "you're inside #{t.name} (#{inside})", fix: "run it from another workspace or a shell outside this one, or press d in the sidebar") if inside

      server = t.rec && t.rec["server"]
      if server && server != Creation.current_server
        return refuse("other-server", "#{t.name} was made on the tmux server #{server}", fix: "run the same command from a shell inside that tmux server")
      end
      if t.rec && Creation::PRE_READY.include?(t.rec["state"])
        return refuse("building", "#{t.name} is still being built", fix: "retry at the next check; still building after 10 minutes → ask a human")
      end

      receipt = DeleteReceipt.read(t.real)
      if receipt && DeleteReceipt.owner_alive?(receipt)
        return refuse("deleting", "another delete of #{t.path} is running (pid #{receipt['owner_pid']})", fix: "retry at the next check")
      end
      if !t.folder && !Git.lock_reason(t.path).nil? && !Creation.unfinished_at?(t.path)
        return refuse("locked", "#{t.path} is locked (git worktree lock)", fix: "`git worktree unlock #{Shellwords.escape(t.path)}` if you locked it on purpose and are done, else leave it")
      end

      t.branches = t.folder ? [] : WorkspaceBranches.plan(t.repo, t.path, t.base, gc: false)
      refusal = safety(t)
      return refusal if refusal
      # A forced delete never signals anything outside its session: one already running in
      # the folder (busy, which --force overrides, named it) stops it here, before anything.
      return refuse_alive(t, ["couldn't check for processes running in it"], changed: "none") if t.force && t.escaped.nil?
      return refuse_alive(t, t.escaped.map { |p| process_line(p) }, changed: "none") if t.force && t.escaped.any?

      facts(t)
      nil
    end

    # The facts the plan, the receipt and the report all render from, read at preflight in
    # both modes: the stored name, the markers delete will clear, and the ignored files.
    def facts(t)
      status, map = Names.read_all
      t.stored_name = status == :ok ? map[t.real]&.name : nil
      t.markers = Leftovers.owned_by(t.real, except: RESUME_EXCEPT)
      locks = (t.agents || []).count { |pid, _| File.exist?(PaneKeys.lock_path(pid)) }
      t.markers[:session_locks] = locks if locks.positive? # the real run drops them once their agents exit
      ignored = t.folder ? [] : Git.ignored_paths(t.path) - [".claude/settings.local.json"] # switchboard's own hook wiring
      t.ignored = { "count" => ignored.size, "first" => ignored.first(10) }
    end

    # The checks --force covers (7–9). Run at preflight and again once the session is closed.
    def safety(t)
      return folder_safety(t) if t.folder

      lines = Git.status_lines(t.path)
      unless t.force
        return refuse("dirty", "#{t.path} has changes git status can't read", fix: "fix the repository, or ask a human (only a human approves --force)") if lines.nil?
        return refuse("dirty", "#{t.path} has uncommitted or untracked changes", fix: "commit or stash them, or ask a human (only a human approves --force)", details: lines) unless lines.empty?
      end

      t.head = Git.head(t.path)
      unless t.force
        if t.branches.nil? || t.head.nil?
          return refuse("branches-unknown", "can't tell which branches are #{t.name}'s own or whether their commits are safe",
                        fix: "ask a human (only a human approves --force)")
        end
        unpushed = unpushed(t)
        return unpushed if unpushed
      end

      busy = busy(t)
      return refuse("busy", "#{t.name} is in use: #{busy.first}", fix: "wait for it to finish and retry at the next check, or ask a human (only a human approves --force)", details: busy.drop(1)) if busy && !t.force

      nil
    end

    # A folder session has no git to say what's unsaved: anything in it switchboard didn't
    # put there (WorkspaceList::OWN_FILES) is the agent's work, and --force is a human's call.
    # Even forced, a git checkout in it that's a worktree of some repo (or backs one outside
    # it) stops the delete: removing it would break the other side.
    def folder_safety(t)
      scan = WorkspaceList.scan(t.path)
      unless t.force
        files = WorkspaceList.user_entries(t.path)
        return refuse("has-files", "can't read what's in #{t.path}", fix: HAS_FILES_FIX) if files.nil?

        unless files.empty?
          repos = scan.repos.map { |r| "contains a git repository at #{r}" }
          return refuse("has-files", "#{t.path} holds files switchboard didn't make (#{files.size} at its top)", fix: HAS_FILES_FIX,
                                                                                                                 details: repos + files)
        end
      end
      linked = linked_worktrees(t.path, scan)
      return linked if linked

      busy = busy(t)
      return refuse("busy", "#{t.name} is in use: #{busy.first}", fix: "wait for it to finish and retry at the next check, or ask a human (only a human approves --force)", details: busy.drop(1)) if busy && !t.force

      nil
    end

    def linked_worktrees(path, scan)
      if scan.unreadable # its checkouts are unknown (a whole scan finds them past its count cap)
        return refuse("linked-worktree", "can't read all of #{path} to check it for git worktrees", fix: "ask a human")
      end
      found = scan.linked.map { |rel| "#{rel} is a worktree of a repository outside it" }
      scan.repos.each do |rel|
        repo = rel == "." ? path : File.join(path, rel)
        trees = WorkspaceList.trees(repo, strict: true)
        next found << "couldn't list the worktrees of #{rel}" unless trees

        outside = trees.reject { |w| w[:bare] || under?(Paths.real_or_self(w[:path]), Paths.real_or_self(path)) }
        found.concat(outside.map { |w| "#{rel} has a worktree outside it: #{w[:path]} (`git -C #{Shellwords.escape(repo)} worktree remove` it first)" })
      end
      return nil if found.empty?

      refuse("linked-worktree", "#{path} holds a git checkout linked to another folder", fix: "remove or move the linked worktree first, or ask a human",
                                                                                           details: found)
    end

    def unpushed(t)
      base = t.base if t.base && Git.rev_parse(t.repo, t.base)
      checks = t.branches.map { |e| [e.name, e.sha] }
      checks << ["HEAD", t.head] unless t.branches.any? { |e| e.sha == t.head }
      found = checks.filter_map do |label, sha|
        n = Git.unique_commits(t.repo, sha, base)
        return refuse("branches-unknown", "git couldn't count #{label}'s commits", fix: "ask a human (only a human approves --force)") if n.nil?

        "#{label}: #{n} commit(s), tip #{sha[0, 12]}, on neither #{base || 'a base (none set)'} nor a remote" if n.positive?
      end
      leaving = t.branches.map(&:name)
      history = Git.history_only_commits(t.path, t.repo, base, leaving)
      return refuse("branches-unknown", "git couldn't read #{t.name}'s history log", fix: "ask a human (only a human approves --force)") if history.nil?

      found << "#{history} commit(s) only its history log (reflog) reaches; they'd be lost with it" if history.positive?
      subs = Git.submodule_unpushed(t.path)
      return refuse("branches-unknown", "git couldn't check #{t.name}'s submodules", fix: "ask a human (only a human approves --force)") if subs.nil?

      found << "#{subs} commit(s) in its submodules are on none of their remotes" if subs.positive?
      return nil if found.empty?

      refuse("unpushed", found.first, fix: "push it (`git push -u origin <branch>`), or ask a human (only a human approves --force)", details: found.drop(1))
    end

    # Every reason someone may still be using it, or nil. A scan that fails counts as busy.
    def busy(t)
      hooks = hook_states(t.real)
      newest = hooks.max_by { |_, _, epoch| epoch }
      agents = Agents.scan_pids
      table = Processes.table
      mine = agents&.select { |_, cwd| under?(Paths.real_or_self(cwd), t.real) }&.keys
      # Each with its start time, so forget can prove it gone before dropping its typing lock.
      t.agents ||= (mine || []).filter_map { |pid| (start = ProcessIdentity.start_of(pid)).empty? ? nil : [pid, start] }
      reasons = mine.nil? ? ["couldn't scan for running agents"] : agent_reasons(mine, newest, table)
      reasons.concat(process_reasons(t, table, mine || []))
      reasons << "∞ monitoring is live" if monitoring?(t.real)
      reasons << "a ◷ hold waits on background work" if KeyedMarkerStore.entries(OffstageHold.state_dir).any? { |_, c, _| c.split("\t").first == t.real }
      t.sessions.each do |s|
        clients = Tmux.session_clients(s[:id])
        reasons << (clients ? "client #{clients.join(', ')} attached to #{s[:name]}" : "tmux couldn't list #{s[:name]}'s clients") if clients.nil? || clients.any?
      end
      reasons.empty? ? nil : reasons
    end

    # Is the agent in the tree idle? With none running, only a fresh working report
    # counts (it may run in a pane pgrep doesn't name). With one running, the newest
    # report must be `done` and written after every agent started: both Claude and Codex
    # report `done` at startup and at every turn's end, so an older one (or one from the
    # same second) is a previous agent's. Claude's own session can still say it isn't idle.
    def agent_reasons(pids, newest, table)
      working = newest && newest[0] != "done" ? ["an agent is #{newest[0]} in #{newest[1]}"] : []
      pids = pids.select { |pid| table.key?(pid) || ProcessIdentity.alive?(pid) } if table # gone since pgrep
      if pids.empty?
        fresh = newest && Time.now.to_i - newest[2] <= AgentState::PRESENCE_TTL
        return fresh ? working : []
      end
      return working if working.any?

      roots = table && Processes.roots(pids, table)
      return ["couldn't read which processes are the agents"] if roots.nil?

      # The roots, plus any agent CLI under one: a wrapper loop (`sh -c 'while …; do codex; done'`)
      # can be the root of an agent it restarted after the last report.
      judged = roots | pids.select { |pid| Agents.cli?(table[pid][:comm]) }
      starts = judged.map { |pid| ProcessIdentity.start_epoch(pid) }
      return ["couldn't read when its agent started"] if starts.include?(nil)
      return ["an agent runs in it with no idle report since it started"] unless newest && starts.all? { |s| newest[2] > s }

      argv = Processes.commands(pids)
      return ["couldn't read the agents' command lines"] if argv.nil?

      claude_reasons(pids.select { |pid| claude?(pid, table, argv) })
    end

    # Processes running in the tree that won't go with the session: not under one of its
    # panes (the kill's SIGHUP reaches those) and not an agent judged above or its helpers.
    # Preflight's answer is kept: the pane processes are what the post-close wait waits on,
    # and the rest are what a forced delete refuses over (nil: the scan failed).
    def process_reasons(t, table, agents)
      procs = table && Processes.in_tree(t.real, table: table)
      return ["couldn't check for processes running in it"] if procs.nil?

      inside, outside = procs.partition { |p| Processes.subtree?(p[:pid], t.panes || [], table) }
      outside.reject! { |p| Processes.subtree?(p[:pid], agents, table) }
      t.pane_procs ||= inside.map { |p| [p[:pid], p[:start]] }
      t.escaped ||= outside
      outside.map { |p| "process #{p[:pid]} (#{p[:comm]}) runs in it outside its tmux session" }
    end

    # By ps name or command line (npm's runs as `node …/claude`), or by its session file
    # wherever it sits (under npx or a shell).
    def claude?(pid, table, argv)
      ClaudeSessions.claude_command?([table[pid][:comm]]) || ClaudeSessions.claude_command?(argv.fetch(pid, [])) ||
        ClaudeSessions.session_file?(pid)
    end

    # A Claude session vetoes a `done`, never grants one: an open dialog or background work
    # it started outlives the turn's hook, a session we can't read can't vouch either, and an
    # `idle` too fresh to trust may be the moment before a background result's next turn.
    def claude_reasons(pids)
      now = Time.now
      ClaudeSessions.for_pids(pids).filter_map do |pid, r|
        if r.nil? then "couldn't read Claude's session for pid #{pid}"
        elsif r[:status] == ClaudeSessions::WAITING_STATUS then "a Claude session in it has a dialog open"
        elsif ClaudeSessions::OFFSTAGE_STATUSES.include?(r[:status]) then "a ◷ Claude session is still running background work"
        elsif !ClaudeSessions.settled_idle?(r, now) then "a Claude session in it went idle a moment ago"
        end
      end
    end

    # [state, cwd, epoch] for every hook report at or under `real`, read without collecting.
    def hook_states(real)
      Dir.glob(File.join(AgentState.state_dir, "*")).filter_map do |f|
        state, cwd, epoch = File.read(f).chomp.split("\t", 3)
        next unless AgentState::STATES.include?(state) && cwd && epoch

        [state, cwd, epoch.to_i] if under?(Paths.real_or_self(cwd), real)
      rescue StandardError
        nil
      end
    end

    def monitoring?(real)
      KeyedMarkerStore.entries(Monitoring.state_dir).any? do |_, content, mtime|
        path, ttl = Monitoring.decode(content)
        path == real && Time.now - mtime <= ttl
      end
    end

    # Why the caller is inside the target, or nil: its cwd, its tmux pane's session, or an
    # ancestor process that's one of the session's panes (an agent's tool shell can run with
    # TMUX_PANE stripped and another cwd, and still die with that session).
    def inside?(t, panes)
      return "your current directory" if under?(Paths.real_or_self(Dir.pwd), t.real)

      current = ENV["TMUX"] && ENV["TMUX_PANE"] && Tmux.session_of
      return "your tmux pane is in its session" if current && t.sessions.any? { |s| s[:name] == current }

      pids = panes.map { |p| p[:pid] }
      "a parent process is one of its panes" if (ancestors & pids).any?
    end

    def ancestors
      chain = []
      pid = Process.ppid
      64.times do
        break if pid <= 1 || chain.include?(pid)

        chain << pid
        pid = IO.popen(["ps", "-o", "ppid=", "-p", pid.to_s], err: File::NULL, &:read).to_i
      end
      chain
    end

    # --- the delete ---------------------------------------------------------------

    def execute(t)
      old = { "HUP" => trap("HUP", "IGNORE"), "INT" => trap("INT", "IGNORE") }
      receipt = claim(t)
      return receipt if receipt.is_a?(Result)

      Creation.ack(t.rec["id"]) if t.rec # deleted on purpose: no ✘ or chime
      closed = close_session(t)
      return abandon(t, closed) if closed.is_a?(Result)

      receipt["sessions_gone"] = closed[:gone]
      advance(receipt, "session_closed")
      t.sessions = [] # gone now: the re-check asks only about what could still write
      t.panes = []    # and so are its panes: every process still in the tree counts
      again = safety(t)
      return abandon(t, refuse("changed-during-delete", "#{t.name} changed after the check: #{again.what}",
                               changed: "its session is closed and its record acknowledged",
                               fix: "the agent in it was stopped; open it to see what changed (`claude --continue` there resumes it), then retry or ask a human")) if again
      return abandon(t, changed_head(t)) if !t.force && !token_ok?(t)

      if t.force
        left = left_running(t)
        return abandon(t, left) if left
      end
      removed = remove_folder(t, receipt)
      return removed if removed.is_a?(Result)

      finish(receipt, residue: removed, folder: :removed)
    ensure
      old&.each { |sig, handler| trap(sig, handler || "DEFAULT") }
    end

    def token_ok?(t)
      return false if t.folder && FolderMarkers.read_session(t.path) != t.marker # replaced, or its marker rewritten

      t.rec.nil? || t.rec["token"].to_s.empty? || token_matches?(t.path, t.rec)
    end

    def changed_head(t)
      refuse("changed-during-delete", "#{t.name} is no longer the tree its record built", changed: "its session is closed", fix: "ask a human")
    end

    # Step 2: under the project lock, re-check for a live delete, then write the receipt and
    # only then hide the row everywhere.
    def claim(t)
      Creation.with_project_lock(t.project) do
        cur = DeleteReceipt.read(t.real)
        next refuse("deleting", "another delete of #{t.path} is running (pid #{cur['owner_pid']})", fix: "retry at the next check") if cur && DeleteReceipt.owner_alive?(cur)

        receipt = {
          "path" => t.path, "real" => t.real, "project" => t.project, "repo" => t.repo, "name" => t.name,
          "record" => t.rec&.dig("id"), "token" => t.rec&.dig("token"), "server" => Creation.current_server,
          "branches" => (t.branches || []).map { |e| "#{e.sha}:#{e.name}" }, "phase" => "claimed", "deleted" => []
        }.merge(receipt_facts(t)).merge(DeleteReceipt.owner)
        receipt["kind"] = "folder" if t.folder
        # A dead delete's agents are dead to this preflight too, which would forget their locks.
        receipt["agents"] = (receipt["agents"] + Array(cur&.dig("agents"))).uniq if cur
        next refuse("failed", "couldn't write the delete receipt in #{DeleteReceipt.dir}", fix: "check that folder's permissions, then retry") unless DeleteReceipt.write(receipt)

        PendingDelete.mark(t.path)
        receipt
      end
    end

    # Facts, never rendered lines: a resumed delete (maybe newer code) renders them again.
    def receipt_facts(t)
      { "sessions" => t.sessions.map { |s| s[:name] }, "agents" => t.agents || [], "branches_known" => !t.branches.nil?,
        "stored_name" => t.stored_name, "markers" => t.markers.transform_keys(&:to_s), "ignored" => t.ignored }
    end

    def advance(receipt, phase)
      receipt["phase"] = phase
      DeleteReceipt.write(receipt) or raise "couldn't update the delete receipt"
    end

    # A check after the claim failed: un-hide the row and drop the receipt.
    def abandon(t, result)
      PendingDelete.clear(t.path)
      DeleteReceipt.delete(t.real)
      result
    end

    # Step 4: kill every session of the workspace by id, stop before the folder if one
    # survives, then give its sidebars and agents one shared moment to exit and TERM any
    # sidebar that's still the same process. Returns { gone: names that had exited before
    # the kill }, or the refusal.
    def close_session(t, wait: true)
      before = Tmux.sessions_strict
      gone = before ? t.sessions.reject { |s| before.any? { |b| b[:id] == s[:id] } }.map { |s| s[:name] } : []
      t.sessions.each do |s|
        Tmux.send_clients_home(s[:id]) # only a forced delete gets here with someone attached
        Tmux.kill_session_id(s[:id])
      end
      left = Tmux.sessions_strict
      alive = left.nil? ? t.sessions : t.sessions.select { |s| left.any? { |l| l[:id] == s[:id] } }
      unless alive.empty?
        return refuse("session-alive", "#{alive.map { |s| s[:name] }.join(', ')} didn't close",
                      changed: "its record is acknowledged; the folder was not touched",
                      fix: "`tmux kill-session -t =#{alive.first[:name]}`, then retry")
      end
      return { gone: gone } unless wait

      waiting = t.sidebars + (t.pane_procs || t.agents || []) # the session's own processes; one elsewhere never exits on the kill
      deadline = Time.now + POST_CLOSE_WAIT
      sleep 0.1 while Time.now < deadline && waiting.any? { |pid, start| ProcessIdentity.same?(pid, start) }
      t.sidebars.each do |pid, start|
        Process.kill("TERM", pid) if pid != Process.pid && ProcessIdentity.same?(pid, start)
      rescue StandardError
        nil
      end
      { gone: gone }
    end

    # Forced only: the session is closed, and anything still running in the folder (one
    # that outlived its SIGHUP) stops the delete before the folder, named. An unforced one
    # already refused through busy. An agent session (an agent with a terminal) and its
    # helpers that have one are left running, as an unforced delete leaves them.
    def left_running(t)
      table = Processes.table
      procs = table && Processes.in_tree(t.real, table: table)
      return refuse_alive(t, ["couldn't check for processes still running in it"]) if procs.nil?

      agents = (t.agents || []).select { |pid, start| ProcessIdentity.same?(pid, start) }.map(&:first)
      sessions = agents.select { |pid| table[pid] && !Processes.detached?(table[pid]) }
      procs.reject! { |p| !Processes.detached?(p) && Processes.subtree?(p[:pid], sessions, table) }
      procs.empty? ? nil : refuse_alive(t, procs.map { |p| process_line(p) })
    end

    def process_line(p)
      why = if !Processes.detached?(p) then ", has a terminal" elsif p[:uid] != Process.uid then ", another user's" end
      "process #{p[:pid]} (#{p[:comm]}#{why})"
    end

    # Delete never signals a process outside its session: the person stops it.
    def refuse_alive(t, lines, changed: "#{t.name}'s session is closed if it had one; the folder was not touched")
      refuse("process-alive", "#{lines.first} is still running in #{t.name}", changed: changed, details: lines.drop(1),
                                                                              fix: "stop it (or close that terminal, or `cd` out of the folder), then retry")
    end

    # Step 5. Unforced, git itself refuses a file written after the re-check. Returns the
    # list of kept-on-purpose lines (a residue folder), or the refusal.
    def remove_folder(t, receipt)
      return remove_session_folder(t, receipt) if t.folder
      return abandon(t, changed_head(t)) if Git.head(t.path) != t.head && Dir.exist?(t.path)

      if Dir.exist?(t.path)
        unfinished = Creation.unfinished_at?(t.path)
        ok, err = Git.remove_worktree_reporting(t.repo, t.path, force: t.force, locked: unfinished)
        ok, err = Git.remove_worktree_reporting(t.repo, t.path, force: true) if !ok && !t.force && err.match?(Git::SUBMODULE_REFUSAL)
        if !ok && !t.force && err.include?("--force")
          return abandon(t, refuse("changed-during-delete", "git found changes in #{t.path} after the check",
                                   changed: "its session is closed and its record acknowledged",
                                   fix: "open it to see what changed, then retry or ask a human", details: err.lines(chomp: true)))
        end
      else
        drop_admin_dir(t)
      end

      trees = WorkspaceList.trees(t.repo, strict: true)
      if trees.nil?
        return refuse("remove-failed", "couldn't confirm git removed #{t.path}", changed: "its session is closed",
                                                                                 fix: "retry the same command once; fails again → ask a human")
      end
      if trees.any? { |w| Paths.real_or_self(w[:path]) == t.real || w[:path] == t.path }
        return abandon(t, refuse("remove-failed", "git didn't remove #{t.path}", changed: "its session is closed; the workspace still shows",
                                                                                  fix: "retry the same command once; fails again → ask a human with git's message",
                                                                                  details: err.to_s.lines(chomp: true)))
      end
      advance(receipt, "removed")
      File.exist?(t.path) ? [residue_line(t.path)] : []
    end

    # A folder session, unforced: only switchboard's own files go, one by one, and the
    # folder with rmdir, so a file written since the last check keeps it (and its marker).
    # Forced: everything, but only a real folder directly in its project's folder.
    def remove_session_folder(t, receipt)
      if Dir.exist?(t.path)
        unless Paths.real_or_nil(File.dirname(t.path)) == Paths.real_or_nil(t.repo) && FolderMarkers.real_dir?(t.path)
          return abandon(t, refuse("not-yours", "#{t.path} is no longer a folder in #{t.project}", changed: "its session is closed", fix: "ask a human"))
        end

        if t.force
          FileUtils.rm_rf(t.path, secure: true)
        elsif !WorkspaceList.remove_own(t.path)
          return abandon(t, refuse("changed-during-delete", "files appeared in #{t.path} after the check",
                                   changed: "its session is closed and its record acknowledged",
                                   fix: "open it to see what changed, then retry or ask a human",
                                   details: Array(WorkspaceList.user_entries(t.path))))
        end
      end
      if File.exist?(t.path) || File.symlink?(t.path)
        return abandon(t, refuse("remove-failed", "couldn't remove #{t.path}", changed: "its session is closed; the workspace still shows",
                                                                              fix: "retry the same command once; fails again → ask a human")) if FolderMarkers.session?(t.path)

        return refuse("remove-failed", "#{t.path} is only partly removed", changed: "its session is closed and its marker is gone",
                                                                          fix: "retry the same command once; fails again → ask a human")
      end
      advance(receipt, "removed")
      []
    end

    def residue_line(path) = "#{path} (git no longer lists it, but files are left: `rm -rf #{Shellwords.escape(path)}`)"

    # A folder session's leftovers are someone's to look at, never to be told to rm -rf.
    def folder_residue_line(path) = "#{path} (its marker is gone, but files are left; look before removing them)"

    # A folder gone by hand while git still lists it: `worktree prune` is repo-wide, so only
    # this tree's own admin dir goes, once its gitdir proves it ours.
    def drop_admin_dir(t)
      common = Git.common_dir(t.repo) or return
      Dir.glob(File.join(common, "worktrees", "*")).each do |admin|
        FileUtils.rm_rf(admin) if admin_of?(admin, t)
      end
    end

    def admin_of?(admin, t)
      return false unless File.read(File.join(admin, "gitdir")).strip == File.join(t.path, ".git")
      return true if t.rec.nil? || t.rec["token"].to_s.empty?

      File.read(File.join(admin, TOKEN_FILE)).strip == t.rec["token"]
    rescue StandardError
      false
    end

    # Step 6, from the receipt alone, so a resumed delete and prune use it too. Only runs
    # once git no longer lists the workspace. Each step is independent: a failure is
    # collected, not fatal, and keeps the receipt for the next try. Returns a Forgot.
    def forget(receipt)
      real = receipt["real"]
      out = Forgot.new(removed: [], kept: [], gone: [], failed: [], markers: Hash.new(0), locks_kept: [])
      locks = dead_agents(receipt, out)
      Creation.with_project_lock(receipt["project"]) do
        status, map = Names.read_all
        if status != :ok
          out.failed << "name (the names store #{map} can't be read)"
        elsif map[real]
          Names.delete(real)
          again, now = Names.read_all
          again == :ok && !now.key?(real) ? out.removed << "name #{map[real].name}" : out.failed << "name #{map[real].name}"
        elsif receipt["stored_name"]
          out.gone << "name #{receipt['stored_name']}"
        end
        branches(receipt, out)
        project = receipt["project"].to_s
        unless project.empty? || Pr.forget(project, receipt["deleted"], receipt["repo"], branch_limit: Config.new.max_branch_history)
          out.failed << "PR badges for #{receipt['deleted'].join(', ')}"
        end
        clear_markers(real, locks, out)
        rec = receipt["record"] && Creation.find(receipt["record"])
        if rec
          Creation.delete(rec["id"])
          Creation.find(rec["id"]) ? out.failed << "record #{rec['id']}" : out.removed << "record #{rec['id']}"
        elsif receipt["record"]
          out.gone << "record #{receipt['record']}"
        end
      end
      clear_markers(real, [], out) # a writer past its check just before the folder went
      out
    end

    def clear_markers(real, pids, out)
      counts, stuck = Leftovers.clear_workspace(real, except: RESUME_EXCEPT, pids: pids)
      counts.each { |row, n| out.markers[row] += n }
      out.failed.concat(stuck.map { |f| "marker #{f}" })
    end

    # The recorded agents whose typing lock may go: each provably not that process any more,
    # and dead (a pid alive again is a new owner's, and so is its lock). One that may still be
    # running keeps its lock, for doctor and prune to catch once it exits.
    def dead_agents(receipt, out)
      dead = []
      maybe = []
      Array(receipt["agents"]).each do |pid, start|
        next unless pid.is_a?(Integer) && pid.positive?

        if ProcessIdentity.identity(pid, start) != :different then maybe << pid
        elsif !ProcessIdentity.alive?(pid) then dead << pid
        end
      end
      out.locks_kept.concat(maybe.uniq.select { |pid| File.exist?(PaneKeys.lock_path(pid)) })
      (dead - maybe).uniq
    end

    # Each planned branch, deleted at its pinned sha after a fresh check that no worktree
    # has it checked out or is rebasing it (update-ref lacks branch -D's guard). Appended to
    # the receipt as it goes. One a dead delete already took, or that's gone, is `gone`.
    def branches(receipt, out)
      receipt["branches"].each do |pair|
        sha, name = pair.split(":", 2)
        next out.gone << "branch #{name}" if receipt["deleted"].include?(name)

        tip = Git.rev_parse(receipt["repo"], "refs/heads/#{name}")
        if tip.nil?
          receipt["deleted"] << name
          out.gone << "branch #{name}"
          next
        end
        trees = WorkspaceList.trees(receipt["repo"], strict: true)
        rebasing = Git.rebasing_branches(receipt["repo"])
        if trees.nil? || rebasing.nil?
          out.failed << "branch #{name} (couldn't check whether it's in use)"
        elsif trees.any? { |w| w[:branch] == name } || rebasing.include?(name)
          out.kept << "branch #{name} (another workspace uses it)"
        elsif tip != sha
          out.kept << "branch #{name} (it moved since the check)"
        elsif Git.delete_branch_at(receipt["repo"], name, sha)
          out.removed << "branch #{name}"
          receipt["deleted"] << name
          DeleteReceipt.write(receipt)
        else
          out.failed << "branch #{name}"
        end
      end
    end

    # Finish a delete whose folder git no longer lists: forget, un-hide, and drop the
    # receipt unless something failed. `residue`: files git left behind, never removed here.
    # folder: :removed by this run, :gone (a resumed delete found it gone), or :left (git no
    # longer lists it, but files are).
    def finish(receipt, residue: [], folder: :gone)
      out = forget(receipt)
      PendingDelete.clear(receipt["path"])
      out.failed.concat(residue)
      DeleteReceipt.delete(receipt["real"]) if out.failed.empty?
      Tmux.broadcast_warm
      report(receipt, out, folder)
    end

    # A dead owner's receipt whose folder git no longer lists: take it over under the lock,
    # then finish step 6. Prune calls it too.
    def resume(receipt)
      folder = receipt["kind"] == "folder" || FolderMarkers.receipt?(receipt)
      # Its own repo decides, not the registered projects: a reaper's repo may not be one.
      trees = WorkspaceList.trees(receipt["repo"].to_s, strict: true, kind: ("folder" if folder))
      if trees.nil? || trees.any? { |w| Paths.real_or_self(w[:path]) == receipt["real"] || w[:path] == receipt["path"] }
        fix = folder ? "run `switchboard doctor`; if it's listed, delete it by name" : "run `git worktree list` in #{receipt['repo']}; if it's listed, delete it by name"
        what = folder ? "can't confirm #{receipt['path']} is no longer a session" : "can't confirm git no longer lists #{receipt['path']}"
        return refuse("listing-failed", what, fix: fix)
      end

      taken = Creation.with_project_lock(receipt["project"]) do
        cur = DeleteReceipt.read(receipt["real"]) || receipt
        next nil if DeleteReceipt.owner_alive?(cur)

        cur.merge!(DeleteReceipt.owner)
        DeleteReceipt.write(cur) ? cur : nil
      end
      return refuse("deleting", "another delete of #{receipt['path']} took it over", fix: "retry at the next check") unless taken

      # Files git left behind stay [partial], as on the first run, until they really go.
      residue = folder ? folder_residue_line(taken["path"]) : residue_line(taken["path"])
      left = File.exist?(taken["path"].to_s) ? [residue] : []
      finish(taken, residue: left, folder: left.empty? ? :gone : :left)
    end

    # The sessions gone before this run reached them. A dead delete that never got to close
    # them (phase claimed) leaves tmux to say; one it can't confirm closed is kept.
    def sessions_gone(receipt, folder)
      return Array(receipt["sessions_gone"]) if folder == :removed

      names = Array(receipt["sessions"])
      return names unless receipt["phase"] == "claimed"

      live = Tmux.sessions_strict
      live ? names - live.map { |s| s[:name] } : []
    end

    # One line per subject the plan named. A failed one is under [partial] instead.
    def report(receipt, out, folder)
      lines = subject_lines(receipt, Ran.new(folder: folder, sessions: sessions_gone(receipt, folder)), out)
      return Result.new(lines: lines) if out.failed.empty?

      Result.new(token: "partial", what: "#{receipt['path']} is gone, but #{out.failed.size} item(s) were left",
                 changed: "the folder is removed", fix: "`switchboard prune` finishes it, or remove each item below",
                 details: out.failed, lines: lines)
    end

    # The dry run (ran nil) and the report, rendered from the same facts: the receipt, or
    # the target's facts in receipt form. An older receipt without a fact skips its line.
    def subject_lines(f, ran = nil, out = nil, marks: {})
      dry = ran.nil?
      settled = lambda do |subject|
        next "would remove: #{subject}" if dry
        next "removed: #{subject}" if out.removed.include?(subject)
        next "already gone: #{subject}" if out.gone.include?(subject)

        kept = out.kept.find { |k| k.start_with?("#{subject} (") }
        kept && "kept: #{kept}"
      end
      verb = dry ? "would remove" : { removed: "removed", gone: "already gone", left: "kept" }.fetch(ran.folder)
      lines = ["#{verb}: folder #{f['path']}#{' (files are left)' if !dry && ran.folder == :left}"]
      if f.key?("sessions")
        lines << "no session" if f["sessions"].empty?
        f["sessions"].each do |name|
          lines << (if dry then "would remove: session #{name}"
                    elsif ran.sessions.include?(name) then "already gone: session #{name}"
                    elsif ran.folder == :removed then "removed: session #{name}"
                    else "kept: session #{name} (not confirmed closed)"
                    end)
        end
      end
      if f["branches_known"] == false
        lines << "#{dry ? 'would keep' : 'kept'}: every branch (which are its own can't be told)"
      else
        f["branches"].each do |pair|
          name = pair.split(":", 2).last
          lines << (dry ? "would remove: branch #{name} #{marks[name] ? '✓' : '!'}" : settled.call("branch #{name}"))
        end
      end
      lines << settled.call("record #{f['record']}") if f["record"]
      # The name forget actually removed wins over the one preflight read (an older receipt
      # has none; a name set or changed in between is still reported).
      removed_names = dry ? [] : out.removed.grep(/\Aname /).map { |r| "removed: #{r}" }
      if f.key?("stored_name") && (removed_names.empty? || removed_names == ["removed: name #{f['stored_name']}"])
        lines << (f["stored_name"] ? settled.call("name #{f['stored_name']}") : "no stored name")
      else
        lines.concat(removed_names)
      end
      lines.concat(marker_lines(f, out, dry)) if f.key?("markers")
      (out&.locks_kept || []).each { |pid| lines << "kept: session lock #{pid} (its Claude is still running)" }
      ignored = f["ignored"]
      if ignored && ignored["count"].positive?
        more = ignored["count"] > ignored["first"].size ? ", … #{ignored['count'] - ignored['first'].size} more" : ""
        lines << "#{verb}: ignored files git doesn't track (#{ignored['first'].join(', ')}#{more})"
      end
      history = claude_history(f["real"])
      lines << "#{dry ? 'would keep' : 'kept'}: history #{history} (Claude's own)" if history
      lines.compact
    end

    # What a marker count reads as: the plan's, or what both passes actually removed (a hook
    # that wrote in between can make them differ). A planned typing lock that wasn't dropped
    # is never "already gone": it was kept (its own line says so) or is a new owner's now.
    def marker_lines(f, out, dry)
      planned = f["markers"].transform_keys(&:to_sym)
      return [planned.empty? ? "no markers" : "would remove: markers (#{Leftovers.breakdown(planned)})"] if dry
      return ["removed: markers (#{Leftovers.breakdown(out.markers)})"] if out.markers.any?

      gone = planned.except(:session_locks)
      [gone.empty? ? "no markers" : "already gone: markers (#{Leftovers.breakdown(gone)})"]
    end

    # Claude's transcript folder for this path, if there is one. Kept: it's Claude's.
    def claude_history(real)
      dir = File.join(ClaudeSessions.claude_root, "projects", real.gsub(/[^a-zA-Z0-9]/, "-"))
      File.directory?(dir) ? dir : nil
    rescue StandardError
      nil
    end

    def plan_lines(t)
      f = receipt_facts(t).merge("path" => t.path, "real" => t.real, "record" => t.rec&.dig("id"),
                                 "branches" => (t.branches || []).map { |e| "#{e.sha}:#{e.name}" })
      subject_lines(f, marks: (t.branches || []).to_h { |e| [e.name, e.merged] })
    end

    # --- results ------------------------------------------------------------------

    def refuse(token, what, fix:, changed: "none", details: [])
      Result.new(token: token, what: what, changed: changed, fix: fix, details: Array(details))
    end

    def usage(what) = refuse("usage", what, fix: "switchboard delete <name> | <project>/<name> [--creation <id>] [--force] [-n]")

    # The first stderr line, then bounded, escaped detail lines.
    def message(result)
      head = "[#{result.token}] #{result.what}; changed: #{result.changed}; fix: #{result.fix} (#{DOCS}#{result.token})"
      details = result.details.first(MAX_DETAIL).map { |l| "  #{escape(l)}" }
      details << "  … #{result.details.size - MAX_DETAIL} more" if result.details.size > MAX_DETAIL
      [escape(head), *details]
    end

    def escape(text) = text.to_s.scrub.gsub(/[\x00-\x1f\x7f]/) { |c| format("\\x%02x", c.ord) }

    def traces_dir = Paths.state("SWITCHBOARD_DELETE_TRACES_DIR", "delete-traces")

    def crashed(error, target)
      trace = File.join(traces_dir, "#{Time.now.strftime('%Y%m%d%H%M%S')}-#{Process.pid}.txt")
      begin
        FileUtils.mkdir_p(traces_dir)
        File.write(trace, ([error.full_message(highlight: false)] + [DeleteReceipt.read(target&.real.to_s).to_s]).join("\n"))
      rescue StandardError
        trace = "(couldn't write one)"
      end
      receipt = target && DeleteReceipt.read(target.real)
      refuse("failed", "unexpected error: #{error.message}", changed: receipt ? "reached #{receipt['phase']}" : "unknown",
                                                              fix: "run `switchboard doctor`; trace: #{trace}")
    end

    def under?(path, root) = path == root || path.start_with?("#{root}/")
  end
end
