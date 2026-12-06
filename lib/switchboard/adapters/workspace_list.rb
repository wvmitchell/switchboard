# frozen_string_literal: true

require "find"
require_relative "folder_markers"
require_relative "claude_hook"

module Switchboard
  # The one place a project's workspaces are listed. Every caller asks here rather than
  # asking git directly (test/git_listing_guard_test.rb), so a project with no git behind
  # it answers through the same seam. The shape is Git.worktrees' ([{path:, branch:,
  # bare:}]), nil under `strict` when the listing can't be read.
  #
  # A folder project (its config `kind`, or its project marker) lists its marked
  # subfolders, with `branch: nil` and the marker's `epoch` (nil when it can't be read).
  # It never falls through to git: a folder project nested in a repo would list that
  # repo's worktrees, so one whose project marker is gone lists nothing.
  module WorkspaceList
    module_function

    def trees(path, strict: false, kind: nil)
      return Git.worktrees(path, strict: strict) unless folder?(path, kind)

      sessions = FolderMarkers.project?(path) && FolderMarkers.sessions(path)
      return (strict ? nil : []) unless sessions

      sessions.map do |dir, marker|
        epoch = marker["epoch"] if marker.is_a?(Hash)
        { path: dir, branch: nil, bare: false, folder: true, epoch: epoch, id: marker.is_a?(Hash) ? marker["id"] : nil }
      end
    end

    def folder?(path, kind = nil) = kind == "folder" || FolderMarkers.project?(path)

    # What switchboard itself puts in a folder session, and so may remove without asking:
    # its marker, its Claude hooks file (only while it holds nothing but switchboard's
    # hooks), the `.claude` folder left empty around it, and Finder's `.DS_Store`.
    SETTINGS = ".claude/settings.local.json"
    OWN_FILES = [FolderMarkers::SESSION_MARKER, SETTINGS, ".claude", ".DS_Store"].freeze

    # The entries of a folder session that aren't switchboard's (OWN_FILES), relative to it:
    # top-level names, and `.claude/<name>` for anything else in `.claude`. nil when the
    # folder can't be read, which counts as holding files. Links are never followed.
    def user_entries(dir)
      found = Dir.children(dir).sort.reject { |c| c == FolderMarkers::SESSION_MARKER || c == ".DS_Store" }
      return found unless found.include?(".claude")

      claude = File.join(dir, ".claude")
      return found unless FolderMarkers.real_dir?(claude)

      inner = Dir.children(claude).sort.map { |c| ".claude/#{c}" }
      inner.delete(SETTINGS) if own_settings?(dir)
      (found - [".claude"]) + inner
    rescue SystemCallError, ArgumentError
      nil
    end

    def own_settings?(dir)
      File.lstat(File.join(dir, SETTINGS)).file? && ClaudeHook.only_ours?(dir)
    rescue SystemCallError, ArgumentError
      false
    end

    # Remove a folder session that holds only OWN_FILES: each one by name (the marker last)
    # and then the folder with rmdir, never recursively, so anything written in the
    # meantime makes an rmdir fail and the folder stays, its marker and hooks restored.
    # True when gone.
    def remove_own(dir)
      return false unless user_entries(dir)&.empty?

      marker = File.join(dir, FolderMarkers::SESSION_MARKER)
      settings = File.join(dir, SETTINGS)
      kept = File.binread(marker, FolderMarkers::MAX_BYTES) if FolderMarkers.session?(dir)
      hooks = File.binread(settings) if own_settings?(dir)
      unlink_file(File.join(dir, ".DS_Store"))
      unlink_file(settings) if hooks # one that changed since the check stays, and keeps the folder
      Dir.rmdir(File.dirname(settings)) if FolderMarkers.real_dir?(File.dirname(settings))
      unlink_file(marker)
      Dir.rmdir(dir)
      true
    rescue SystemCallError
      restore_own(marker, kept, settings, hooks)
      false
    end

    def restore_own(marker, kept, settings, hooks)
      File.binwrite(marker, kept) if kept && !File.exist?(marker)
      return unless hooks && !File.exist?(settings)

      Dir.mkdir(File.dirname(settings)) unless File.directory?(File.dirname(settings))
      File.binwrite(settings, hooks)
    rescue SystemCallError
      nil
    end

    SCAN_CAP = 20_000

    # What a folder session holds besides switchboard's own files, in one bounded walk that
    # never follows a link: how many files and bytes, the newest file, and every git checkout
    # in it (`repos`: a folder with a `.git` folder; `linked`: one whose `.git` is a file,
    # a worktree of some repo elsewhere). `partial` once the walk stops at SCAN_CAP entries:
    # counts are then a floor, and what it didn't reach is unknown.
    Scan = Struct.new(:count, :bytes, :newest, :newest_at, :repos, :linked, :partial, keyword_init: true)

    def scan(dir, cap: SCAN_CAP)
      out = Scan.new(count: 0, bytes: 0, newest: nil, newest_at: nil, repos: [], linked: [], partial: false)
      seen = 0
      own = [FolderMarkers::SESSION_MARKER, ".DS_Store", (SETTINGS if own_settings?(dir))].compact
      Find.find(dir, ignore_error: false) do |path|
        next if path == dir

        if (seen += 1) > cap
          out.partial = true
          break
        end
        rel = path.delete_prefix("#{dir}/")
        st = File.lstat(path)
        if File.basename(path) == ".git"
          (st.directory? ? out.repos : out.linked) << (File.dirname(rel) == "." ? "." : File.dirname(rel))
          Find.prune
        end
        next unless st.file? && !own.include?(rel)

        out.count += 1
        out.bytes += st.size
        out.newest, out.newest_at = rel, st.mtime if out.newest_at.nil? || st.mtime > out.newest_at
      end
      out
    rescue SystemCallError, ArgumentError
      out.partial = true
      out
    end

    def unlink_file(path)
      File.unlink(path) if File.lstat(path).file?
    rescue Errno::ENOENT
      nil
    end
  end
end
