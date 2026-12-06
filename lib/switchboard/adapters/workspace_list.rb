# frozen_string_literal: true

require "find"
require_relative "folder_markers"
require_relative "claude_hook"
require_relative "../support/paths"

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

    # A folder project's subfolders that `trees` leaves out: real directories (never a link
    # or a dot-folder) with no session marker, such as a session whose marker was lost.
    # nil when the folder can't be read.
    def unmarked(path)
      Dir.children(path).sort.filter_map do |child|
        dir = File.join(path, child)
        dir unless child.start_with?(".") || !FolderMarkers.real_dir?(dir) || FolderMarkers.session?(dir)
      end
    rescue SystemCallError, ArgumentError
      nil
    end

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

    # What a folder session holds besides switchboard's own files, in one walk that never
    # follows a link: how many files and bytes and the newest file (`partial` once `cap`
    # entries are counted: the counts are then a floor), and every git repository in it
    # (`repos`: a `.git` folder, a bare repository, or a `.git` file whose git dir is inside
    # the session, like a submodule's) and checkout of one elsewhere (`linked`: a `.git` file
    # pointing outside). `whole` keeps looking for those past the cap, so a big folder is
    # still fully checked; without it the walk stops there. `unreadable` when some of it
    # couldn't be read, which leaves its checkouts unknown.
    Scan = Struct.new(:count, :bytes, :newest, :newest_at, :repos, :linked, :partial, :unreadable, keyword_init: true)

    def scan(dir, cap: SCAN_CAP, whole: true)
      out = Scan.new(count: 0, bytes: 0, newest: nil, newest_at: nil, repos: [], linked: [], partial: false, unreadable: false)
      seen = 0
      root = Paths.real_or_self(dir)
      own = [FolderMarkers::SESSION_MARKER, ".DS_Store", (SETTINGS if own_settings?(dir))].compact
      out.repos << "." if checkout_kind(dir, File.lstat(dir), root) == :bare # the session folder is itself a bare repo
      Find.find(dir, ignore_error: false) do |path|
        next if path == dir

        rel = path.delete_prefix("#{dir}/")
        st = File.lstat(path)
        if (kind = checkout_kind(path, st, root))
          (kind == :linked ? out.linked : out.repos) << (kind == :bare ? rel : File.dirname(rel))
          Find.prune
        end
        next if out.partial

        if (seen += 1) > cap
          out.partial = true
          whole ? next : break
        end
        next unless st.file? && !own.include?(rel)

        out.count += 1
        out.bytes += st.size
        out.newest, out.newest_at = rel, st.mtime if out.newest_at.nil? || st.mtime > out.newest_at
      end
      out
    rescue SystemCallError, ArgumentError
      out.unreadable = true
      out
    end

    # :repo, :bare, :linked, or nil for anything that isn't a git checkout.
    def checkout_kind(path, st, root)
      if File.basename(path) == ".git"
        return :repo if st.directory? || (st.file? && gitdir_inside?(path, root))

        return :linked
      end
      return nil unless st.directory?

      :bare if File.file?(File.join(path, "HEAD")) && File.directory?(File.join(path, "objects")) && File.directory?(File.join(path, "refs"))
    end

    # A `.git` file's git dir resolves inside the session (a submodule's, or a worktree of a
    # repo that's in it too). Unreadable counts as outside.
    def gitdir_inside?(git_file, root)
      line = File.read(git_file, 4096).to_s[/\Agitdir: (.+)$/, 1] or return false
      target = Paths.real_or_nil(File.expand_path(line.strip, File.dirname(git_file))) or return false
      target.start_with?("#{root.chomp('/')}/")
    rescue SystemCallError, ArgumentError
      false
    end

    def unlink_file(path)
      File.unlink(path) if File.lstat(path).file?
    rescue Errno::ENOENT
      nil
    end
  end
end
