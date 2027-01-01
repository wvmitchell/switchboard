# frozen_string_literal: true

require "shellwords"

module Switchboard
  class Sidebar
    # Actions (#57): the verbs a keypress fires — create/add/clone, delete and
    # remove-project, rename, open PR/repo, the config editor round-trip, the
    # three shared-view-state toggles, the R badge refresh, switch, and quit.
    # A concern module on Sidebar (see CLAUDE.md conventions); the bottom-row
    # prompts these verbs lean on live in Prompt.
    module Actions
      # `gh browse` sub-args for a row, or nil if it has no openable path. Deep-link the
      # repo AT the row's branch (--branch) only when the row has an OPEN PR: GitHub
      # closes a PR the instant its head branch is deleted, so an open (or draft —
      # status is still "OPEN") PR guarantees the branch is on the remote and
      # /tree/<branch> resolves rather than 404s. A merged/closed PR keeps its badge
      # (Pr.refresh's sticky cache keeps the entry) after GitHub deletes the branch, so it is
      # NOT a deep-link signal. No open PR — and the project header, which has neither pr nor branch —
      # opens the repo home / default branch. node.pr is already loaded for the badge,
      # so this costs no extra I/O; an open PR also implies a valid pushed branch name,
      # so no dash-led guard is needed.
      def self.browse_args(node)
        return nil unless node && node.path

        args = ["browse"]
        branch = node.branch.to_s
        args += ["--branch", branch] if node.pr.is_a?(Hash) && node.pr["status"].to_s.upcase == "OPEN" && !branch.empty?
        args
      end

      private

      # T4 — manual (R): force a refresh of every registered project's badges,
      # bypassing the staleness gates the automatic triggers use. A PR merged or
      # closed on GitHub fires no local signal, so this is the "I just did that, show
      # it now" escape hatch; the detached children poke us to redraw as gh returns.
      # Still debounced per project (maybe_refresh_prs), so a mashed R can't storm gh.
      # No wrapper (SWITCHBOARD_BIN unset) ⇒ maybe_refresh_prs can't spawn, so bail
      # before the notify rather than claim a refresh that can't happen. (A refresh
      # already in flight from a prior press still notifies — it's honest, one's running.)
      def refresh_prs_now
        # Diff counts are local, so heal them here too (R is the manual "show it now"
        # for the merged/base-moved staleness the mtime gate can't see) — independent
        # of the wrapper the PR refresh needs. Clear + recompute against the cached tree.
        @diffs.clear
        refresh_diffs
        return unless ENV["SWITCHBOARD_BIN"]

        @config.projects.reject { |p| WorkspaceList.folder?(p["path"], p["kind"]) } # no PRs to refresh
               .each { |p| maybe_refresh_prs(p["name"]) }
        Tmux.notify("switchboard: refreshing #{@config.diff_counts? ? 'PRs + diffs' : 'PRs'}…")
      rescue StandardError
        nil
      end

      # q: full teardown — kill every sb/ session (Tmux.kill_all), our own last so
      # the sweep finishes before this process dies with it. Guarded by a y/N
      # confirm because q meant "hide" until recently — an unconfirmed q just stays
      # in the loop (returns true). Confirmed, we return false too, so a no-server
      # quit (nothing to kill) still drops out cleanly.
      def quit
        return true unless confirm("quit all switchboard sessions? (agents resume when switchboard starts again)")

        Workspaces.prepare_quit(@config)
        Workspaces.quit_all
        false
      end

      # Flip a project's fold, writing through to the shared store so every other
      # window's sidebar picks it up on its next reload (a switch-in poke, or a
      # while-visible scan). The in-memory set is updated too for same-frame feedback.
      def toggle_collapse(project)
        if @collapsed.include?(project)
          @collapsed.delete(project)
          Collapse.expand(project)
        else
          @collapsed.add(project)
          Collapse.collapse(project)
        end
        recompute_rows
        Tmux.broadcast_warm(except: ENV["TMUX_PANE"]) # other sidebars repaint the fold now (no switch-in flash)
      end

      # H: flip the full header on/off for EVERY session. Like the project fold it
      # writes through to the shared store (FullHeader), so every other window's
      # sidebar picks it up on its next reload (a switch-in poke or a while-visible
      # scan); the in-memory flag flips too for same-frame feedback in this pane (the
      # next render reads it). No recompute — only the header lines change, not @rows.
      def toggle_full_header
        @full_header = !@full_header
        @full_header ? FullHeader.enable : FullHeader.disable
        Tmux.broadcast_warm(except: ENV["TMUX_PANE"]) # other sidebars repaint the header now
      end

      # z: fold/unfold EVERY workspace's branch-history rows tree-wide (issue #107).
      # Global, regardless of the cursor. Like the project fold and the full-header
      # toggle it writes through to the shared store (BranchFold) so every other
      # window's sidebar picks it up on its next reload, and flips the in-memory flag
      # for same-frame feedback. Unlike those it DOES recompute_rows — folding changes
      # which rows are visible. The cursor then re-anchors to the row it was on by path:
      # folding from a branch row lands you on that workspace's row (the branch rows it
      # shared a path with are gone), so `z` doesn't jump you somewhere unrelated.
      def toggle_branch_fold
        here = current&.path
        @fold_branches = !@fold_branches
        @fold_branches ? BranchFold.fold : BranchFold.unfold
        recompute_rows
        i = @rows.index { |n| n.path == here } if here
        @cursor = i if i
        Tmux.broadcast_warm(except: ENV["TMUX_PANE"]) # other sidebars repaint the fold now
      end

      def switch(node)
        wt = Worktree.new(project: node.project, path: node.path, branch: node.branch,
                          dirty: false, pr: node.pr, base: nil, primary: false)
        fresh = Tmux.session_for(wt).nil?
        start = entry_command(node, wt)
        Tmux.go(wt, start: start)
        @painted = nil # tmux's children share this pane: an error one printed sits under the frame
        Resume.launched(node.path) if fresh && @entry_resumes
        drop_queued_keys
      end

      # The pane is leaving, so what's queued was aimed at a sidebar you can no longer see, and n ↵
      # there would build a real workspace. tmux pokes aren't keys, so they still run. A paste
      # goes silently: the pane is leaving, so no notice.
      def drop_queued_keys
        @typeahead = @typeahead.to_a.select { |key| Input::POKE_BYTES.include?(key) }
        loop do
          items = input_items($stdin.read_nonblock(Input::READ_BYTES))
          @typeahead.concat(items.select { |key| Input::POKE_BYTES.include?(key) })
        end
      rescue IO::WaitReadable, IOError, SystemCallError
        nil
      end

      # What a FRESH session for this workspace runs. Normally the agent; but a dispatched
      # build whose setup hasn't succeeded — failed, canceled (D12), or still in flight
      # with its session gone — gets a plain shell with the reason instead, so
      # re-entering it can't start an agent on a half-built tree.
      #
      # A workspace whose agent's conversation was recorded resumes it (Resume.for_open). One
      # that can't, for a reason worth knowing, says why in the pane before the fresh start.
      def entry_command(node, wt)
        @entry_resumes = false
        rec = @creation_for[node.path]
        if Creation.certified?(rec)
          resume, reason = Resume.for_open(@config, wt)
          if resume
            @entry_resumes = true
            return resume
          end

          # A `{task}` template never reaches the shell raw: re-entry has no task, so it
          # resolves to the bare command.
          fresh = Creator.agent_command(@config.session_command_for(node.project), "").first
          return fresh if %i[no_record opted_out].include?(reason) || fresh.nil?

          return "echo #{Shellwords.escape("switchboard: starting fresh, not resuming: #{Resume.describe(reason)}")}; #{fresh}"
        end

        note = case rec["state"]
               when "canceled" then Creation.notice(:reentry_canceled)
               when "failed" then Creation.notice(:reentry, Creation.row_reason(rec))
               else Creation.notice(:reentry_building)
               end
        "echo #{Shellwords.escape(note)}"
      end

      # Fire-and-forget a `gh` command that may hit the network, off the paint loop.
      # Detached, not `system`: gh resolves the PR/repo against the API before opening
      # the browser, so a slow network would otherwise freeze the loop. spawn raises
      # (unlike system) if the dir or `gh` is missing, so swallow that to keep the UI
      # alive — nothing opens on failure. Shared by open_pr and open_repo.
      def spawn_gh(*args, chdir:)
        Process.detach(Process.spawn("gh", *args, chdir: chdir, out: File::NULL, err: File::NULL))
      rescue SystemCallError
        nil
      end

      # o: open the highlighted workspace/branch's PR in the browser. Runs in the
      # worktree dir so `gh` infers the repo. No PR for the branch ⇒ gh exits quietly
      # and nothing opens (over SSH, the worker says so).
      def open_pr
        node = current
        return unless node && node.kind != "proj"

        branch = node.branch.to_s
        return if branch.empty? || branch.start_with?("-") # never hand a dash-led name to gh as a flag

        open_where_you_are(node, "pr", branch) { spawn_gh("pr", "view", branch, "--web", chdir: node.path) }
      end

      # O: open the highlighted row's repo in the browser (sibling to o/PR). Unlike o
      # this rides every kind — every worktree resolves to the same repo — so it works
      # on the project header too. browse_args picks repo-home vs the row's branch.
      def open_repo
        node = current
        args = Actions.browse_args(node)
        return unless args
        return if node.creation && !File.directory?(node.path) # still building: no folder to ask gh from

        kind = node.kind == "proj" ? "project" : "repo"
        open_where_you_are(node, kind, args[2]) { spawn_gh(*args, chdir: node.path) } # args[2]: the --branch, if any
      end

      # gh opens the browser on this machine. When the key came over SSH that's the wrong one, so
      # a worker sends the link to that terminal instead, and nothing opens here even if it can't.
      def open_where_you_are(node, kind, branch)
        client = OpenLink.remote_client(ENV["TMUX_PANE"]) or return yield
        return if OpenLink.spawn_worker(client, node.path, kind, branch)

        Tmux.notify(OpenLink::SPAWN_FAILED, client: client.name)
      end

      # n: dispatch a workspace in the background. Ask for a TASK (never a name — #94/#114
      # deferred naming stands: it still gets a placeholder the agent or `r` renames),
      # reserve a free placeholder, write the Creation record and hand everything slow to
      # a detached `create-workspace` worker. Nothing here builds or touches the network
      # (reserving a name is only local branch/session lookups), so the loop never
      # freezes, and we never switch you in: the row appears as ◌ and pings when it's
      # ready (or ✘ if it isn't). A blank ↵ is a bare create (no task); Esc
      # cancels. The cursor stays on the row it was on (DR1).
      def create
        node = current or return

        task = prompt_line("#{node.project} task", hint: " (↵ = no task · esc)", task: true)
        return if task.nil?

        rec = begin
          Creator.dispatch(@config, node.project, task)
        rescue SystemCallError, IOError
          nil # an unwritable state dir (permissions, disk full): say so, keep the sidebar
        end
        return flash("no free workspace name — try again") if rec == :no_name
        return flash("couldn't record the dispatch") unless rec.is_a?(Hash)

        flash(Creator::SPAWN_FAILED) unless Creator.spawn_worker(rec["id"])
        Tmux.broadcast_warm(except: ENV["TMUX_PANE"]) # every other pane shows the ◌ row now
        keep_cursor { reload }
      end

      # Run a reload without moving the selection off the row it's on, even when a new
      # row lands above it. The row itself can go (an agent deleted its branch, another pane
      # its workspace); restore_cursor says where the selection goes then.
      def keep_cursor
        here = current && [row_key(current), current.project]
        yield
        restore_cursor(*here) if here
      end

      # A workspace's branch rows share its path, so they're told apart by branch; a
      # workspace row isn't (its branch can change between reloads).
      def row_key(node)
        [node.kind, node.path, node.project, (node.branch if node.kind == "br")]
      end

      # J/K: move the selected workspace within its project, or the selected project, by
      # `delta` rows (a count), clamped at the ends. The order lives on disk (Order,
      # ProjectOrder), so every other sidebar follows on the broadcast.
      def move_row(delta)
        node = current or return
        node.kind == "proj" ? move_project(node.project, delta) : move_workspace(node, delta)
      end

      # Ranks sort lowest first. The moved workspace gets a rank between its new
      # neighbours: one write. Only real rows count: a ◌ row git doesn't list yet stays
      # pinned at the bottom, and a row being deleted is passed over.
      def move_workspace(node, delta)
        all = @nodes.select { |n| n.kind == "ws" && n.project == node.project && !n.creation }
        rows = all.reject { |n| @pending_delete.include?(n.path) }
        from = rows.index { |n| n.path == node.path } or return
        to = (from + delta).clamp(0, rows.size - 1)
        return if to == from

        ranks = workspace_ranks(node.project)
        others = rows.reject.with_index { |_, i| i == from }
        above = to.zero? ? nil : others[to - 1].path
        below = others[to]&.path
        rank = slot_rank(ranks, above, below)
        unless rank
          return unless renumber(all, ranks)

          rank = slot_rank(ranks, above, below)
        end
        return order_unsaved(Order.state_dir, "the new rank wouldn't fit") unless rank
        return if (why = Order.set(node.path, rank)) && order_unsaved(Order.state_dir, why)

        rebuild
        @cursor = @rows.index { |n| n.kind == "ws" && n.path == node.path } || @cursor
        Tmux.broadcast_warm(except: ENV["TMUX_PANE"]) # every other sidebar shows the new order now
      end

      # A rank strictly between the row above (lower) and the one below, or past the end;
      # nil when the gap is used up (or a neighbour's rank is unusable), so the caller renumbers.
      def slot_rank(ranks, above, below)
        lo = above && ranks[above]
        hi = below && ranks[below]
        rank = if above.nil? then hi - Order::STEP
               elsif below.nil? then lo + Order::STEP
               else (hi + lo) / 2.0
               end
        rank if Order.usable?(rank) && (hi.nil? || rank < hi) && (lo.nil? || rank > lo)
      rescue NoMethodError, TypeError
        nil
      end

      # Respace every real workspace in the project above its highest rank, keeping their
      # order, written bottom-up: after each write the rewritten ones still sit below the
      # rest in order, so a failure part-way shuffles nothing. Updates `ranks` in place.
      def renumber(all, ranks)
        top = all.map { |n| ranks[n.path] || 0.0 }.max || 0.0
        all.each_with_index.reverse_each do |n, k|
          rank = top + (k + 1) * Order::STEP
          if (why = Order.set(n.path, rank))
            order_unsaved(Order.state_dir, why)
            return false
          end
          ranks[n.path] = rank
        end
        true
      end

      # { path => rank } as the Model sorted them.
      def workspace_ranks(project)
        trees = @model.projects.find { |p| p.name == project }&.worktrees || []
        trees.each_with_object({}) { |w, h| h[w.path] = w.rank if w.rank }
      end

      # Every configured project keeps its slot, hidden ones included: only the shown ones
      # reorder, so a project whose folder is briefly missing doesn't lose its place.
      def move_project(name, delta)
        shown = @model.projects.map(&:name)
        from = shown.index(name) or return
        to = (from + delta).clamp(0, shown.size - 1)
        return if to == from

        moved = shown.dup
        moved.insert(to, moved.delete_at(from))
        queue = moved.dup
        full = ProjectOrder.sort(@config.projects).filter_map { |row| ProjectOrder.name_of(row) }
                           .map { |n| shown.include?(n) ? queue.shift : n }
        return if (why = ProjectOrder.write(full)) && order_unsaved(ProjectOrder.path, why)

        rebuild
        @cursor = @rows.index { |n| n.kind == "proj" && n.project == name } || @cursor
        Tmux.broadcast_warm(except: ENV["TMUX_PANE"])
      end

      # Never silent: what failed, where, and what to do. True, for `return if ... && ...`.
      def order_unsaved(where, why)
        Tmux.notify("switchboard: couldn't save the order (#{where}: #{why}); check that folder is writable, or run switchboard doctor")
        true
      end

      # a: register a new project. n only makes worktrees *inside* a project, so
      # this is the keyboard path to the first project — switchboard can now stand
      # up from an empty sidebar with no CLI round-trip. Three modes: point at a
      # repo already on disk, clone one from a URL, or create a brand-new one.
      def add
        rows, cols = winsize
        menu = trunc("add — [l] local · [c] clone · [n] new · [f] folder", cols)
        paint_untracked(paint_row(rows, menu, cols), "\e[#{rows};#{prompt_caret(menu, cols)}H\e[?25h")
        choice = read_char(leaving_closes: true)
        write_modes("\e[?25l")
        case choice&.downcase
        when "l" then add_local
        when "c" then add_clone
        when "n" then add_create
        when "f" then add_folder
        else reload_in_place
        end
      end

      # Register an existing local repo by path. Name derives from its basename.
      def add_local
        path = prompt_line("path to an existing git repo")
        return reload_in_place if blank_input?(path)

        _, err = Registrar.register(@config, path)
        after_project_change(err)
      end

      # Clone a URL under projects_root, then register it. The clone blocks the
      # paint loop (like delete/rename do) — fine, it's a deliberate action.
      def add_clone
        url = prompt_line("git URL to clone")
        return reload_in_place if blank_input?(url)

        rows, cols = winsize
        paint_untracked(paint_row(rows, trunc("cloning #{url}…", cols), cols))
        _, err = Registrar.clone(@config, url)
        after_project_change(err)
      end

      # Create a brand-new empty repo under projects_root, then register it — the
      # third add mode. No name prompt beyond the repo name; you drop into `n` from
      # here to start the first worktree.
      def add_create
        name = prompt_line("name for the new repo")
        return reload_in_place if blank_input?(name)

        _, err = Registrar.create(@config, name)
        after_project_change(err)
      end

      # A folder project (no git): its sessions are subfolders. Claude's one-time trust
      # question comes with its first session, as with a git project (Creator.launch).
      def add_folder
        name = prompt_line("name for the folder project")
        return reload_in_place if blank_input?(name)

        _entry, err = Registrar.create_folder(@config, name)
        after_project_change(err)
      end

      # Shared tail of the add verbs: surface any error, re-read the now-grown
      # config so the new project shows on the next rebuild (@config is otherwise
      # cached for the session), repaint, and poke every other window's sidebar to
      # re-read too (their rebuild's refresh_config picks it up), instead of the
      # project only appearing there after a sidebar respawn.
      def after_project_change(err)
        flash(err.respond_to?(:fix) && err.fix ? "#{err}: #{err.fix}" : err) if err
        reload_config
        reload_in_place
        Tmux.broadcast_warm(except: ENV["TMUX_PANE"])
      end

      # Re-read config from disk so a freshly added project shows on the next
      # rebuild (@config is otherwise cached for the session). Config.new no longer
      # raises on malformed YAML (it degrades to empty + records load_error), so keep
      # the last good @config on a parse error and return the error for the caller to
      # surface; nil on a clean reload. Stamp the file's mtime we're reading so the
      # mtime-gated refresh_config (in rebuild) doesn't immediately re-parse the same
      # file — the explicit force-read and the lazy change-gate share one baseline.
      def reload_config
        @config_mtime = config_mtime
        fresh = Config.new
        @config = fresh unless fresh.load_error
        fresh.load_error
      end

      # Re-read config from disk when the file changed since we last read it — so a
      # project added/removed in ANOTHER session (or a hand-edit outside the `e`
      # editor) lands on this sidebar's next reload/warm, not only when its process is
      # respawned (the cross-session "new project doesn't show" gap). Called from
      # rebuild, the one chokepoint every reload path funnels through (switch-in poke,
      # the ~15s tree-tick, the off-screen warm). mtime-gated: an unchanged config
      # costs a single stat, never a YAML parse, so the frequent C-l reload stays as
      # cheap as it was when it never re-read config at all. Adopts the new @config
      # only on a clean parse (keeps the last good one on a syntax slip, like
      # reload_config); the mtime is stamped either way so a known-broken file isn't
      # re-parsed every rebuild until it changes again.
      def refresh_config
        mtime = config_mtime
        return if mtime == @config_mtime

        @config_mtime = mtime
        fresh = Config.new
        @config = fresh unless fresh.load_error
      end

      # mtime of the config file (nil when there's none yet) — the change signal
      # shared by refresh_config's gate and warm_fingerprint's config entry.
      def config_mtime
        File.mtime(Config.path).to_f
      rescue SystemCallError
        nil
      end

      # e: edit config.yml in its own pane beside the home sidebar, then return to
      # wherever we are now. Scaffold first so there's always a real file to edit.
      # The editor owns its OWN throwaway pane (not this narrow strip, not the
      # shared home shell), so there's no raw-mode dance and we just stay a live
      # tree. The editor is left UNescaped (Editor::SHELL_COMMAND) so the spawned
      # shell expands $EDITOR at run time, not this sidebar process. The trailer —
      # run in that pane after :q — switches the client back to this session and
      # pokes its sidebar to re-read config (Ctrl-R), so a changed session_command /
      # new project shows the moment you quit.
      def edit_config
        Config.scaffold
        bin    = Shellwords.escape(ENV["SWITCHBOARD_BIN"] || "switchboard")
        path   = Shellwords.escape(Config.path)
        origin = Shellwords.escape(Tmux.session_of.to_s) # the session `e` was pressed from
        Editor.edit_in_home("#{Editor::SHELL_COMMAND} #{path}; #{bin} reload-config #{origin}")
      end

      # Re-read the (possibly hand-edited) config and rebuild — driven by the
      # dedicated post-edit poke (Ctrl-R) after `e`'s editor exits. Guard the parse:
      # the whole point of `e` is editing raw YAML, so a syntax slip is expected.
      # reload_config keeps the last good @config on a parse error and hands back the
      # message; surface it on tmux's status line — visible even when focus isn't on
      # the tree — rather than tear the sidebar down.
      def reload_config_and_rebuild
        if (err = reload_config)
          return Tmux.notify("switchboard: config not reloaded — #{err}")
        end

        # Also a catch-up: `e` switches the client to home to edit, so this sidebar
        # was off-screen with a frozen baseline while the (visible) home sidebar
        # rang any completions. Reload silently on the Ctrl-R return — else those
        # already-heard completions re-ring here, the same duplicate this fix kills.
        # C-r is sent only after the client is switched back to us, so we're on screen:
        # mark visible (consume the off->on edge so tick won't reload again, ungate paint).
        set_visible(true)
        keep_cursor { reload(announce_sounds: false) } # the edit may have added rows above the cursor
      rescue StandardError => e
        Tmux.notify("switchboard: config not reloaded — #{e.message}")
      end

      # d: remove the highlighted thing. On a project header that's
      # remove_project (unregister + close its sessions); on a workspace it's
      # delete (drop the worktree). The legend's `d` label tracks the row kind.
      def remove
        node = current
        return unless node
        return remove_project(node) if node.kind == "proj"
        return dismiss_dispatch(node) if node.creation

        delete
      end

      # d on a synthetic row: a ✘ is dismissed (acked, then GC'd — a row is synthetic only
      # when git lists no tree there, so no un-set-up checkout is left to guard); a build
      # still in flight is canceled — the worker stops at its next step. The row can lag the build by a
      # tree-tick, so re-read the record: one that has since grown a worktree is torn
      # down like a real delete (its session, setup or agent may already be running), and
      # one that has since finished just needs the reload that shows its real row.
      def dismiss_dispatch(node)
        rec = (snap = @creation_for[node.path]) && Creation.find(snap["id"]) or return reload_in_place
        if rec["state"] == "failed"
          Creation.ack(rec["id"])
        elsif Creation::PRE_READY.include?(rec["state"])
          return unless confirm("cancel #{node.name}?")

          # Only tear down if the cancel landed: the build may have reached ready while
          # the confirm was up, and then it's a live workspace — d on its real row (with
          # the dirty check) is how that goes.
          canceled = Creation.transition(rec["id"], from: Creation::PRE_READY, to: :canceled)
          discard_built(canceled) if canceled&.dig("worktree_added")
        end
        Tmux.broadcast_warm(except: ENV["TMUX_PANE"])
        reload_in_place
      end

      def discard_built(rec)
        project = @config.project(rec["project"]) or return
        Tmux.kill(Worktree.new(project: rec["project"], path: rec["path"]))
        if WorkspaceList.folder?(project["path"], project["kind"])
          files = WorkspaceList.user_entries(rec["path"])
          return flash("kept #{rec['name']}: it holds files — d on its row deletes it") unless files&.empty?

          return start_folder_removal(project["path"], rec["path"], files_approved: false)
        end
        # Setup or the agent may already have written there: remove only a tree that's
        # still untouched, else keep it (re-entry stays a plain shell) for d on its row,
        # which asks before forcing.
        unless Creator.untouched?(rec["path"], project["base_ref"])
          return flash("kept #{rec['name']}: it has changes — d on its row deletes it")
        end

        # The branch actually checked out there — a dir-only rename (the branch was
        # pushed) leaves it on the placeholder, so the record's name would be wrong.
        branch = Git.current_branch(rec["path"])
        branch = nil if branch.empty? || branch == "HEAD"
        start_removal(project["path"], rec["path"], branch, force_branch: true)
      end

      # Remove a project from the registry and close its sessions (the keyboard
      # path to what you'd otherwise do by hand-editing config.yml). Unregistering
      # is pure config surgery — the repo and its worktrees on disk are untouched —
      # but its sb/ sessions are torn down here: once the project is gone from the
      # registry, prune (which reconciles only against registered projects) can
      # never reach them, so they'd orphan for good.
      #
      # Removing the project you're standing in would kill the very session this
      # sidebar runs in. Like workspace delete, fall back to home first; the home
      # sidebar then drives. Home rebuilds from git, which won't show a config
      # change, so poke it to re-read the now-smaller config — BEFORE the kill, or
      # our own death aborts the poke.
      def remove_project(node)
        name = node.project
        return unless @config.project(name)
        return unless confirm("remove #{name}? (closes its sessions)")

        # Unregister first and bail on failure — never kill sessions while the
        # config still lists the project (a write error with the config stale
        # would otherwise leave a registered project with no sessions). The guard
        # above makes the error unreachable today, but it keeps the kill honest.
        _, err = Registrar.unregister(@config, name)
        return flash(err) if err

        Creation.cancel_all(projects: [name]) # its in-flight builds stop before the kill

        # Every other window's sidebar caches its own @config; poke them all to
        # re-read so the removed project disappears there too (their rebuild's
        # refresh_config drops it). Fired before the kill/eject so our own imminent
        # death can't abort it — like the home C-r poke below.
        Tmux.broadcast_warm(except: ENV["TMUX_PANE"])

        ejecting = Tmux.session_of.to_s.start_with?(Tmux.session_prefix(name))
        Tmux.go_home if ejecting
        Tmux.poke_sidebar_of(Tmux::HOME, reload_config: true) if ejecting
        Tmux.kill_project_sessions(name)
        return if ejecting

        reload_config
        reload
      end

      # Delete a workspace: hide its row instantly and hand the slow `git worktree
      # remove` (an inline rm -rf of node_modules et al.) to a detached daemon, so the
      # input loop never freezes — the whole point of this path (the delete-hang fix).
      # git owns the removal's correctness (dirty/submodule, a lock you set, freeing the
      # branch) — only our own un-set-up build's lock is forced past (`unfinished_at?`);
      # we decide whether to force-confirm, which local branches go with it
      # (WorkspaceBranches) and where the row goes.
      def delete
        node = current
        return unless node && node.kind == "ws"

        project = @config.project(node.project)
        return unless project

        repo = project["path"]
        label = node.name
        return delete_folder_session(node, repo) if WorkspaceList.folder?(repo, project["kind"])

        base = project["base_ref"]
        branches = WorkspaceBranches.plan(repo, node.path, base)
        listing = branches && WorkspaceBranches.listing(branches, base)
        question = "delete #{label}?"
        # No branch is force-deleted unless it was listed, and the prompt says when they stay.
        # Too many to list, or no way to tell which, the workspace can still go.
        if listing && paint_above_prompt(listing)
          drain_input unless listing.empty? # a y typed before the list appeared never saw it
        else
          question = "delete #{label}, keep its branches?"
          branches = []
        end
        return unless confirm(question)

        # Fail-CLOSED clean check (Git.clean?, not the fail-open Git.dirty?): an
        # undeterminable git-status state prompts to force rather than silently
        # skipping the guard. Porcelain skips ignored dirs, so this stays fast.
        return if !Git.clean?(node.path) && !confirm("#{label} has uncommitted changes — force?")

        # A build still in flight here stops first, so its launcher can't start an agent
        # in (or GC ring ✘ for) a workspace you just deleted on purpose.
        rec = @creation_for[node.path]
        if rec
          Creation.transition(rec["id"], from: Creation::PRE_READY, to: :canceled)
          Creation.ack(rec["id"]) # seen and deleted: its ✘ must not come back once the tree is gone
        end
        worktree = Worktree.new(project: node.project, path: node.path, branch: node.branch,
                                dirty: false, pr: nil, base: nil, primary: false)
        # Found by its folder BEFORE removal: the reaper drops the folder and its stored
        # name, after which a renamed workspace's session can't be found.
        session = Tmux.session_for(worktree)
        start_removal(repo, node.path, node.branch, branches: branches) # marks + hides the row, spawns the reaper

        # If we're deleting the very session we're attached to, killing it would
        # eject us from switchboard (this sidebar lives inside it). Fall back to
        # the persistent home session first, then kill — "the one you're in, last".
        # Our process dies with that session, so home's own sidebar drives from here
        # (it hydrates the PendingDelete hide, and the reaper's broadcast_warm repaints
        # every pane once the removal lands). hooks_only on the non-current reload skips
        # the intermittent lsof fallback (the other dots refresh on the next tick).
        current = Tmux.session_of
        deleting_current = !current.nil? && current == session
        if deleting_current
          Tmux.go_home
          Tmux.send_clients_home("=#{session}")
          Tmux.kill(worktree, session)
        else
          Tmux.send_clients_home("=#{session}") if session
          Tmux.kill(worktree, session)
          reload_in_place(hooks_only: true)
        end
      end

      PREVIEW_CAP = 5_000 # entries the confirm looks at before saying its counts are partial

      # A folder session has no git to say what's unsaved: what's in it besides
      # switchboard's own files is shown (how many, how big, the newest), and confirming
      # approves removing it. The reaper does the rest in order (Workspaces.remove_folder!).
      def delete_folder_session(node, repo)
        files = WorkspaceList.user_entries(node.path)
        approved = files.nil? || files.any?
        if approved
          scan = WorkspaceList.scan(node.path, cap: PREVIEW_CAP, whole: false) # the reap checks the rest
          linked = Deletion.linked_worktrees(node.path, scan) unless scan.partial
          return flash("#{node.name}: #{linked.what} — delete it with `switchboard delete`") if linked
          # Never asked about files it couldn't show.
          return flash("#{node.name}: too much to show here — see it with `switchboard delete #{node.name}`") unless paint_above_prompt(folder_preview(scan, files))

          drain_input
          return unless confirm("delete #{node.name} with its files?")
        else
          return unless confirm("delete #{node.name}?")
        end

        rec = @creation_for[node.path]
        if rec
          Creation.transition(rec["id"], from: Creation::PRE_READY, to: :canceled)
          Creation.ack(rec["id"])
        end
        worktree = Worktree.new(project: node.project, path: node.path, branch: nil, dirty: false, pr: nil, base: nil, primary: false)
        session = Tmux.session_for(worktree)
        deleting_current = !(current = Tmux.session_of).nil? && current == session
        Tmux.kill(worktree, session) unless ENV["SWITCHBOARD_BIN"] || deleting_current # an inline removal waits on it
        start_folder_removal(repo, node.path, files_approved: approved)
        Tmux.go_home if deleting_current
        Tmux.send_clients_home("=#{session}") if session
        Tmux.kill(worktree, session)
        reload_in_place(hooks_only: true) unless deleting_current
      end

      # What the confirm shows: escaped, one name a line, never following a link.
      def folder_preview(scan, files)
        floor = scan.partial ? "at least " : ""
        lines = ["holds #{floor}#{scan.count} file(s), #{floor}#{human_bytes(scan.bytes)}"]
        if scan.newest
          lines << "newest: #{Deletion.escape(scan.newest)} (#{age(scan.newest_at)} ago)"
        end
        lines.concat(scan.repos.first(3).map { |r| "contains a git repository at #{Deletion.escape(r)}" })
        lines << "… and #{scan.repos.size - 3} more git repositories" if scan.repos.size > 3
        shown = Array(files).first(5).map { |f| "  #{Deletion.escape(f)}" }
        shown << "  … #{files.size - 5} more" if files && files.size > 5
        lines + shown
      end

      def age(time)
        secs = (Time.now - time).to_i.clamp(0, nil)
        return "#{secs}s" if secs < 60
        return "#{secs / 60}m" if secs < 3600
        return "#{secs / 3600}h" if secs < 86_400

        "#{secs / 86_400}d"
      end

      def human_bytes(n)
        return "#{n} B" if n < 1024

        size = n.to_f
        unit = %w[KB MB GB TB].find do |_|
          size /= 1024
          size < 1024
        end
        format("%.1f %s", size, unit || "TB")
      end

      # The folder reap: its row hides now, and the daemon outlives this session's kill.
      # No binary to spawn: the same removal, inline.
      def start_folder_removal(repo, path, files_approved:)
        bin = ENV["SWITCHBOARD_BIN"]
        unless bin
          why = Workspaces.remove_folder!(repo, path, files_approved: files_approved)
          return flash("kept it: #{why}") if why

          return
        end

        PendingDelete.mark(path)
        @pending_delete.add(path)
        args = [bin, "reap-worktree", repo, path, "", Workspaces::FOLDER_REAP]
        args << Workspaces::FILES_APPROVED if files_approved
        Process.detach(Process.spawn(*args, pgroup: true, in: File::NULL, out: File::NULL, err: File::NULL))
      rescue SystemCallError
        PendingDelete.clear(path)
        @pending_delete.delete(path)
        why = Workspaces.remove_folder!(repo, path, files_approved: files_approved)
        flash("kept it: #{why}") if why
      end

      # Hand the removal to the background `reap-worktree` daemon and hide the row now
      # (a shared PendingDelete marker, so every window's sidebar hides it). Falls back
      # to a SYNCHRONOUS removal (the old inline hang, but correct) when we can't
      # self-invoke — no SWITCHBOARD_BIN, or the spawn raises — so delete always works.
      def start_removal(repo, path, branch, force_branch: false, branches: nil)
        bin = ENV["SWITCHBOARD_BIN"]
        return Workspaces.remove!(repo, path, branch, force_branch: force_branch, branches: branches) unless bin

        PendingDelete.mark(path)      # shared: hides the row in every pane
        @pending_delete.add(path)     # ...and this pane same-frame, before the reaper runs
        args = [bin, "reap-worktree", repo, path, branch.to_s]
        args << "--force-branch" if force_branch
        args.concat(WorkspaceBranches.to_args(branches)) if branches
        # Its own process group: the session kill that follows hangs up this pane's group, and
        # would take the reaper with it if it hadn't daemonized yet.
        Process.detach(Process.spawn(*args, pgroup: true, in: File::NULL, out: File::NULL, err: File::NULL))
      rescue SystemCallError
        PendingDelete.clear(path)     # spawn failed: un-hide and remove synchronously instead
        @pending_delete.delete(path)
        Workspaces.remove!(repo, path, branch, force_branch: force_branch, branches: branches)
      end

      # Rename a workspace: its stored name, branch, session and Claude title; the folder
      # never moves. Shares the core with `switchboard rename` via Rename; the sidebar
      # reloads on every outcome.
      def rename
        node = current
        return unless node && node.kind == "ws"
        project = @config.project(node.project)
        return unless project

        newname = prompt_line("rename #{node.name} to")
        return reload_in_place if blank_input?(newname)

        # The CLI warns these to stderr; the sidebar can't (stderr would paint over
        # the TUI), so flash on the bottom row — a silent reload would leave a failed
        # rename looking like nothing happened.
        result = Rename.perform(@config, node.project, node.path, newname)
        msg = rename_error(result)
        flash(msg) if msg
        # The agent there is about to see /rename appear; tell YOU it's switchboard's.
        # The status line, not flash: flash waits for a key on every rename.
        Tmux.notify("switchboard: any live Claude session there will be renamed too, #{SessionName::WHEN}") if result.spawned
        reload_in_place
      end

      # Bottom-row message for a non-success rename, or nil when it succeeded (the
      # reloaded tree is feedback enough; :unchanged is not an error).
      def rename_error(result)
        case result.status
        when :exists then "#{result.name} is taken by #{result.detail}"
        when :branch_exists then "branch #{result.detail} already exists — pick another name"
        when :invalid then "invalid name — letters/digits/. - _, no /, and a valid git branch"
        when :partial then "renamed; the tmux session kept its old name until you switch to it"
        when :building then "still creating… rename once it's ready"
        when :deleting then "it's being deleted"
        when :stale_peers then "a sidebar runs older code — run `switchboard reload-sidebars`, then rename"
        when :panes_unknown then "tmux couldn't list its panes — retry the rename"
        when :names_unreadable then "can't read the names store #{result.detail}"
        when :listing_failed then "can't list #{result.detail}'s worktrees"
        when :rollback_failed then "rename failed and the branch is now #{result.detail[1]} — run `switchboard doctor`"
        when :failed then "couldn't save the name: #{result.detail}"
        end
      end
    end
    include Actions
  end
end
