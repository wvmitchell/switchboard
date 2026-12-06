# frozen_string_literal: true

require "json"
require_relative "../support/marker_block"

module Switchboard
  # The on-disk markers of a folder project (a project with no git), the way `.git` marks
  # a repo: the project's own folder holds PROJECT_MARKER, each of its sessions
  # SESSION_MARKER. The markers, not the config, say which subfolders are sessions. The
  # names and formats never change (CLAUDE.md, cross-version contracts).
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

    MAX_BYTES = 4096

    # The marker formats (CLAUDE.md, cross-version): one JSON object each, readers ignore
    # unknown keys. Project: {"v":1}. Session: {"v":1,"id":…,"epoch":<ms>,"token":…}; the
    # epoch orders sessions (never mtime), the token proves a folder is the one a record built.
    def write_project(dir)
      MarkerBlock.atomic_write(File.join(dir, PROJECT_MARKER), "#{JSON.generate('v' => 1)}\n", follow: false)
    end

    def write_session(dir, id:, epoch:, token: nil)
      body = { "v" => 1, "id" => id, "epoch" => epoch, "token" => token }.compact
      MarkerBlock.atomic_write(File.join(dir, SESSION_MARKER), "#{JSON.generate(body)}\n", follow: false)
    end

    # A session marker's fields, :unparseable for one that's there but unreadable (a link,
    # a FIFO, too big, not v1 JSON), or nil when there's none. Never raises.
    def read_session(dir)
      file = File.join(dir.to_s, SESSION_MARKER)
      st = File.lstat(file)
      return :unparseable unless st.file? && st.size <= MAX_BYTES

      data = JSON.parse(File.read(file, MAX_BYTES))
      valid_session?(data) ? data : :unparseable
    rescue Errno::ENOENT, Errno::ENOTDIR
      nil
    rescue StandardError
      :unparseable
    end

    def valid_session?(data)
      data.is_a?(Hash) && data["v"] == 1 && data["id"].is_a?(String) && !data["id"].empty? &&
        data["epoch"].is_a?(Integer) && (data["token"].nil? || data["token"].is_a?(String))
    end

    # The sessions of a folder project: its direct subfolders (real directories, never a
    # link or a dot-folder) holding a session marker, as [path, marker] (marker as
    # read_session gives it). nil when the folder can't be read.
    def sessions(dir)
      Dir.children(dir).sort.filter_map do |child|
        next if child.start_with?(".")

        path = File.join(dir, child)
        next unless real_dir?(path) && session?(path)

        [path, read_session(path)]
      end
    rescue SystemCallError, ArgumentError
      nil
    end

    def real_dir?(path)
      File.lstat(path).directory?
    rescue SystemCallError, ArgumentError
      false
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
