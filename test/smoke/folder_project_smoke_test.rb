# frozen_string_literal: true

require_relative "smoke_helper"
require "open3"

module Switchboard
  # A folder project (no git) against a REAL tmux server: the real sidebar's `n` makes its
  # sessions, the real binary renames, deletes, prunes and checks them, and nothing of it
  # ever reaches git.
  class FolderProjectSmokeTest < SmokeCase
    def write_project_and_config
      @project = path("worktrees", "proj")
      FileUtils.mkdir_p(@project)
      FolderMarkers.write_project(@project)
      File.write(ENV["SWITCHBOARD_CONFIG"], <<~YAML)
        worktree_root: #{path('worktrees')}
        auto_rename: false
        background_presence: false
        projects:
          - name: proj
            path: #{@project}
            kind: folder
      YAML
    end

    def sb(*args, chdir: ENV.fetch("HOME"))
      env = { "TMUX" => "#{current_socket_path},0,0" }
      out, err, status = Open3.capture3(env, BIN, *args, chdir: chdir)
      [status.exitstatus, out, err]
    end

    def built(sess)
      leaf = sess.delete_prefix("sb/proj/")
      wait_until("#{leaf} settles") { Creation.all.none? { |r| Creation::PRE_READY.include?(r["state"]) } }
      [leaf, worktree_path(leaf)]
    end

    # Value: protects=the whole folder-project lifecycle on a real server: n twice, rename,
    # delete, prune and doctor; fails_when=any step asks git or loses a session; why_new=
    # folder projects are new; seam=none
    def test_sessions_are_made_renamed_deleted_and_kept_by_prune
      keep_leaf, keep = built(create_workspace)
      drop_leaf, drop = built(create_workspace)
      [keep, drop].each { |dir| assert FolderMarkers.session?(dir), dir }
      refute File.exist?(File.join(keep, ".git")), "no git anywhere"

      code, _out, err = sb("rename", "standing-watch", chdir: keep)
      assert_equal 0, code, err
      wait_until("the session follows the name") { session?("sb/proj/standing-watch") }
      refute session?("sb/proj/#{keep_leaf}")

      code, out, err = sb("delete", drop_leaf)
      assert_equal 0, code, err
      assert_includes out, "removed: folder"
      refute File.exist?(drop)
      refute session?("sb/proj/#{drop_leaf}")

      code, _out, err = sb("prune")
      assert_equal 0, code, err
      assert session?("sb/proj/standing-watch"), "prune keeps a folder session"
      assert Dir.exist?(keep)

      _code, out, = sb("doctor")
      assert_match(/folder project proj: 1 session/, out)
      refute_match(/orphaned sb/, out.lines.grep(/✗/).join)
    end
  end
end
