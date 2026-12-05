# frozen_string_literal: true

module Switchboard
  # The on-disk markers of a folder project (a project with no git): the project's own
  # folder holds PROJECT_MARKER, each of its sessions SESSION_MARKER. This release only recognizes
  # them, so code that lists git worktrees can leave a folder project alone instead of
  # asking git about it: a folder project nested in some git repo would otherwise list
  # that repo's worktrees as its own. The names never change (CLAUDE.md, cross-version).
  module FolderMarkers
    module_function

    PROJECT_MARKER = ".switchboard-project"
    SESSION_MARKER = ".switchboard-session"

    # A regular file, not a symlink or a FIFO: a marker is only ever written as one.
    def project?(dir) = marker?(dir, PROJECT_MARKER)

    def session?(dir) = marker?(dir, SESSION_MARKER)

    # A delete receipt that belongs to a folder project: its repo is one, or its folder sits
    # directly in one. Older code must not resume it with git (a newer binary finishes it).
    def receipt?(receipt)
      project?(receipt["repo"]) || (receipt["path"].to_s != "" && project?(File.dirname(receipt["path"].to_s)))
    end

    # The path is a folder project or sits anywhere inside one (a session, a subfolder),
    # as written or through a symlink. `upto` bounds the walk (inclusive): given git's
    # toplevel, only a folder project inside that repo counts, so a repo kept inside a
    # folder project, or under a stray marker, still answers for itself.
    def inside?(path, upto: nil)
      return false if path.to_s.empty?

      stop = upto && real_or_nil(upto)
      lexical = File.expand_path(path.to_s)
      [lexical, real_or_nil(lexical)].compact.uniq.any? { |dir| ancestry(dir, stop).any? { |d| project?(d) } }
    end

    # dir and its parents, up to and including stop; none when dir isn't under stop.
    # Compared as bytes: a C-locale path is binary, git's answer UTF-8.
    def ancestry(dir, stop = nil)
      dir = dir.b
      stop = stop&.b
      return [] if stop && dir != stop && !dir.start_with?("#{stop.chomp('/')}/")

      dirs = [dir]
      dirs << (dir = File.dirname(dir)) until dir == stop || File.dirname(dir) == dir
      dirs
    end

    def real_or_nil(path)
      File.realpath(path.to_s)
    rescue SystemCallError, ArgumentError
      nil
    end

    def marker?(dir, name)
      return false if dir.to_s.empty?

      File.lstat(File.join(dir.to_s, name)).file?
    rescue SystemCallError, ArgumentError
      false
    end
  end
end
