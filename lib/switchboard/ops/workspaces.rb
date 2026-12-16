# frozen_string_literal: true

module Switchboard
  # What deleting a workspace and quitting switchboard do, for both front-ends. The confirms
  # and flashes stay in the sidebar, and the prints stay in the CLI.
  module Workspaces
    module_function

    # The folder reap's flags on `reap-worktree` (argv is a contract between a sidebar and its own binary).
    FOLDER_REAP = "--folder"
    FILES_APPROVED = "--files-approved"

    # Just before quit_all: note which workspaces are running so the next start brings them
    # back (Restore), stop a restore that's still running, and say what will come back:
    # [will resume, [[worktree, code]] that won't].
    def prepare_quit(config)
      wts = Model.new(config, with_dirty: false).projects.flat_map(&:worktrees).reject(&:primary)
      Restore.before_quit(config, wts)
    rescue StandardError
      [0, []]
    end

    # Tear down every sb/ session. Returns the sessions it killed. Cancels first: an in-flight
    # build must not open a session after the kill.
    def quit_all
      Creation.cancel_all
      AgentState.clear_all    # killing every agent makes their last hook state stale — drop it now
      Monitoring.clear_all    # ...and every monitoring declaration is now stale too
      Notify.clear_all        # ...and any pending "come look" alert is moot once the agents are gone
      OffstageHold.clear_all  # ...and any held ◷ chime: the background work it waited on died with them
      PendingDelete.clear_all # ...and any in-flight delete's row-hide (the daemon still finishes the removal)
      Tmux.kill_all
    end

    # Remove a worktree and the branches that go with it. `branches:` is what you confirmed
    # deleting with the workspace, and a failed removal keeps them all. Without it (a canceled
    # dispatch, an older caller) `delete_branch` is the safe `-d`: git refuses a still-checked-out
    # or unmerged branch, even after a failed removal. `force_branch:` is for a
    # dispatched tree already proven untouched (nothing past its base): a placeholder branch
    # never reads as merged into your local base, so the safe -d would leak one per canceled build.
    #
    # Like `switchboard delete`, it writes a receipt first and, once git no longer lists the
    # tree, forgets everything switchboard kept for it (Deletion.forget), so a reaper killed
    # mid-delete is finished by the next delete or prune. The removal stays forced: `d`'s
    # confirm already accepted a dirty tree.
    def remove!(repo, path, branch, force_branch: false, branches: nil)
      real = Paths.real_or_self(path)
      receipt = reaper_receipt(repo, path, real, branches)
      removed = Git.remove_worktree(repo, path, force: true, locked: Creation.unfinished_at?(path))
      trees = WorkspaceList.trees(repo, strict: true)
      gone = removed && trees && trees.none? { |w| Paths.real_or_self(w[:path]) == real }
      unless gone
        DeleteReceipt.delete(real) if receipt && trees # verified still there: nothing to recover
        return branches ? nil : Git.delete_branch(repo, branch, force: force_branch)
      end

      out = Deletion.forget(receipt || receipt_fields(repo, path, real, branches))
      Git.delete_branch(repo, branch, force: force_branch) unless branches
      DeleteReceipt.delete(real) if out.failed.empty?
      report_kept(out.kept)
    end

    # A folder session, for the sidebar's `d`, in the order `switchboard delete` keeps:
    # claim the receipt (none, no delete), wait for the session the sidebar just killed to
    # close (and, with `files_approved`, for what ran in it to exit: up to `wait` seconds
    # each), check what's in the folder, then remove it. Without `files_approved` only
    # switchboard's own files go (WorkspaceList.remove_own), so a file written after the
    # confirm keeps the folder. A git checkout in it linked to a folder outside always
    # keeps it. Returns nil when it's gone, else why it stayed (the caller says so).
    def remove_folder!(repo, path, files_approved: false, wait: Deletion::POST_CLOSE_WAIT)
      real = Paths.real_or_self(path)
      receipt = receipt_fields(repo, path, real, nil).merge("kind" => "folder", "phase" => "claimed")
      claimed = claim(receipt)
      return claimed unless claimed == true

      why = wait_closed(real, timeout: wait) ? remove_folder_files(repo, path, files_approved, wait: wait) : "its session didn't close"
      if why == PARTIAL # files were removed and some are left: delete and prune finish it from the receipt
        released = DeleteReceipt.write(receipt.merge("owner_pid" => nil, "owner_start" => nil)) # this process may live on (an inline reap)
        return released ? why : "#{why}, and its delete receipt couldn't be released: run `switchboard delete` once this sidebar restarts"
      end
      if why
        DeleteReceipt.delete(real)
        return why
      end

      out = Deletion.forget(receipt.merge("phase" => "removed"))
      DeleteReceipt.delete(real) if out.failed.empty?
      nil
    end

    def remove_folder_files(repo, path, files_approved, wait: Deletion::POST_CLOSE_WAIT)
      real = Paths.real_or_self(path)
      # First, so every check below sees the folder as the last process left it.
      running = files_approved && Dir.exist?(path) && still_running(real, timeout: wait)
      return nil unless Dir.exist?(path) # gone, whatever still runs where it was
      return running if running
      return "it's no longer a folder in its project" unless Paths.real_or_nil(File.dirname(path)) == Paths.real_or_nil(repo) && FolderMarkers.real_dir?(path)
      return "its session marker can't be read" unless FolderMarkers.read_session(path).is_a?(Hash) # as delete's [not-yours]

      if files_approved
        linked = Deletion.linked_worktrees(path, WorkspaceList.scan(path))
        return linked.what if linked

        running = still_running(real, timeout: 0) # the scan can take a while: anything started since?
        return running if running

        FileUtils.rm_rf(path, secure: true)
      elsif !WorkspaceList.remove_own(path)
        return "files appeared in it after the confirm"
      end
      File.exist?(path) ? PARTIAL : nil
    end

    PARTIAL = "couldn't remove all of it"

    # Claim the receipt as `delete` does, under the project's lock: true, or why not. A live
    # owner's receipt is another delete of it, and is never overwritten.
    def claim(receipt)
      Creation.with_project_lock(receipt["project"]) do
        cur = DeleteReceipt.read(receipt["real"])
        next "another delete of it is running" if cur && DeleteReceipt.owner_alive?(cur)

        DeleteReceipt.write(receipt) ? true : "couldn't write the delete receipt"
      end
    end

    # The sidebar kills the session after starting this (it may be the sidebar's own): wait
    # for it to close. False when it didn't, or tmux couldn't say: nothing is removed then.
    def wait_closed(real, timeout: Deletion::POST_CLOSE_WAIT)
      deadline = Time.now + timeout
      loop do
        live = Tmux.sessions_strict
        return true if live&.none? { |s| s[:path] && Paths.real_or_nil(s[:path]) == real }
        return false if Time.now >= deadline

        sleep 0.1
      end
    end

    # Anything still running in the folder after `timeout`, named, or nil once nothing is.
    # tmux drops the session before its agents have finished exiting, so they get the time
    # `delete` gives them. Like delete, the reap never signals one: the folder stays until
    # it's stopped.
    def still_running(real, timeout: Deletion::POST_CLOSE_WAIT)
      deadline = Time.now + timeout
      loop do
        table = Processes.table
        procs = table && Processes.in_tree(real, table: table)
        return nil if procs&.empty?

        if Time.now >= deadline
          return "couldn't check for processes still running in it" if procs.nil?

          return "#{Deletion.process_line(procs.first)} is still running in it"
        end
        sleep 0.1
      end
    end

    def reaper_receipt(repo, path, real, branches)
      receipt = receipt_fields(repo, path, real, branches)
      DeleteReceipt.write(receipt) ? receipt : nil
    end

    # The reaper's argv carries no project or record (it's a cross-version contract), so
    # both are found here, before the folder goes.
    def receipt_fields(repo, path, real, branches)
      repo_real = Paths.real_or_self(repo)
      project = Config.new.projects.find { |p| p["path"] && Paths.real_or_self(p["path"]) == repo_real }
      rec = Creation.for_path(real)
      name = project ? Worktree.new(project: project["name"], path: path).display_name : File.basename(path)
      { "path" => path, "real" => real, "project" => project&.dig("name").to_s, "repo" => repo, "name" => name,
        "record" => rec&.dig("id"), "token" => rec&.dig("token"), "server" => Creation.current_server,
        "branches" => (branches || []).map { |e| "#{e.sha}:#{e.name}" }, "phase" => "removed", "deleted" => [] }
        .merge(DeleteReceipt.owner)
    end

    # Runs after the row is gone, often from a daemon, so tmux is the only place to say so.
    def report_kept(kept)
      names = kept.select { |k| k.start_with?("branch ") }.map { |k| k.split(" ", 3)[1] }
      return if names.empty?

      Tmux.notify_everyone("switchboard: kept branch #{names.join(', ')} (in use or changed)", display_time: Tmux.display_time)
    end
  end
end
