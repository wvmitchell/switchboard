# frozen_string_literal: true

require "json"
require "fileutils"
require_relative "../support/keyed_marker_store"
require_relative "../support/paths"
require_relative "../support/process_identity"

module Switchboard
  # The conversation each workspace's agent is in, so a fresh session for the workspace can
  # resume it instead of starting over: one JSON record per worktree, keyed by its realpath.
  # The agent's own hooks write it at SessionStart and delete it when the user ends the agent;
  # a killed session (quit, a crash, a reboot) leaves it in place. Resume (ops) decides what to
  # do with it; this module only stores, validates and serializes changes.
  #
  # Several processes change one record (the SessionStart hook, `monitoring on`, the sidebar's
  # Remote Control refresh, the launch check), so every read-modify-write holds a per-worktree
  # flock: temp+rename alone would let a late writer put back a conversation the user ended.
  #
  # Ids, paths and flags only: no transcript content, no bridge id or URL. A record that isn't
  # the shape below reads as no record, so a damaged file means a fresh start, never a wrong
  # resume.
  module ResumeRecord
    AGENTS = %w[claude codex].freeze
    ID = /\A[0-9a-f-]{36}\z/ # Claude and Codex both use UUIDs (Codex's are v7)
    PID_MAX = 2**31 - 1
    FAILED_AFTER = 2 # launches in a row that didn't come up

    module_function

    def dir = KeyedMarkerStore.dir("SWITCHBOARD_RESUME_DIR", "resume")
    def locks_dir = KeyedMarkerStore.dir("SWITCHBOARD_RESUME_LOCKS_DIR", "resume-locks")

    def key(real) = KeyedMarkerStore.key(real)
    def file(real) = File.join(dir, key(real))

    # The valid record for the worktree at `path`, or nil.
    def read(path)
      real = realpath(path) or return nil
      rec = parse(File.read(file(real)))
      rec && rec["worktree"] == real ? rec : nil
    rescue StandardError
      nil
    end

    # Change the record under its lock: the block gets the current valid record (or nil) and
    # returns the new one, nil to delete it, or :keep to leave it alone. Returns what's stored
    # afterwards. A new record that doesn't validate deletes the old one: it names a
    # conversation that's no longer the workspace's.
    def update(path)
      real = realpath(path) or return nil
      locked(real) do
        current = read(real)
        new = yield(current)
        next current if new == :keep
        next delete_file(real) if new.nil?

        rec = new.merge("worktree" => real)
        next delete_file(real) unless valid?(rec)

        KeyedMarkerStore.write!(dir, key(real), JSON.generate(rec)).nil? ? rec : current
      end
    rescue StandardError
      nil
    end

    def delete(path)
      real = realpath(path) or return nil
      locked(real) { delete_file(real) }
    rescue StandardError
      nil
    end

    # The ∞ lapsed (no re-affirm within its TTL) while the agent still runs: its loop stopped,
    # so a resume shouldn't tell it to carry on. A lapse because the agent died keeps the flag.
    def monitoring_lapsed(path)
      update(path) do |cur|
        next :keep unless cur && cur["monitoring"]
        next :keep unless ProcessIdentity.identity(cur["pid"], cur["proc_start"]) == :same

        cur.merge("monitoring" => false)
      end
    end

    # [[file, record or nil, mtime]] for every record file: doctor and Leftovers read them.
    def entries
      KeyedMarkerStore.entries(dir).map { |f, content, mtime| [f, parse(content), mtime] }
    end

    # The fields a resume trusts, checked on every read.
    def valid?(rec)
      rec.is_a?(Hash) && AGENTS.include?(rec["agent"]) && rec["session_id"].is_a?(String) &&
        rec["session_id"].match?(ID) && rec["pid"].is_a?(Integer) && rec["pid"].between?(1, PID_MAX) &&
        rec["proc_start"].is_a?(String) && !rec["proc_start"].strip.empty? &&
        %w[worktree cwd transcript].all? { |k| rec[k].is_a?(String) && rec[k].start_with?("/") }
    end

    def parse(content)
      rec = JSON.parse(content)
      valid?(rec) ? rec : nil
    rescue StandardError
      nil
    end

    def delete_file(real)
      File.delete(file(real))
      nil
    rescue Errno::ENOENT
      nil
    end

    # The per-worktree lock. Its own directory, so a lock file is never read as a record.
    def locked(real)
      FileUtils.mkdir_p(locks_dir)
      File.open(File.join(locks_dir, "#{key(real)}.lock"), File::RDWR | File::CREAT, 0o600) do |f|
        f.flock(File::LOCK_EX)
        yield
      end
    end

    def realpath(path)
      return nil if path.nil? || path.to_s.empty?

      Paths.real_or_self(path)
    end
  end
end
