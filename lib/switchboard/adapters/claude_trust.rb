# frozen_string_literal: true

require "json"
require_relative "../support/paths"

module Switchboard
  # Whether Claude Code already trusts a folder, read from its own record: `projects` in
  # `.claude.json` (in CLAUDE_CONFIG_DIR, else the home directory), keyed by absolute path,
  # with `hasTrustDialogAccepted: true` once its trust question was answered yes. Trusting
  # a folder covers every folder under it.
  #
  # The file is UNDOCUMENTED, so this only ever says "trusted" on an exact match, and
  # anything else (no file, an unreadable or unrecognized one, a huge one) is "not known to
  # be trusted": the caller then asks, which costs a moment, never a wrong answer.
  # Verified live on Claude Code 2.1.337. Never written: Claude's trust is the person's.
  module ClaudeTrust
    module_function

    MAX_BYTES = 64 * 1024 * 1024 # a config this size isn't one we recognize

    def trusted?(path, base: ENV["CLAUDE_CONFIG_DIR"])
      projects = read_projects(base) or return false
      candidates(path).any? { |dir| projects[dir].is_a?(Hash) && projects[dir]["hasTrustDialogAccepted"] == true }
    rescue StandardError
      false
    end

    def config_file(base = ENV["CLAUDE_CONFIG_DIR"])
      File.join(base.nil? || base.empty? ? Dir.home : base, ".claude.json")
    end

    def read_projects(base)
      file = config_file(base)
      return nil unless File.file?(file)

      raw = File.read(file, MAX_BYTES + 1) # one bounded read: a file swapped after a size check can't grow it
      return nil if raw.nil? || raw.bytesize > MAX_BYTES

      data = JSON.parse(raw)
      data.is_a?(Hash) && data["projects"].is_a?(Hash) ? data["projects"] : nil
    rescue StandardError
      nil
    end

    # The folder's real path and each folder above it. Claude starts in, and checks, the real
    # path, so a trusted folder above a link in the path as written covers nothing here.
    def candidates(path)
      dir = Paths.real_or_nil(path) or return []
      chain = []
      loop do
        chain << dir
        up = File.dirname(dir)
        break if up == dir

        dir = up
      end
      chain
    end
  end
end
