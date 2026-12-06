# frozen_string_literal: true

require "json"
require "digest"
require "zlib"
require_relative "../support/paths"
require_relative "../support/marker_block"

module Switchboard
  # The home tank's one input: a snapshot the visible home sidebar writes and the tank
  # (`switchboard tank`) only reads. The sidebar already works out every workspace's
  # state, so the tank never scans; it draws what this file says.
  #
  # One file per tmux server (two servers sharing an XDG state dir must not overwrite
  # each other), rewritten whole by temp+rename, so a reader never sees a torn file.
  module TankSnapshot
    module_function

    VERSION = 1
    # render_state's values, as strings. Anything else is written as null (fail closed).
    STATES = %w[thinking waiting done monitoring offstage building failed].freeze
    SPECIES = 5
    # Creature colors: theme ANSI codes that read on light and dark terminals alike
    # (bright yellow and bright cyan wash out on white). A look is species × color.
    COLORS = [31, 32, 33, 34, 35, 36, 91, 92, 94, 95].freeze
    LOOKS = SPECIES * COLORS.size
    READ_CAP = 256 * 1024 # a file this big isn't ours; read nothing rather than parse it

    FILE_GLOB = "tank-*.json" # one per tmux server; Leftovers::GLOBAL lists the pattern

    def path = Paths.state("SWITCHBOARD_TANK_FILE", FILE_GLOB.sub("*", server_tag))

    def log_path = Paths.state("SWITCHBOARD_TANK_LOG", "tank.log")

    # The first 8 hex digits of the tmux server's socket path ($TMUX is "socket,pid,session").
    def server_tag(tmux = ENV["TMUX"])
      socket = tmux.to_s.split(",").first.to_s
      Digest::SHA256.hexdigest(socket.empty? ? "none" : socket)[0, 8]
    end

    # A workspace's id: its folder with the PARENT resolved, so a worktree under a
    # symlinked root hashes the same before the folder exists (a building row) and after.
    def id_for(path)
      parent = Paths.real_or_nil(File.dirname(path))
      real = parent ? File.join(parent, File.basename(path)) : Paths.real_or_self(path)
      Digest::SHA256.hexdigest(real)[0, 16]
    end

    def state_name(state)
      name = state&.to_s
      STATES.include?(name) ? name : nil
    end

    # entries: [{ id:, state:, sparkling:, unviewed:, look: }]; selected: an id or nil.
    def write(entries, written_at:, selected: nil, path: self.path)
      fish = entries.map do |e|
        { "id" => e[:id], "state" => state_name(e[:state]), "sparkling" => e[:sparkling] ? true : false,
          "unviewed" => e[:unviewed] ? true : false, "look" => e[:look].to_i }
      end
      doc = { "version" => VERSION, "written_at" => written_at.to_f, "selected" => selected, "fish" => fish }
      MarkerBlock.atomic_write(path, JSON.generate(doc))
    end

    # { status:, version:, written_at:, selected:, fish: } where status is :ok, :missing,
    # :unreadable or :mismatch (any version but ours). fish entries have symbol keys.
    def read(path = self.path)
      return blank(:missing) unless File.exist?(path)
      return blank(:unreadable) if File.size(path) > READ_CAP

      doc = JSON.parse(File.read(path))
      return blank(:unreadable) unless doc.is_a?(Hash) && doc["fish"].is_a?(Array)
      return blank(:mismatch).merge(version: doc["version"]) unless doc["version"] == VERSION

      fish = doc["fish"].filter_map { |f| parse_fish(f) }
      { status: :ok, version: VERSION, written_at: doc["written_at"].to_f,
        selected: doc["selected"].is_a?(String) ? doc["selected"] : nil, fish: fish }
    rescue StandardError
      blank(:unreadable)
    end

    def blank(status) = { status: status, version: nil, written_at: nil, selected: nil, fish: [] }

    def parse_fish(f)
      return nil unless f.is_a?(Hash) && f["id"].is_a?(String) && !f["id"].empty?

      { id: f["id"], state: state_name(f["state"])&.to_sym, sparkling: f["sparkling"] == true,
        unviewed: f["unviewed"] == true, look: f["look"].is_a?(Integer) ? f["look"] : nil }
    end

    # Each live id's look, 0...range. Incumbents keep the look from the last write while
    # it's in range and unshared; everyone else takes their crc32 pick, or the next free
    # look after it. Ids are taken in sorted order, so the answer doesn't depend on
    # arrival order. Past `range` live ids, looks repeat; once the count drops back,
    # the repeats are reassigned on the next call.
    def assign_looks(ids, previous: {}, range: LOOKS)
      looks = {}
      taken = {}
      newcomers = []
      ids.uniq.sort.each do |id|
        prev = previous[id]
        if prev.is_a?(Integer) && prev.between?(0, range - 1) && !taken[prev]
          looks[id] = prev
          taken[prev] = true
        else
          newcomers << id
        end
      end
      newcomers.each do |id|
        start = Zlib.crc32(id) % range
        pick = (0...range).map { |k| (start + k) % range }.find { |l| !taken[l] } || start
        looks[id] = pick
        taken[pick] = true
      end
      looks
    end

    # The look to draw for an entry: its own when in range, else its crc32 pick, so a
    # stale or hand-edited file never makes the renderer index past the palette.
    def drawable_look(id, look, range: LOOKS)
      look.is_a?(Integer) && look.between?(0, range - 1) ? look : Zlib.crc32(id.to_s) % range
    end
  end
end
