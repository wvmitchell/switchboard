# frozen_string_literal: true

module Switchboard
  class Sidebar
    # TankFeed: the visible home sidebar publishes the home tank's snapshot
    # (TankSnapshot). The tank never scans: it draws what this writes, so a creature
    # can't disagree with its dot.
    #
    # Three writers, one cache. A clean scan rebuilds the entries; the coalesced
    # switch-in and a cursor move republish the last clean scan's entries with that
    # scan's own time (a rescued scan empties @agents, so recomputing would blank every
    # creature). `selected` has one owner, the loop-top check, which runs after keys
    # and after a rebuild's keep_cursor, so a mid-rebuild cursor index never leaks.
    module TankFeed
      HEARTBEAT = 30 # rewrite unchanged entries this often, so the tank's 60 s staleness rule holds

      private

      def tank_feed_on? = @home && @visible && @config&.home_tank?

      # After a clean scan (refresh_agents, before `finished`).
      def publish_tank
        return unless tank_feed_on?

        @tank_entries = tank_entries
        @tank_scanned_at = Time.now.to_f
        write_tank
      rescue StandardError
        nil # a feed failure never breaks a scan
      end

      # The coalesced switch-in: the last clean scan, unchanged. Written even when nothing
      # changed, because the new mtime is what wakes a hidden tank.
      def republish_tank
        return unless tank_feed_on? && @tank_entries

        write_tank(force: true)
      rescue StandardError
        nil
      end

      # Loop top: the workspace under the cursor, when it changed.
      def publish_selection
        return unless tank_feed_on? && @tank_entries

        selected = tank_selected_id
        return if selected == @tank_selected

        @tank_selected = selected
        write_tank
      rescue StandardError
        nil
      end

      def write_tank(force: false)
        digest = [@tank_entries, @tank_selected].hash
        return if !force && digest == @tank_digest && @tank_written && Time.now.to_f - @tank_written < HEARTBEAT

        TankSnapshot.write(@tank_entries, written_at: @tank_scanned_at, selected: @tank_selected)
        @tank_digest = digest
        @tank_written = Time.now.to_f
      end

      # Every workspace in the tree, folded or searched out alike; one being deleted
      # has already left it.
      def tank_entries
        paths = @nodes.select { |n| n.kind == "ws" && !@pending_delete.include?(n.path) }.map(&:path).uniq
        ids = paths.to_h { |p| [p, tank_id(p)] }
        @tank_looks ||= TankSnapshot.read[:fish].to_h { |f| [f[:id], f[:look]] } # a restart keeps looks
        @tank_looks = TankSnapshot.assign_looks(ids.values, previous: @tank_looks)
        paths.map do |p|
          { id: ids[p], state: render_state(p), sparkling: sparkling?(p),
            unviewed: @attention.include?(p), look: @tank_looks[ids[p]] }
        end
      end

      def tank_selected_id
        node = current
        node&.kind == "ws" ? tank_id(node.path) : nil
      end

      # Cached once the parent exists; before that (a building row) the id is recomputed.
      def tank_id(path)
        @tank_ids ||= {}
        @tank_ids[path] || TankSnapshot.id_for(path).tap { |id| @tank_ids[path] = id if File.directory?(File.dirname(path)) }
      end
    end

    include TankFeed
  end
end
