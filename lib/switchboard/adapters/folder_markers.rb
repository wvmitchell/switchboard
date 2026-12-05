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
    # as written or through a symlink.
    def inside?(path)
      return false if path.to_s.empty?

      lexical = File.expand_path(path.to_s)
      real = begin
        File.realpath(lexical)
      rescue SystemCallError
        nil
      end
      [lexical, real].compact.uniq.any? { |dir| ancestry(dir).any? { |d| project?(d) } }
    end

    def ancestry(dir)
      dirs = [dir]
      dirs << (dir = File.dirname(dir)) until File.dirname(dir) == dir
      dirs
    end

    def marker?(dir, name)
      return false if dir.to_s.empty?

      File.lstat(File.join(dir.to_s, name)).file?
    rescue SystemCallError, ArgumentError
      false
    end
  end
end
