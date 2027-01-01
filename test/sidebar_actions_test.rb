# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/sidebar_case"

module Switchboard
  # Sidebar::Actions — the verbs (#57): remove/delete, rename via prompts,
  # open PR/repo (browse_args), the R badge refresh, the shared-view-state
  # toggles and their warm broadcasts, and the config-edit round trip.
  class SidebarActionsTest < SidebarCase
    def test_toggle_collapse_broadcasts_warm
      sb = sidebar(nodes: [proj("app"), ws("a", path: "/wt/a")])
      bcast = 0
      stub_method(Tmux, :broadcast_warm, ->(**) { bcast += 1 }) do
        sb.send(:toggle_collapse, "app")
      end
      assert_equal 1, bcast, "collapsing a project pings other sidebars to repaint the fold now"
    end

    def test_toggle_branch_fold_broadcasts_warm
      sb = sidebar(nodes: [proj("app"), ws("a", path: "/wt/a")])
      bcast = 0
      stub_method(Tmux, :broadcast_warm, ->(**) { bcast += 1 }) do
        sb.send(:toggle_branch_fold)
      end
      assert_equal 1, bcast, "z (branch fold) pings other sidebars too"
    end

    def test_toggle_full_header_broadcasts_warm
      sb = sidebar(nodes: [proj("app"), ws("a", path: "/wt/a")])
      bcast = 0
      stub_method(Tmux, :broadcast_warm, ->(**) { bcast += 1 }) do
        sb.send(:toggle_full_header)
      end
      assert_equal 1, bcast, "H (full header) pings other sidebars too"
    end

    # Adding/removing a project changes the shared registry, so — like the view-state
    # toggles above — it pings peer sidebars to re-read config now (their rebuild's
    # refresh_config picks it up) instead of waiting for a respawn.
    def test_add_local_broadcasts_warm_so_peers_pick_up_the_new_project
      sb = sidebar(nodes: [])
      sb.define_singleton_method(:prompt_line) { |*| "/repos/new" }
      sb.define_singleton_method(:reload) { |**| }
      bcast = 0
      stub_method(Tmux, :broadcast_warm, ->(**) { bcast += 1 }) do
        stub_method(Registrar, :register, ->(*, **) { [{ "name" => "new" }, nil] }) do
          sb.send(:add_local)
        end
      end
      assert_equal 1, bcast, "registering a project pings peer sidebars to re-read the grown config"
    end

    def test_add_create_broadcasts_warm_so_peers_pick_up_the_new_project
      sb = sidebar(nodes: [])
      sb.define_singleton_method(:prompt_line) { |*| "fresh" }
      sb.define_singleton_method(:reload) { |**| }
      bcast = 0
      stub_method(Tmux, :broadcast_warm, ->(**) { bcast += 1 }) do
        stub_method(Registrar, :create, ->(*, **) { [{ "name" => "fresh" }, nil] }) do
          sb.send(:add_create)
        end
      end
      assert_equal 1, bcast, "creating a repo pings peer sidebars to re-read the grown config"
    end

    # A blank name cancels: Registrar.create is never reached and nothing is
    # broadcast — just a repaint.
    def test_add_create_blank_name_cancels
      sb = sidebar(nodes: [])
      sb.define_singleton_method(:prompt_line) { |*| "" }
      reloaded = 0
      sb.define_singleton_method(:reload) { |**| reloaded += 1 }
      created = 0
      stub_method(Registrar, :create, ->(*, **) { created += 1; [nil, nil] }) do
        stub_method(Tmux, :broadcast_warm, ->(**) {}) do
          sb.send(:add_create)
        end
      end
      assert_equal 0, created, "blank name never reaches Registrar.create"
      assert_equal 1, reloaded, "blank cancels with a repaint"
    end

    def test_remove_project_broadcasts_warm_so_peers_drop_it
      File.write(Config.path, YAML.dump("projects" => [{ "name" => "app", "path" => "/repos/app" }]))
      sb = sidebar(nodes: [proj("app")], cursor: 0)
      sb.instance_variable_set(:@config, Config.new)
      sb.define_singleton_method(:reload) { |**| }
      bcast = 0
      stub_method(Tmux, :broadcast_warm, ->(**) { bcast += 1 }) do
        stub_method(Tmux, :session_of, ->(*) { "sb/home" }) do          # not in the project: no eject
          stub_method(Tmux, :kill_project_sessions, ->(*) { [] }) do
            stub_method(sb, :confirm, ->(*) { true }) do
              sb.send(:remove_project, proj("app"))
            end
          end
        end
      end
      assert_equal 1, bcast, "removing a project pings peer sidebars to re-read the smaller config"
    end

    # --- remove: d routes by row kind ----------------------------------------

    def test_remove_routes_project_to_remove_project_and_workspace_to_delete
      sb = sidebar(nodes: [proj("app"), ws("a")], cursor: 0)
      routed = nil
      sb.define_singleton_method(:remove_project) { |node| routed = [:project, node.project] }
      sb.define_singleton_method(:delete) { routed = [:delete] }

      sb.send(:remove)
      assert_equal [:project, "app"], routed, "a project row removes the project"

      sb.instance_variable_set(:@cursor, 1) # workspace row
      sb.send(:remove)
      assert_equal [:delete], routed, "a workspace row deletes the worktree"
    end

    # --- delete: off-loop removal + shared row-hide (the delete-hang fix) -------

    # A sidebar whose cursor sits on a real, configured workspace row.
    def deletable_sidebar(ws_path: "/wt/a", branch: "feature")
      File.write(Config.path, YAML.dump("projects" => [{ "name" => "app", "path" => "/repos/app" }]))
      node = ws("a", path: ws_path)
      node[:branch] = branch
      sb = sidebar(nodes: [proj("app"), node], cursor: 1)
      sb.instance_variable_set(:@config, Config.new)
      sb
    end

    def test_delete_clean_hides_the_row_spawns_the_reaper_and_reloads_hooks_only
      sb = deletable_sidebar
      ENV["SWITCHBOARD_BIN"] = "/bin/switchboard"
      spawned = nil
      detached = false
      reload_kwargs = :never
      sb.define_singleton_method(:reload) { |**kw| reload_kwargs = kw }
      stub_method(Git, :clean?, ->(*) { true }) do
        stub_method(Tmux, :session_of, ->(*) { "sb/home" }) do        # not the current session
          stub_method(Tmux, :session_name, ->(*) { "sb/app/a" }) do
            stub_method(Tmux, :kill, ->(*) {}) do
              stub_method(Process, :spawn, ->(*a, **) { spawned = a; 4242 }) do
                stub_method(Process, :detach, ->(pid) { detached = (pid == 4242) }) do
                  stub_method(sb, :confirm, ->(*) { true }) do
                    sb.send(:delete)
                  end
                end
              end
            end
          end
        end
      end
      assert_includes PendingDelete.pending(["/wt/a"]), "/wt/a", "the row is hidden via a shared marker"
      assert_includes sb.instance_variable_get(:@pending_delete), "/wt/a", "...and this pane same-frame"
      assert_equal ["/bin/switchboard", "reap-worktree", "/repos/app", "/wt/a", "feature", "--branches"], spawned,
                   "hands the removal to the detached reaper (repo, path, branch, its plan: empty here, /repos/app isn't real)"
      assert detached, "and detaches it so it outlives us"
      assert_equal({ hooks_only: true }, reload_kwargs, "the non-current reload skips the lsof fallback (Option C)")
    ensure
      ENV.delete("SWITCHBOARD_BIN")
    end

    # A folder session's d: what it holds is shown before the confirm (count, size, the
    # newest, a contained repo), and confirming approves its files to the reaper.
    def folder_sidebar
      ops = path("worktrees", "ops")
      dir = File.join(ops, "quiet-fern")
      FileUtils.mkdir_p(dir)
      FolderMarkers.write_project(ops)
      FolderMarkers.write_session(dir, id: "x", epoch: 1)
      File.write(Config.path, YAML.dump("projects" => [{ "name" => "ops", "path" => ops, "kind" => "folder" }]))
      sb = sidebar(nodes: [proj("ops"), ws("quiet-fern", path: dir).tap { |n| n[:project] = "ops" }], cursor: 1)
      sb.instance_variable_set(:@config, Config.new)
      [sb, ops, dir]
    end

    # Value: protects=deleting a folder session's files is an informed, explicit choice, and
    # an empty one is a plain confirm; fails_when=the confirm hides what goes, or the reaper
    # gets approval unasked; why_new=folder delete is new; seam=Process.spawn, Tmux.kill
    def test_d_on_a_folder_session_shows_what_goes_and_approves_it
      sb, ops, dir = folder_sidebar
      File.write(File.join(dir, "notes.md"), "x" * 2048)
      FileUtils.mkdir_p(File.join(dir, "repo"))
      git(File.join(dir, "repo"), "init", "-q")
      ENV["SWITCHBOARD_BIN"] = "/bin/switchboard"
      shown = nil
      asked = nil
      spawned = nil
      sb.define_singleton_method(:reload) { |**_kw| }
      sb.define_singleton_method(:paint_above_prompt) { |lines| shown = lines }
      sb.define_singleton_method(:drain_input) {}
      sb.define_singleton_method(:confirm) { |msg| asked = msg }
      stub_method(Tmux, :session_of, ->(*) { "sb/home" }) do
        stub_method(Tmux, :kill, ->(*) {}) do
          stub_method(Process, :spawn, ->(*a, **) { spawned = a; 4242 }) do
            stub_method(Process, :detach, ->(_) {}) { sb.send(:delete) }
          end
        end
      end
      assert_equal "delete quiet-fern with its files?", asked
      assert_match(/\Aholds \d+ file\(s\), [\d.]+ KB\z/, shown[0])
      assert_match(/\Anewest: notes\.md \(\d+s ago\)\z/, shown[1])
      assert_includes shown, "contains a git repository at repo"
      assert_equal ["/bin/switchboard", "reap-worktree", ops, dir, "", Workspaces::FOLDER_REAP, Workspaces::FILES_APPROVED], spawned
    ensure
      ENV.delete("SWITCHBOARD_BIN")
    end

    def test_d_on_an_empty_folder_session_asks_plainly_and_approves_nothing
      sb, ops, dir = folder_sidebar
      ENV["SWITCHBOARD_BIN"] = "/bin/switchboard"
      asked = nil
      spawned = nil
      sb.define_singleton_method(:reload) { |**_kw| }
      sb.define_singleton_method(:confirm) { |msg| asked = msg }
      stub_method(Tmux, :session_of, ->(*) { "sb/home" }) do
        stub_method(Tmux, :kill, ->(*) {}) do
          stub_method(Process, :spawn, ->(*a, **) { spawned = a; 4242 }) do
            stub_method(Process, :detach, ->(_) {}) { sb.send(:delete) }
          end
        end
      end
      assert_equal "delete quiet-fern?", asked
      assert_equal ["/bin/switchboard", "reap-worktree", ops, dir, "", Workspaces::FOLDER_REAP], spawned
    ensure
      ENV.delete("SWITCHBOARD_BIN")
    end

    # Value: protects=the sidebar never asks to delete files it couldn't show; fails_when=the
    # confirm runs after a preview that didn't fit; why_new=a short pane approved unseen
    # files; seam=paint_above_prompt (the pane's height)
    def test_d_on_a_folder_session_too_big_to_show_asks_nothing
      sb, _ops, dir = folder_sidebar
      File.write(File.join(dir, "notes.md"), "x")
      asked = nil
      flashed = nil
      sb.define_singleton_method(:paint_above_prompt) { |_lines| false }
      sb.define_singleton_method(:confirm) { |msg| asked = msg }
      sb.define_singleton_method(:flash) { |msg| flashed = msg }
      stub_method(Tmux, :kill, ->(*) { flunk "killed a session it never asked about" }) { sb.send(:delete) }
      assert_nil asked
      assert_match(/too much to show here.*switchboard delete quiet-fern/, flashed)
      assert Dir.exist?(dir)
    end

    # Value: protects=`a` `f` makes a marked, registered folder project and opens nothing
    # (Claude's trust question comes with the first session); fails_when=add doesn't route
    # `f`, or a pane or prompt still follows the create; why_new=the sidebar's add-folder
    # flow; seam=Tmux.run, Tmux.broadcast_warm
    def test_a_then_f_makes_a_folder_project_and_opens_nothing_else
      File.write(Config.path, YAML.dump("worktree_root" => path("worktrees"), "projects" => []))
      sb = sidebar(nodes: [])
      sb.instance_variable_set(:@config, Config.new)
      keys = %w[f]
      sb.define_singleton_method(:winsize) { [24, 80] }
      sb.define_singleton_method(:read_char) { |**| keys.shift }
      sb.define_singleton_method(:prompt_line) { |*| "notes" }
      sb.define_singleton_method(:reload) { |**| }
      sb.define_singleton_method(:flash) { |msg| flunk "unexpected flash: #{msg}" }
      stub_method(Tmux, :broadcast_warm, ->(**) {}) do
        stub_method(Tmux, :run, ->(*a) { flunk "opened #{a.inspect}" }) { capture_stdout { sb.send(:add) } }
      end
      notes = File.join(path("worktrees"), "notes")
      assert_equal "folder", Config.new.project("notes")&.dig("kind")
      assert FolderMarkers.project?(notes)
      assert_empty keys
    end

    # Value: protects=canceling a folder session's build never removes what's in it, and an
    # untouched one goes to the reaper without file approval; fails_when=discard_built hands a
    # folder with files to the reaper, approves files, or takes the git path (Creator.untouched?);
    # why_new=the folder branch of discard_built was untested; seam=Tmux.kill, Process.spawn
    def test_discarding_a_canceled_folder_build_keeps_a_folder_with_files
      sb, ops, dir = folder_sidebar
      ENV["SWITCHBOARD_BIN"] = "/bin/switchboard"
      File.write(File.join(dir, "draft.md"), "x")
      flashed = nil
      spawned = []
      sb.define_singleton_method(:flash) { |msg| flashed = msg }
      rec = { "project" => "ops", "path" => dir, "name" => "quiet-fern" }
      stub_method(Tmux, :kill, ->(*) {}) do
        stub_method(Process, :spawn, ->(*a, **) { spawned << a; 4242 }) do
          stub_method(Process, :detach, ->(_) {}) do
            sb.send(:discard_built, rec)
            assert_match(/kept quiet-fern: it holds files/, flashed)
            assert_empty spawned
            File.delete(File.join(dir, "draft.md"))
            sb.send(:discard_built, rec)
          end
        end
      end
      assert_equal [["/bin/switchboard", "reap-worktree", ops, dir, "", Workspaces::FOLDER_REAP]], spawned
      assert FolderMarkers.session?(dir), "the reaper, not discard, removes it"
    ensure
      ENV.delete("SWITCHBOARD_BIN")
    end

    # d on a real row whose build is still in flight cancels the build BEFORE the session
    # is killed, so its launcher can't start an agent in (or GC ring ✘ for) a workspace
    # you just deleted on purpose.
    def test_delete_cancels_an_in_flight_build_before_the_kill
      sb = deletable_sidebar
      rec = Creation.create(project: "app", name: "a", path: "/wt/a", task: "")
      Creation.transition(rec["id"], from: :queued, to: :launching)
      sb.send(:index_creations, Creation.all)
      state_at_kill = nil
      sb.define_singleton_method(:reload) { |**_kw| }
      stub_method(Git, :clean?, ->(*) { true }) do
        stub_method(Tmux, :session_of, ->(*) { "sb/home" }) do
          stub_method(Tmux, :kill, ->(*) { state_at_kill = Creation.find(rec["id"])["state"] }) do
            stub_method(sb, :start_removal, ->(*) {}) do
              stub_method(sb, :confirm, ->(*) { true }) { sb.send(:delete) }
            end
          end
        end
      end
      assert_equal "canceled", state_at_kill
    end

    # Deleting a workspace whose build already failed (no cancel can land): its record is
    # acked, so the ✘ doesn't come back as a synthetic row once the tree is gone.
    def test_delete_acks_a_failed_build_so_its_row_does_not_return
      sb = deletable_sidebar
      rec = Creation.create(project: "app", name: "a", path: "/wt/a", task: "")
      Creation.transition(rec["id"], from: :queued, to: :building)
      Creation.mark_failed(rec["id"], "interrupted", from: "building")
      sb.send(:index_creations, Creation.all)
      sb.define_singleton_method(:reload) { |**_kw| }
      stub_method(Git, :clean?, ->(*) { true }) do
        stub_method(Tmux, :session_of, ->(*) { "sb/home" }) do
          stub_method(Tmux, :kill, ->(*) {}) do
            stub_method(sb, :start_removal, ->(*) {}) do
              stub_method(sb, :confirm, ->(*) { true }) { sb.send(:delete) }
            end
          end
        end
      end
      assert Creation.find(rec["id"])["acked"]
      Creation.gc
      assert_nil Creation.find(rec["id"]), "no tree on disk: nothing left to guard"
    end

    # Value: protects=a burst can't delete with the prompt unseen; fails_when=read_char
    # consumes @typeahead; why_new=only a smoke-test comment recorded this; seam=none;
    # no_claim=none beyond protects
    def test_a_y_batched_behind_d_cannot_answer_the_prompt
      refute removal_started?("dy", clean: true, reads: ["n"]), "the prompt read its own n, not the y queued behind d"
      assert removal_started?("d", clean: true, reads: ["y"]), "its own y still deletes"
    end

    # Value: protects=a double tap can't force past uncommitted changes; fails_when=keys read
    # after the answer stay readable by the next prompt; why_new=no test covered the second
    # confirm's input; seam=none; no_claim=none beyond protects
    def test_a_double_tapped_y_cannot_answer_the_force_prompt
      refute removal_started?("d", clean: false, reads: ["yy", "n"]), "the force prompt read its own n"
      assert removal_started?("d", clean: false, reads: ["y", "y"]), "its own y still forces"
    end

    # Did these keys get as far as removing the workspace? Stops there, before the session kill.
    def removal_started?(keys, clean:, reads:)
      sb = deletable_sidebar
      sb.define_singleton_method(:start_removal) { |*, **| throw :removal_started, true }
      catch(:removal_started) do
        stub_method(WorkspaceBranches, :plan, ->(*) { [] }) do
          stub_method(Git, :clean?, ->(*) { clean }) do
            with_reads(sb, *reads) { sb.send(:handle, keys) }
          end
        end
        false
      end
    end

    def test_delete_dirty_prompts_to_force_and_aborts_when_declined
      sb = deletable_sidebar
      ENV["SWITCHBOARD_BIN"] = "/bin/switchboard"
      confirms = []
      marked = false
      stub_method(Git, :clean?, ->(*) { false }) do            # not clean ⇒ force prompt
        stub_method(PendingDelete, :mark, ->(*) { marked = true }) do
          sb.define_singleton_method(:confirm) do |msg|
            confirms << msg
            !msg.include?("uncommitted")                       # yes to "delete?", NO to "force?"
          end
          sb.send(:delete)
        end
      end
      assert_equal 2, confirms.size, "asks to delete, then to force"
      assert_match(/uncommitted changes/, confirms.last)
      refute marked, "declining force deletes nothing (no hide, no reaper)"
    ensure
      ENV.delete("SWITCHBOARD_BIN")
    end

    # Deleting the session you're in: fall back to home first, then kill — and DON'T
    # reload in-process (this process dies with the session; home + the reaper drive).
    # Value: protects=deleting a renamed workspace kills its session even though removal
    # drops its folder and stored name; fails_when=the session is looked up after
    # start_removal; seam=start_removal/Tmux.session_for/kill_session
    def test_delete_finds_the_session_before_removal_starts
      sb = deletable_sidebar
      ENV["SWITCHBOARD_BIN"] = "/bin/switchboard"
      removed = false
      killed = []
      sb.define_singleton_method(:start_removal) { |*, **| removed = true }
      sb.define_singleton_method(:reload) { |**| nil }
      stub_method(Tmux, :session_for, ->(*) { removed ? nil : "sb/app/renamed" }) do
        stub_method(Tmux, :session_of, ->(*) { "sb/home" }) do
          stub_method(Tmux, :kill_session, ->(n) { killed << n; true }) do
            stub_method(Tmux, :send_clients_home, ->(t) { killed << "home #{t}" }) do
              stub_method(Git, :clean?, ->(*) { true }) do
                stub_method(sb, :confirm, ->(*) { true }) { sb.send(:delete) }
              end
            end
          end
        end
      end
      assert_equal ["home =sb/app/renamed", "sb/app/renamed"], killed, "other clients go home before the kill"
    ensure
      ENV.delete("SWITCHBOARD_BIN")
    end

    def test_delete_current_session_goes_home_and_kills_without_reloading
      sb = deletable_sidebar
      ENV["SWITCHBOARD_BIN"] = "/bin/switchboard"
      went_home = false
      killed = false
      reloaded = false
      order = []
      sb.define_singleton_method(:reload) { |**| reloaded = true }
      stub_method(Git, :clean?, ->(*) { true }) do
        stub_method(Tmux, :session_for, ->(*) { "sb/app/a" }) do # found by its folder
          stub_method(Tmux, :session_of, ->(*) { "sb/app/a" }) do   # WE are that session
            stub_method(Tmux, :go_home, -> { went_home = true; order << :home }) do
              stub_method(Tmux, :send_clients_home, ->(t) { order << t }) do
                stub_method(Tmux, :kill, ->(*) { killed = true; order << :kill }) do
                  stub_method(Process, :spawn, ->(*, **) { 1 }) do
                    stub_method(Process, :detach, ->(*) {}) do
                      stub_method(sb, :confirm, ->(*) { true }) { sb.send(:delete) }
                    end
                  end
                end
              end
            end
          end
        end
      end
      assert went_home, "falls back to home before killing the session we live in"
      assert_equal [:home, "=sb/app/a", :kill], order, "then sends anyone else on it home, then kills it"
      assert killed, "then kills it"
      refute reloaded, "home + the reaper's broadcast drive the repaint, not this dying process"
    ensure
      ENV.delete("SWITCHBOARD_BIN")
    end

    # No self-invoke available (no SWITCHBOARD_BIN): remove synchronously so delete
    # still works (the old inline hang, but correct) and leaves no dangling hide.
    def test_delete_falls_back_to_synchronous_removal_without_the_binary
      sb = deletable_sidebar
      ENV.delete("SWITCHBOARD_BIN")
      removed = nil
      branch_deleted = nil
      sb.define_singleton_method(:reload) { |**| }
      planned = [WorkspaceBranches::Entry.new(name: "feature", sha: "abc", merged: true)]
      stub_method(WorkspaceBranches, :plan, ->(*) { planned }) do
        stub_method(Git, :clean?, ->(*) { true }) do
          stub_method(Git, :remove_worktree, ->(repo, p, **) { removed = [repo, p]; true }) do
            stub_method(Git, :worktrees, ->(*, **) { [] }) do
              stub_method(Deletion, :forget, ->(r) { branch_deleted = r["branches"].map { |b| b.split(":", 2)[1] } and Deletion::Forgot.new(removed: [], kept: [], gone: [], failed: []) }) do
                stub_method(Tmux, :session_of, ->(*) { "sb/home" }) do
                  stub_method(Tmux, :session_name, ->(*) { "sb/app/a" }) do
                    stub_method(Tmux, :kill, ->(*) {}) do
                      stub_method(sb, :confirm, ->(*) { true }) do
                        sb.send(:delete)
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end
      assert_equal ["/repos/app", "/wt/a"], removed, "no binary ⇒ remove synchronously"
      assert_equal %w[feature], branch_deleted
      assert_empty PendingDelete.pending(["/wt/a"]), "the sync fallback leaves no hide marker"
    end

    # Value: protects=you see the branches, unmerged ones flagged, before answering, and the reaper gets exactly that list; fails_when=delete skips the listing, paints it after the confirm, or drops the pins from the spawn; why_new=the prompt is what makes deleting unmerged work acceptable; seam=confirm + Process.spawn; no_claim=terminal rendering
    def test_delete_names_the_branches_before_asking_and_hands_them_to_the_reaper
      sb = deletable_sidebar
      ENV["SWITCHBOARD_BIN"] = "/bin/switchboard"
      planned = [WorkspaceBranches::Entry.new(name: "feature", sha: "abc", merged: false),
                 WorkspaceBranches::Entry.new(name: "old", sha: "def", merged: true)]
      painted = nil
      spawned = nil
      sb.define_singleton_method(:reload) { |**| }
      sb.define_singleton_method(:paint_above_prompt) { |lines| painted = lines }
      on_screen = nil
      answer = lambda do |_msg|
        on_screen = painted
        true
      end
      stub_method(WorkspaceBranches, :plan, ->(*) { planned }) do
        stub_method(Git, :clean?, ->(*) { true }) do
          stub_method(Tmux, :session_of, ->(*) { "sb/home" }) do
            stub_method(Tmux, :session_name, ->(*) { "sb/app/a" }) do
              stub_method(Tmux, :kill, ->(*) {}) do
                stub_method(Process, :spawn, ->(*a, **) { spawned = a; 4242 }) do
                  stub_method(Process, :detach, ->(*) {}) do
                    stub_method(sb, :confirm, answer) { sb.send(:delete) }
                  end
                end
              end
            end
          end
        end
      end
      assert_includes on_screen.to_a, "! feature", "the list is up before the question"
      assert_equal ["--branches", "abc:feature", "def:old"], spawned.last(3)
    ensure
      ENV.delete("SWITCHBOARD_BIN")
    end

    # Value: protects=a list that fits is shown whole, cut by columns so wide names can't wrap and scroll the frame; fails_when=lines are cut by characters or the row check is off by one over the prompt row; why_new=confirm's bottom row is all this code had; seam=winsize; no_claim=none
    def test_paint_above_prompt_shows_a_list_that_fits_cut_by_columns
      sb = deletable_sidebar
      wide = "界" * 30
      result = nil
      out = capture_io do
        stub_method(sb, :winsize, -> { [4, 10] }) do
          result = sb.send(:paint_above_prompt, ["a-very-long-branch-name", wide, "c"])
        end
      end.first
      assert result
      rows = painted_rows(out)
      assert_equal "a-very-lo…", rows[1]
      assert_equal sb.send(:fit_columns, wide, 10), rows[2]
      assert_equal "c", rows[3]
      refute rows.key?(4), "the bottom row stays the prompt's"
      assert out.start_with?(Sidebar::SYNC_BEGIN) && out.end_with?(Sidebar::SYNC_END), "one sync-output batch"
    end

    # Value: protects=a listed name can't display differently from the branch it deletes; fails_when=paint_above_prompt stops running names through shown, so a bidi override reorders them; why_new=no test covered it, and this list is the only safeguard on -D; seam=winsize; no_claim=every terminal's rendering
    def test_paint_above_prompt_drops_bidi_from_a_listed_name
      sb = deletable_sidebar
      out = capture_io do
        stub_method(sb, :winsize, -> { [4, 40] }) { sb.send(:paint_above_prompt, ["! inno‮cent"]) }
      end.first
      refute_includes out, "‮"
      assert_includes out, "! innocent"
    end

    # Value: protects=a y typed before the list appeared can't answer it, while the plain prompt keeps working as it did; fails_when=delete skips the drain, drains after asking, or drains with no list showing; why_new=before this PR that y could only -d, and now it can -D unmerged work; seam=confirm + a real pipe as stdin; no_claim=terminal input parsing
    def test_keys_typed_before_a_list_appeared_cannot_answer_it
      [[false, true], [true, false]].each do |merged, drained|
        sb = deletable_sidebar
        planned = [WorkspaceBranches::Entry.new(name: "feature", sha: "abc", merged: merged)]
        reader, writer = IO.pipe
        writer.write("y")
        pending_at_ask = nil
        ask = lambda do |_msg|
          pending_at_ask = !IO.select([reader], nil, nil, 0).nil?
          false
        end
        original = $stdin
        begin
          $stdin = reader
          stub_method(WorkspaceBranches, :plan, ->(*) { planned }) do
            capture_io { stub_method(sb, :confirm, ask) { sb.send(:delete) } }
          end
        ensure
          $stdin = original
          reader.close
          writer.close
        end
        assert_equal !drained, pending_at_ask, merged ? "the plain prompt reads input as before" : "the list drains it"
      end
    end

    # Value: protects=the prompt says when branches stay because the plan can't tell, and none are force-deleted; fails_when=delete treats an unknown plan like an empty one and asks the plain question, or raises on nil; why_new=three reviewers found the silent keep; seam=WorkspaceBranches.plan + Process.spawn; no_claim=none
    def test_a_plan_that_cannot_tell_says_the_branches_stay
      sb = deletable_sidebar
      ENV["SWITCHBOARD_BIN"] = "/bin/switchboard"
      asked = nil
      spawned = nil
      sb.define_singleton_method(:reload) { |**| }
      stub_method(WorkspaceBranches, :plan, ->(*) {}) do
        stub_method(Git, :clean?, ->(*) { true }) do
          stub_method(Tmux, :session_of, ->(*) { "sb/home" }) do
            stub_method(Tmux, :session_name, ->(*) { "sb/app/a" }) do
              stub_method(Tmux, :kill, ->(*) {}) do
                stub_method(Process, :spawn, ->(*a, **) { spawned = a; 4242 }) do
                  stub_method(Process, :detach, ->(*) {}) do
                    stub_method(sb, :confirm, ->(msg) { asked = msg; true }) { sb.send(:delete) }
                  end
                end
              end
            end
          end
        end
      end
      assert_equal "delete a, keep its branches?", asked
      assert_equal ["feature", "--branches"], spawned.last(2), "an empty plan: nothing is deleted"
    ensure
      ENV.delete("SWITCHBOARD_BIN")
      PendingDelete.clear("/wt/a")
    end

    # Value: protects=a list that can't fit paints nothing and reports it, on any pane height; fails_when=it paints a partial list, or raises on a one-row pane; why_new=Codex showed names hidden behind a count still being deleted; seam=winsize; no_claim=none
    def test_paint_above_prompt_refuses_a_list_that_does_not_fit
      sb = deletable_sidebar
      [[4, %w[a b c d]], [1, %w[a]]].each do |rows, lines|
        result = :unset
        out = capture_io do
          stub_method(sb, :winsize, -> { [rows, 40] }) { result = sb.send(:paint_above_prompt, lines) }
        end.first
        assert_equal false, result, "#{rows} rows"
        assert_empty out
      end
      assert_equal true, sb.send(:paint_above_prompt, []), "no list always fits"
    end

    # Value: protects=a workspace with too many branches to list can still be deleted, and no unlisted branch is force-deleted; fails_when=delete hands the reaper the unlisted plan, or refuses outright as an earlier version did; why_new=adversarial review found the dead end on long-lived workspaces; seam=winsize + Process.spawn; no_claim=none
    def test_too_many_branches_to_list_keeps_them_and_still_deletes_the_workspace
      sb = deletable_sidebar
      ENV["SWITCHBOARD_BIN"] = "/bin/switchboard"
      planned = [WorkspaceBranches::Entry.new(name: "feature", sha: "abc", merged: false)]
      asked = nil
      spawned = nil
      sb.define_singleton_method(:reload) { |**| }
      stub_method(WorkspaceBranches, :plan, ->(*) { planned }) do
        stub_method(sb, :winsize, -> { [2, 40] }) do
          stub_method(Git, :clean?, ->(*) { true }) do
            stub_method(Tmux, :session_of, ->(*) { "sb/home" }) do
              stub_method(Tmux, :session_name, ->(*) { "sb/app/a" }) do
                stub_method(Tmux, :kill, ->(*) {}) do
                  stub_method(Process, :spawn, ->(*a, **) { spawned = a; 4242 }) do
                    stub_method(Process, :detach, ->(*) {}) do
                      stub_method(sb, :confirm, ->(msg) { asked = msg; true }) { sb.send(:delete) }
                    end
                  end
                end
              end
            end
          end
        end
      end
      assert_equal "delete a, keep its branches?", asked
      assert_equal ["--branches"], spawned.last(1), "an empty plan: nothing is deleted"
      refute_includes spawned, "abc:feature"
    ensure
      ENV.delete("SWITCHBOARD_BIN")
      PendingDelete.clear("/wt/a")
    end

    # Value: protects=answering no to the branch list deletes and hides nothing; fails_when=the first confirm's result is ignored or removal moves ahead of it; why_new=the dirty test answers yes to the first prompt; seam=confirm; no_claim=terminal input parsing
    def test_declining_the_delete_changes_nothing
      sb = deletable_sidebar
      planned = [WorkspaceBranches::Entry.new(name: "feature", sha: "abc", merged: false)]
      removed = false
      stub_method(WorkspaceBranches, :plan, ->(*) { planned }) do
        stub_method(Git, :remove_worktree, ->(*, **) { removed = true }) do
          capture_io { stub_method(sb, :confirm, ->(*) { false }) { sb.send(:delete) } }
        end
      end
      refute removed
      assert_empty PendingDelete.pending(["/wt/a"])
    end

    # Value: protects=the sync fallback deletes exactly what you confirmed when the reaper can't spawn; fails_when=the rescue calls remove! without branches:, leaking visited branches and running -d on the current one; why_new=the spawn-failure test asserts nothing about branches; seam=Process.spawn; no_claim=why the spawn fails
    def test_a_failed_spawn_keeps_the_confirmed_branches
      sb = deletable_sidebar
      ENV["SWITCHBOARD_BIN"] = "/bin/switchboard"
      planned = [WorkspaceBranches::Entry.new(name: "old", sha: "abc", merged: true)]
      deleted = nil
      stub_method(Process, :spawn, ->(*_a, **_k) { raise Errno::ENOENT }) do
        stub_method(Git, :remove_worktree, ->(*, **) { true }) do
          stub_method(Git, :worktrees, ->(*, **) { [] }) do
            stub_method(Deletion, :forget, ->(r) { deleted = r["branches"] and Deletion::Forgot.new(removed: [], kept: [], gone: [], failed: []) }) do
              sb.send(:start_removal, "/repos/app", "/wt/a", "feature", branches: planned)
            end
          end
        end
      end
      assert_equal ["abc:old"], deleted
    ensure
      ENV.delete("SWITCHBOARD_BIN")
    end

    # Value: protects=canceling a build without a working reaper still drops its placeholder
    # branch; fails_when=either synchronous call in start_removal stops passing force_branch:, so
    # the safe -d leaks one branch per cancel; why_new=the sync_remove test that covered this
    # moved to Workspaces.remove!, which can't see what start_removal hands it; seam=none;
    # no_claim=git's -D
    def test_both_synchronous_removals_keep_the_force_flag
      sb = deletable_sidebar
      calls = []
      stub_method(Git, :remove_worktree, ->(*, **) { true }) do
        stub_method(Git, :delete_branch, ->(_repo, b, force: false) { calls << [b, force] }) do
          sb.send(:start_removal, "/repos/app", "/wt/a", "no-binary", force_branch: true)
          ENV["SWITCHBOARD_BIN"] = "/bin/switchboard"
          stub_method(Process, :spawn, ->(*_a, **_k) { raise Errno::ENOENT }) do
            sb.send(:start_removal, "/repos/app", "/wt/a", "no-spawn", force_branch: true)
          end
        end
      end
      assert_equal [["no-binary", true], ["no-spawn", true]], calls
    ensure
      ENV.delete("SWITCHBOARD_BIN")
    end

    # Value: protects=canceling a dispatched build still spawns with --force-branch and no --branches; fails_when=to_args is called on nil and raises, or the flag is dropped and placeholder branches leak; why_new=sidebar_dispatch_test stubs start_removal; seam=Process.spawn; no_claim=the reaper's handling, which cli_test covers
    def test_spawning_without_a_plan_keeps_the_legacy_arguments
      sb = deletable_sidebar
      ENV["SWITCHBOARD_BIN"] = "/bin/switchboard"
      spawned = nil
      stub_method(Process, :spawn, ->(*a, **) { spawned = a; 4242 }) do
        stub_method(Process, :detach, ->(*) {}) do
          sb.send(:start_removal, "/repos/app", "/wt/a", "placeholder", force_branch: true)
        end
      end
      assert_equal ["/bin/switchboard", "reap-worktree", "/repos/app", "/wt/a", "placeholder", "--force-branch"], spawned
    ensure
      ENV.delete("SWITCHBOARD_BIN")
      PendingDelete.clear("/wt/a")
    end

    # bin present but the reaper spawn raises (e.g. a stale/broken SWITCHBOARD_BIN):
    # un-hide the row and remove synchronously so the delete still lands — never a
    # workspace hidden forever behind a reaper that never started.
    def test_delete_falls_back_to_sync_when_the_reaper_spawn_raises
      sb = deletable_sidebar
      ENV["SWITCHBOARD_BIN"] = "/bin/switchboard"
      removed = nil
      sb.define_singleton_method(:reload) { |**| }
      stub_method(Git, :clean?, ->(*) { true }) do
        stub_method(Process, :spawn, ->(*_a, **_k) { raise Errno::ENOENT }) do
          stub_method(Git, :remove_worktree, ->(repo, p, **) { removed = [repo, p]; true }) do
            stub_method(Git, :delete_branch, ->(*, **) { true }) do
              stub_method(Tmux, :session_of, ->(*) { "sb/home" }) do
                stub_method(Tmux, :session_name, ->(*) { "sb/app/a" }) do
                  stub_method(Tmux, :kill, ->(*) {}) do
                    stub_method(sb, :confirm, ->(*) { true }) do
                      sb.send(:delete)
                    end
                  end
                end
              end
            end
          end
        end
      end
      assert_equal ["/repos/app", "/wt/a"], removed, "a failed spawn falls back to synchronous removal"
      assert_empty PendingDelete.pending(["/wt/a"]), "and clears the optimistic hide marker"
      refute_includes sb.instance_variable_get(:@pending_delete), "/wt/a", "...in-memory too"
    ensure
      ENV.delete("SWITCHBOARD_BIN")
    end

    # The optimistic hide is a plain row transform: a pending path vanishes at once.
    def test_a_pending_delete_path_is_hidden_from_the_rows
      sb = sidebar(nodes: [proj("app"), ws("a", path: "/wt/a"), ws("b", path: "/wt/b")])
      sb.instance_variable_set(:@pending_delete, Set.new(["/wt/a"]))
      sb.send(:recompute_rows)
      assert_equal ["b"], ws_names(sb), "the workspace being deleted disappears immediately"
    end

    # --- remove_project: confirm -> unregister + close sessions ----------------

    def test_remove_project_unregisters_and_closes_sessions_when_confirmed
      File.write(Config.path, YAML.dump("projects" => [{ "name" => "app", "path" => "/repos/app" }]))
      sb = sidebar(nodes: [proj("app")], cursor: 0)
      sb.instance_variable_set(:@config, Config.new)
      killed = nil
      reloaded = false
      sb.define_singleton_method(:reload) { |**| reloaded = true }
      stub_method(Tmux, :session_of, ->(*) { "sb/home" }) do            # not in the project: no eject
        stub_method(Tmux, :kill_project_sessions, ->(name) { killed = name; [] }) do
          stub_method(sb, :confirm, ->(*) { true }) do
            sb.send(:remove_project, proj("app"))
          end
        end
      end
      assert_equal "app", killed, "closes the project's sessions"
      assert reloaded, "refreshes the tree in-process"
      refute Config.new.project("app"), "and unregisters it from the config"
    end

    def test_remove_project_is_a_noop_when_not_confirmed
      File.write(Config.path, YAML.dump("projects" => [{ "name" => "app", "path" => "/repos/app" }]))
      sb = sidebar(nodes: [proj("app")], cursor: 0)
      sb.instance_variable_set(:@config, Config.new)
      killed = false
      stub_method(Tmux, :kill_project_sessions, ->(*) { killed = true; [] }) do
        stub_method(sb, :confirm, ->(*) { false }) do
          sb.send(:remove_project, proj("app"))
        end
      end
      refute killed, "an unconfirmed remove closes nothing"
      assert Config.new.project("app"), "...and keeps the project registered"
    end

    # Removing the project whose session we're in would kill this sidebar's own
    # pane: fall back to home first, poke home to re-read the smaller config
    # (its git reload won't show it), and DON'T reload in-process — home drives.
    def test_remove_project_ejects_to_home_when_removing_the_session_were_in
      File.write(Config.path, YAML.dump("projects" => [{ "name" => "app", "path" => "/repos/app" }]))
      sb = sidebar(nodes: [proj("app")], cursor: 0)
      sb.instance_variable_set(:@config, Config.new)
      went_home = false
      poked = nil
      reloaded = false
      sb.define_singleton_method(:reload) { |**| reloaded = true }
      stub_method(Tmux, :session_of, ->(*) { "sb/app/feat" }) do        # we're inside the project
        stub_method(Tmux, :go_home, ->(*) { went_home = true }) do
          stub_method(Tmux, :poke_sidebar_of, ->(s, **kw) { poked = [s, kw] }) do
            stub_method(Tmux, :kill_project_sessions, ->(*) { [] }) do
              stub_method(sb, :confirm, ->(*) { true }) do
                sb.send(:remove_project, proj("app"))
              end
            end
          end
        end
      end
      assert went_home, "removing the session we're in falls back to home first"
      assert_equal [Tmux::HOME, { reload_config: true }], poked, "pokes home to re-read the smaller config"
      refute reloaded, "the dying sidebar doesn't reload in-process"
    end

    # --- R: force a PR refresh now (T4 manual trigger) -----------------------
    # A PR merged/closed on GitHub fires no local trigger, so R fans a refresh
    # across every registered project (bypassing the staleness gates) and notifies
    # so the keypress is felt even when nothing changed.
    def test_R_refreshes_every_registered_project_and_notifies
      ENV["SWITCHBOARD_BIN"] = "/opt/sb" # the wrapper is what lets a refresh spawn
      File.write(Config.path, YAML.dump("projects" => [{ "name" => "app", "path" => "/x" },
                                                        { "name" => "lib", "path" => "/y" }]))
      sb = sidebar(nodes: [proj("app")])
      sb.instance_variable_set(:@config, Config.new)
      refreshed = []
      sb.define_singleton_method(:maybe_refresh_prs) { |p| refreshed << p }
      notified = nil
      stub_method(Tmux, :notify, ->(msg) { notified = msg }) do
        sb.send(:dispatch, "R")
      end
      assert_equal %w[app lib], refreshed, "R refreshes every project, not just the highlighted one"
      assert_match(/refreshing PRs/, notified.to_s, "R confirms the keypress on the status line")
    end

    # Without the wrapper, maybe_refresh_prs can't spawn — so R must not claim a
    # refresh on the status line either.
    def test_R_is_silent_without_the_wrapper
      ENV.delete("SWITCHBOARD_BIN")
      File.write(Config.path, YAML.dump("projects" => [{ "name" => "app", "path" => "/x" }]))
      sb = sidebar(nodes: [proj("app")])
      sb.instance_variable_set(:@config, Config.new)
      refreshed = []
      sb.define_singleton_method(:maybe_refresh_prs) { |p| refreshed << p }
      notified = false
      stub_method(Tmux, :notify, ->(_msg) { notified = true }) do
        sb.send(:dispatch, "R")
      end
      assert_empty refreshed, "no wrapper ⇒ nothing spawns"
      refute notified, "...and no misleading 'refreshing' notify"
    end

    # --- O / open_repo: open the row's repo in the browser (issue #63) ---------
    # browse_args is the pure decision behind O: the `gh browse` sub-args, with
    # --branch only when the row has an OPEN PR. An open (or draft) PR guarantees
    # its head branch is still on the remote (GitHub closes a PR the instant its
    # branch is deleted), so /tree/<branch> resolves; a merged/closed PR keeps its
    # badge after the branch is gone, so it must NOT deep-link (it would 404).

    def tree_node(kind:, path: "/wt/x", branch: nil, pr: nil)
      Tree::Node.new(kind: kind, project: "app", path: path, branch: branch, pr: pr)
    end

    def test_browse_args_project_header_opens_repo_home
      assert_equal ["browse"], Sidebar::Actions.browse_args(tree_node(kind: "proj", path: "/repos/app"))
    end

    def test_browse_args_open_pr_deep_links_the_branch
      n = tree_node(kind: "ws", branch: "feat", pr: { "identifier" => "#7", "status" => "OPEN", "is_draft" => 0 })
      assert_equal ["browse", "--branch", "feat"], Sidebar::Actions.browse_args(n)
    end

    # A draft PR is OPEN (is_draft just flags the badge color), so its branch is on
    # the remote — deep-link it too.
    def test_browse_args_draft_pr_still_deep_links
      n = tree_node(kind: "ws", branch: "feat", pr: { "identifier" => "#8", "status" => "OPEN", "is_draft" => 1 })
      assert_equal ["browse", "--branch", "feat"], Sidebar::Actions.browse_args(n)
    end

    # The load-bearing correctness case: a merged PR's branch is often deleted, so
    # --branch would 404. Fall back to the repo home.
    def test_browse_args_merged_pr_falls_back_to_repo_home
      n = tree_node(kind: "br", branch: "feat", pr: { "identifier" => "#9", "status" => "MERGED", "is_draft" => 0 })
      assert_equal ["browse"], Sidebar::Actions.browse_args(n)
    end

    # A fresh, unpushed branch has no PR badge — repo home, never a 404.
    def test_browse_args_no_pr_falls_back_to_repo_home
      assert_equal ["browse"], Sidebar::Actions.browse_args(tree_node(kind: "ws", branch: "feat", pr: nil))
    end

    # Defensive: an OPEN PR with an empty branch (e.g. a detached-HEAD worktree)
    # must not emit `--branch ""` — fall back to repo home.
    def test_browse_args_open_pr_but_empty_branch_falls_back
      assert_equal ["browse"], Sidebar::Actions.browse_args(tree_node(kind: "ws", branch: "", pr: { "status" => "OPEN" }))
    end

    def test_browse_args_nil_or_pathless_returns_nil
      assert_nil Sidebar::Actions.browse_args(nil)
      assert_nil Sidebar::Actions.browse_args(tree_node(kind: "ws", path: nil, branch: "feat",
                                               pr: { "status" => "OPEN" }))
    end

    def test_dispatch_O_opens_the_repo
      sb = sidebar(nodes: [proj("app")])
      called = false
      sb.define_singleton_method(:open_repo) { called = true }
      sb.send(:dispatch, "O")
      assert called, "O routes to open_repo"
    end

    def test_dispatch_H_toggles_the_full_header
      sb = sidebar(nodes: [proj("app")])
      sb.send(:dispatch, "H")
      assert sb.instance_variable_get(:@full_header), "H routes to toggle_full_header"
      assert FullHeader.enabled?, "and writes through to the shared store"
    end

    # open_repo wires browse_args into the detached gh spawn, chdir'd to the row.
    def test_open_repo_spawns_gh_browse_in_the_rows_dir
      sb = sidebar(nodes: [proj("app")]) # proj path "/repos/app" → repo home
      captured = nil
      stub_method(Process, :spawn, ->(*a, **k) { captured = [a, k]; 4242 }) do
        stub_method(Process, :detach, ->(pid) { pid }) do
          sb.send(:open_repo)
        end
      end
      assert_equal ["gh", "browse"], captured[0]
      assert_equal "/repos/app", captured[1][:chdir]
    end

    # The UI-never-crashes guarantee: a missing dir / no `gh` raises SystemCallError
    # from spawn, which spawn_gh swallows — open_repo returns nil, never raises.
    def test_open_repo_survives_a_missing_dir_or_gh
      sb = sidebar(nodes: [proj("app")])
      stub_method(Process, :spawn, ->(*_a, **_k) { raise Errno::ENOENT }) do
        assert_nil sb.send(:open_repo)
      end
    end

    # O on the empty-tree home (no row → current nil → browse_args nil) must do
    # nothing — never spawn gh. Pins the open_repo early-return contract.
    def test_open_repo_on_empty_tree_does_not_spawn
      sb = sidebar(nodes: [])
      spawned = false
      stub_method(Process, :spawn, ->(*_a, **_k) { spawned = true; 0 }) do
        assert_nil sb.send(:open_repo)
      end
      refute spawned, "O on an empty tree must not spawn gh"
    end

    # Regression: open_pr now routes through the shared spawn_gh helper. It had no
    # test before; pin that the refactor preserves its exact gh invocation.
    def test_open_pr_still_spawns_gh_pr_view
      sb = sidebar(nodes: [proj("app"), tree_node(kind: "ws", path: "/wt/feat", branch: "feat")], cursor: 1)
      captured = nil
      stub_method(Process, :spawn, ->(*a, **k) { captured = [a, k]; 7 }) do
        stub_method(Process, :detach, ->(pid) { pid }) do
          sb.send(:open_pr)
        end
      end
      assert_equal ["gh", "pr", "view", "feat", "--web"], captured[0]
      assert_equal "/wt/feat", captured[1][:chdir]
    end

    def over_ssh(client = Tmux::Client.new(name: "/dev/ttys009", tty: "/dev/ttys009", pid: 20), &block)
      ENV["TMUX_PANE"] = "%7"
      stub_method(OpenLink, :remote_client, ->(pane) { client if pane == "%7" }, &block) # our own pane, or nobody's found
    end

    # Value: protects=the keypress reaches delivery: what the sidebar spawns is what the worker reads;
    # fails_when=to_args and parse disagree, or the plain gh call still runs over SSH; why_new=the
    # worker's own tests and the smoke test both start past this join; seam=Process.spawn;
    # no_claim=the CLI's dispatch (the smoke test runs it)
    def test_over_ssh_o_and_O_hand_the_worker_the_row
      pr = { "status" => "OPEN" }
      rows = [proj("app"), tree_node(kind: "ws", path: "/wt/feat", branch: "feat", pr: pr), tree_node(kind: "ws", path: "/wt/x", branch: "x")]
      { [1, :open_pr] => ["/wt/feat", "pr", "feat"], [1, :open_repo] => ["/wt/feat", "repo", "feat"],
        [2, :open_repo] => ["/wt/x", "repo", nil], [0, :open_repo] => ["/repos/app", "project", nil] }.each do |(cursor, key), want|
        ENV["SWITCHBOARD_BIN"] = "/opt/sb"
        spawned = []
        stub_method(Process, :spawn, ->(*a, **k) { spawned << [a, k]; 7 }) do
          stub_method(Process, :detach, ->(pid) { pid }) { over_ssh { sidebar(nodes: rows, cursor: cursor).send(key) } }
        end
        assert_equal 1, spawned.size, "one worker, no gh"
        argv, opts = spawned[0]
        assert_equal ["/opt/sb", OpenLink::COMMAND], argv.first(2)
        req = OpenLink.parse(argv.drop(2))
        assert_equal ["/dev/ttys009", 20, *want], [req.tty, req.pid, req.dir, req.kind, req.branch]
        assert opts[:pgroup], "closing the pane mustn't take the worker with it"
      end
    end

    # Value: protects=a row still building gets no advice about a lost folder; fails_when=O asks gh from a
    # folder that isn't there yet; why_new=creation rows have a path but no folder; seam=Process.spawn;
    # no_claim=none beyond protects
    def test_O_does_nothing_on_a_row_whose_folder_isnt_built_yet
      ENV["SWITCHBOARD_BIN"] = "/opt/sb"
      spawned = 0
      building = tree_node(kind: "ws", path: path("soon")).tap { |n| n[:creation] = { "state" => "building" } }
      stub_method(Process, :spawn, ->(*, **) { spawned += 1; 7 }) do
        stub_method(Process, :detach, ->(pid) { pid }) do
          over_ssh { sidebar(nodes: [proj("app"), building], cursor: 1).send(:open_repo) }
          assert_equal 0, spawned
          FileUtils.mkdir_p(path("soon"))
          over_ssh { sidebar(nodes: [proj("app"), building], cursor: 1).send(:open_repo) }
          assert_equal 1, spawned, "once it's there, O works"
        end
      end
    end

    # Value: protects=a page never opens on the machine nobody is at; fails_when=a failed worker falls
    # back to gh; why_new=new; seam=Process.spawn; no_claim=none beyond protects
    def test_over_ssh_a_worker_that_wont_start_says_so_and_opens_nothing
      ENV["SWITCHBOARD_BIN"] = "/opt/sb"
      tried = []
      told = []
      stub_method(Process, :spawn, ->(*a, **) { tried << a[0]; raise Errno::ENOENT }) do
        stub_method(Tmux, :notify, ->(msg, **kw) { told << [msg, kw] }) do
          over_ssh { sidebar(nodes: [proj("app")]).send(:open_repo) }
          ENV.delete("SWITCHBOARD_BIN")
          over_ssh { sidebar(nodes: [proj("app")]).send(:open_repo) }
        end
      end
      assert_equal ["/opt/sb"], tried
      assert_equal [[OpenLink::SPAWN_FAILED, { client: "/dev/ttys009" }]] * 2, told
    end

    # O (open the row's repo) needs no branch, so it works on every row kind. It no
    # longer rides the footer (one line now) — it lives in the ? overlay's action list.
    def test_overlay_advertises_O_repo
      sb = sidebar(nodes: [proj("app")])
      stub_method(Tmux, :pane_switch_keys, -> { [] }) do
        lines = sb.send(:help_lines, 40).map { |l| strip_ansi(l) }
        assert(lines.any? { |l| l.include?("O") && l.include?("open its repo") },
               "the overlay lists O (open repo)")
      end
    end

    # --- reload_config_and_rebuild: the post-edit (Ctrl-R) reload -------------
    # `e` lets you hand-edit raw YAML, so a syntax slip is expected. A bad save
    # must NOT tear the sidebar down: keep the last good @config and surface the
    # error on tmux's status line (Tmux.notify) instead.

    def test_reload_config_and_rebuild_keeps_last_good_config_on_bad_yaml
      File.write(Config.path, YAML.dump("worktree_root" => "~/wt", "projects" => []))
      sb = sidebar(nodes: [])
      good = Config.new
      sb.instance_variable_set(:@config, good)

      File.write(Config.path, "a: : :\n  - broken") # now invalid YAML
      captured = nil
      stub_method(Tmux, :notify, ->(msg) { captured = msg }) do
        sb.send(:reload_config_and_rebuild)
      end

      assert_same good, sb.instance_variable_get(:@config), "kept the last good config on a parse error"
      assert_match(/config not reloaded/, captured.to_s, "surfaced the error via tmux notify")
    end

    # Value: protects=after `e`, the next key acts on the same row even when the edit added rows
    # above it; fails_when=the keep_cursor wrap is removed; why_new=this reload path had no
    # cursor test; seam=none; no_claim=the tree tick and other windows, which keep the row number
    def test_reload_config_and_rebuild_keeps_the_cursor_on_its_row_when_the_cap_adds_rows_above
      app = temp_git_repo("app")
      many = path("wt-many")
      git(app, "worktree", "add", "-q", "-b", "b0", many)
      (1..6).each { |i| git(many, "checkout", "-q", "-b", "b#{i}") }
      other = temp_git_repo("other")
      below = path("wt-below")
      git(other, "worktree", "add", "-q", "-b", "solo", below)
      projects = [{ "name" => "app", "path" => app }, { "name" => "other", "path" => other }]

      File.write(Config.path, YAML.dump("max_branch_history" => 2, "projects" => projects))
      sb = sidebar(nodes: [])
      sb.instance_variable_set(:@config, Config.new)
      sb.send(:rebuild)
      target = rows_of(sb).index { |n| n.kind == "ws" && n.name == "wt-below" }
      sb.instance_variable_set(:@cursor, target)

      File.write(Config.path, YAML.dump("max_branch_history" => 6, "projects" => projects))
      sb.send(:reload_config_and_rebuild)

      assert_operator rows_of(sb).index { |n| n.kind == "ws" && n.name == "wt-below" }, :>, target, "rows landed above"
      assert_equal "wt-below", current_node(sb).name, "the cursor followed its row"
    end

    # Value: protects=the selection holds when a warm reload lands between saving the config and
    # quitting the editor; fails_when=warm_reload rebuilds without keep_cursor, so the post-edit
    # reload then keeps the wrong row; why_new=the test above has no warm reload; seam=none;
    # no_claim=that the warm frame matches the switch-in frame (manual)
    def test_a_warm_reload_during_a_config_edit_keeps_the_cursor_on_its_row
      app = temp_git_repo("app")
      many = path("wt-many")
      git(app, "worktree", "add", "-q", "-b", "b0", many)
      (1..6).each { |i| git(many, "checkout", "-q", "-b", "b#{i}") }
      other = temp_git_repo("other")
      git(other, "worktree", "add", "-q", "-b", "solo", path("wt-below"))
      projects = [{ "name" => "app", "path" => app }, { "name" => "other", "path" => other }]

      File.write(Config.path, YAML.dump("max_branch_history" => 2, "projects" => projects))
      sb = sidebar(nodes: [])
      sb.send(:rebuild)
      sb.instance_variable_set(:@cursor, rows_of(sb).index { |n| n.kind == "ws" && n.name == "wt-below" })

      File.write(Config.path, YAML.dump("max_branch_history" => 6, "projects" => projects))
      later = File.mtime(Config.path) + 2 # refresh_config is gated on mtime, which a coarse clock can repeat
      File.utime(later, later, Config.path)
      sb.send(:warm_reload, nil)
      assert_equal "wt-below", current_node(sb).name, "the warm reload held the row"
      sb.send(:reload_config_and_rebuild)
      assert_equal "wt-below", current_node(sb).name, "and the post-edit reload still has it"
    end

    # Value: protects=lowering the cap under a selected branch row leaves a valid selection;
    # fails_when=keep_cursor assigns nil or the clamp is lost, so the next key acts on nothing;
    # why_new=no sidebar test reaches keep_cursor's row-gone path; seam=none; no_claim=which row
    # it lands on beyond being in range
    def test_reload_config_and_rebuild_leaves_a_valid_cursor_when_a_lower_cap_drops_its_row
      app = temp_git_repo("app")
      many = path("wt-many")
      git(app, "worktree", "add", "-q", "-b", "b0", many)
      (1..6).each { |i| git(many, "checkout", "-q", "-b", "b#{i}") }
      projects = [{ "name" => "app", "path" => app }]

      File.write(Config.path, YAML.dump("max_branch_history" => 6, "projects" => projects))
      sb = sidebar(nodes: [])
      sb.send(:rebuild)
      sb.instance_variable_set(:@cursor, rows_of(sb).index { |n| n.kind == "br" && n.branch == "b1" })

      File.write(Config.path, YAML.dump("max_branch_history" => 2, "projects" => projects))
      sb.send(:reload_config_and_rebuild)

      refute_includes rows_of(sb).map(&:branch), "b1", "the row is gone"
      assert_kind_of Integer, cursor_of(sb)
      assert current_node(sb), "the cursor still names a row"
    end

    # --- edit_config: the `e` command handed to edit_in_home ------------------
    # The editor is left UNescaped so the spawned shell resolves $EDITOR at run
    # time (the nvim fix); the path is escaped; the trailer returns to origin and
    # pokes that sidebar to re-read config.
    def test_edit_config_builds_a_runtime_resolved_editor_command
      ENV["SWITCHBOARD_BIN"] = "/opt/sb"
      captured = nil
      stub_method(Tmux, :session_of, -> { "sb/app/feat" }) do
        stub_method(Editor, :edit_in_home, ->(cmd) { captured = cmd }) do
          sidebar(nodes: []).send(:edit_config)
        end
      end
      assert captured.start_with?("${VISUAL:-${EDITOR:-vi}} "), "editor resolved by the spawned shell, not baked"
      assert_includes captured, Shellwords.escape(Config.path)
      assert_match(%r{/opt/sb reload-config sb/app/feat\z}, captured, "returns to origin + reloads on :q")
    end

    # Pressing `e` from outside tmux (or with no TMUX_PANE) makes Tmux.session_of
    # nil; .to_s collapses it to "", so the trailer still emits a reload-config
    # with an empty origin — which reload_config_poke special-cases back to HOME.
    # Must not raise and must still carry the trailer.
    def test_edit_config_tolerates_a_nil_origin_session
      captured = nil
      stub_method(Tmux, :session_of, -> { nil }) do
        stub_method(Editor, :edit_in_home, ->(cmd) { captured = cmd }) do
          sidebar(nodes: []).send(:edit_config)
        end
      end
      assert_match(/reload-config\s*('')?\z/, captured.to_s, "empty origin still produces a reload trailer")
    end

    # --- n (background dispatch) and switch -----------------------------------

    # A sidebar whose @config is the given YAML data.
    # REGRESSION: setup runs once per WORKTREE, not once per session. Re-entering an
    # existing workspace must carry the agent command only.
    def test_switch_never_carries_the_setup_command
      sb = sidebar_with_config({ "session_command" => "claude",
                                 "projects" => [{ "name" => "app", "path" => "/p",
                                                  "worktree_creation_command" => "bundle install" }] },
                               nodes: [proj("app"), ws("a", path: "/wt/a")])
      captured = :unset
      stub_method(Tmux, :go, ->(_wt, start:) { captured = start }) do
        sb.send(:switch, ws("a", path: "/wt/a"))
      end
      assert_equal "claude", captured, "switching into an existing workspace must not re-run setup"
    end

    # Value: protects=re-entering a workspace whose session died starts a `{task}` session_command as the bare command; fails_when=entry_command passes session_command_for raw, typing a literal `{task}` that the agent reads as its prompt; why_new=switch tests use a plain `claude`; {task} substitution is tested only in the launcher; seam=none; no_claim=quote-context substitution
    def test_switch_resolves_a_task_template_to_the_bare_command
      sb = sidebar_with_config({ "session_command" => "claude --model opus {task}",
                                 "projects" => [{ "name" => "app", "path" => "/p" }] },
                               nodes: [proj("app"), ws("a", path: "/wt/a")])
      captured = :unset
      stub_method(Tmux, :go, ->(_wt, start:) { captured = start }) do
        sb.send(:switch, ws("a", path: "/wt/a"))
      end
      assert_equal "claude --model opus", captured.strip, "no literal {task} reaches the shell"
    end

    # Value: protects=opening a workspace whose session died resumes its recorded conversation, and a skip says why in the pane; fails_when=entry_command ignores Resume.for_open, or a skip is silent; why_new=new behavior; seam=Resume.for_open/launched stubbed; no_claim=the record and its rules (resume_test)
    def test_switch_resumes_a_recorded_conversation_or_says_why_not
      sb = sidebar_with_config({ "session_command" => "claude", "projects" => [{ "name" => "app", "path" => "/p" }] },
                               nodes: [proj("app"), ws("a", path: "/wt/a")])
      captured = :unset
      launched = []
      answer = ["claude --resume abc", nil]
      stub_method(Tmux, :session_for, ->(*) { nil }) do
        stub_method(Resume, :for_open, ->(*) { answer }) do
          stub_method(Resume, :launched, ->(path) { launched << path }) do
            stub_method(Tmux, :go, ->(_wt, start:) { captured = start }) do
              sb.send(:switch, ws("a", path: "/wt/a"))
              assert_equal "claude --resume abc", captured
              assert_equal ["/wt/a"], launched, "a resume gets its launch check"

              answer = [nil, :transcript_gone]
              sb.send(:switch, ws("a", path: "/wt/a"))
              assert_match(/\Aecho .*transcript-gone.*; claude\z/, captured)
              answer = [nil, :no_record]
              sb.send(:switch, ws("a", path: "/wt/a"))
              assert_equal "claude", captured, "nothing recorded: today's fresh start, quietly"
              assert_equal ["/wt/a"], launched, "only a resume is checked"
            end
          end
        end
      end
    end

    # n is a dispatch: it records the build, spawns the detached worker and returns —
    # no git, no tmux switch on the input loop. The setup + agent contract it used to
    # compose now lives in the launcher (creator_dispatch_test ports every assertion).
    def test_create_spawns_the_worker_and_never_switches
      sb = sidebar_with_config({ "worktree_root" => path("wts"), "session_command" => "claude",
                                 "projects" => [{ "name" => "app", "path" => temp_git_repo("app", origin: true) }] })
      spawned = nil
      switched = false
      ENV["SWITCHBOARD_BIN"] = "/bin/switchboard"
      stub_method(sb, :prompt_line, ->(*_a, **_k) { "fix the flaky test" }) do
        stub_method(Process, :spawn, ->(*args, **_o) { spawned = args; 4242 }) do
          stub_method(Process, :detach, ->(_pid) {}) do
            stub_method(Tmux, :go, ->(*_a, **_k) { switched = true }) do
              stub_method(Tmux, :broadcast_warm, ->(**_k) {}) do
                stub_method(sb, :reload, -> {}) { sb.send(:create) }
              end
            end
          end
        end
      end
      rec = Creation.all.first
      assert_equal "fix the flaky test", rec["task"]
      assert_equal "queued", rec["state"]
      assert_equal ["/bin/switchboard", "create-workspace", rec["id"]], spawned
      refute switched, "dispatch never switches you into the new workspace"
    end

    def test_create_esc_dispatches_nothing
      sb = sidebar_with_config({ "worktree_root" => path("wts"),
                                 "projects" => [{ "name" => "app", "path" => "/p" }] })
      stub_method(sb, :prompt_line, ->(*_a, **_k) {}) { sb.send(:create) }
      assert_empty Creation.all
    end

    def test_create_asks_for_a_task_naming_the_project
      sb = sidebar_with_config({ "projects" => [{ "name" => "app", "path" => "/p" }] })
      seen = nil
      stub_method(sb, :prompt_line, lambda { |label, hint:, task:|
        seen = [label, hint, task]
        nil
      }) { sb.send(:create) }
      assert_equal ["app task", " (↵ = no task · esc)", true], seen
    end

    def test_create_without_the_wrapper_fails_the_record_at_once
      sb = sidebar_with_config({ "worktree_root" => path("wts"),
                                 "projects" => [{ "name" => "app", "path" => temp_git_repo("app", origin: true) }] })
      ENV.delete("SWITCHBOARD_BIN")
      flashed = []
      # The real flash waits for a key, which hangs the suite on an idle stdin.
      stub_method(sb, :flash, ->(msg) { flashed << msg }) do
        stub_method(sb, :prompt_line, ->(*_a, **_k) { "" }) do
          stub_method(Tmux, :broadcast_warm, ->(**_k) {}) do
            stub_method(sb, :reload, -> {}) { sb.send(:create) }
          end
        end
      end
      assert_equal [Creator::SPAWN_FAILED], flashed
      rec = Creation.all.first
      assert_equal "failed", rec["state"]
      assert_equal "didnt_start", rec["reason"]
    end

    # D12: re-entering a dispatched workspace whose setup failed (its session gone after
    # a quit) opens a plain shell with the reason, never the agent.
    def test_switch_into_a_failed_dispatch_opens_a_plain_shell
      sb = sidebar_with_config({ "session_command" => "claude",
                                 "projects" => [{ "name" => "app", "path" => "/p" }] },
                               nodes: [proj("app"), ws("a", path: "/wt/a")])
      rec = Creation.create(project: "app", name: "a", path: "/wt/a", task: "")
      Creation.transition(rec["id"], from: :queued, to: :launching)
      Creation.mark_failed(rec["id"], "setup", 1, from: "launching")
      sb.send(:index_creations, Creation.all)
      captured = :unset
      stub_method(Tmux, :go, ->(_wt, start:) { captured = start }) { sb.send(:switch, ws("a", path: "/wt/a")) }
      refute_includes captured, "claude"
      assert_equal ["echo", "switchboard: setup did not succeed (setup exit 1), so switchboard won't start the agent here; finish setup and start it by hand, or press d on the row"],
                   Shellwords.split(captured)
    end

    # Setup DID succeed (the agent exited fast, or a quit landed in the grace): the tree
    # is set up, so re-entering it starts the agent like any other workspace.
    def test_switch_into_a_set_up_but_canceled_dispatch_starts_the_agent
      sb = sidebar_with_config({ "session_command" => "claude",
                                 "projects" => [{ "name" => "app", "path" => "/p" }] },
                               nodes: [proj("app"), ws("a", path: "/wt/a")])
      rec = Creation.create(project: "app", name: "a", path: "/wt/a", task: "")
      Creation.transition(rec["id"], from: :queued, to: :launching, worktree_added: true, setup_ok: true)
      Creation.cancel_all
      sb.send(:index_creations, Creation.all)
      captured = :unset
      stub_method(Tmux, :go, ->(_wt, start:) { captured = start }) { sb.send(:switch, ws("a", path: "/wt/a")) }
      assert_equal "claude", captured
    end

    # The same guard after a quit mid-setup: the build was canceled, not failed, but its
    # setup never finished either.
    def test_switch_into_a_canceled_dispatch_opens_a_plain_shell
      sb = sidebar_with_config({ "session_command" => "claude",
                                 "projects" => [{ "name" => "app", "path" => "/p" }] },
                               nodes: [proj("app"), ws("a", path: "/wt/a")])
      rec = Creation.create(project: "app", name: "a", path: "/wt/a", task: "")
      Creation.transition(rec["id"], from: :queued, to: :launching, worktree_added: true)
      Creation.cancel_all
      sb.send(:index_creations, Creation.all)
      captured = :unset
      stub_method(Tmux, :go, ->(_wt, start:) { captured = start }) { sb.send(:switch, ws("a", path: "/wt/a")) }
      refute_includes captured, "claude"
      assert_equal ["echo", Creation.notice(:reentry_canceled)], Shellwords.split(captured)
    end

    # Value: protects=re-entering a build still in flight (its session died mid-setup) never starts the agent; fails_when=entry_command guards only failed/canceled records; why_new=the switch guards were tested only for terminal states; seam=none; no_claim=GC later marking the build interrupted
    def test_switch_into_a_build_still_in_flight_opens_a_plain_shell
      %w[building launching].each do |state|
        Creation.all.each { |r| Creation.delete(r["id"]) }
        sb = sidebar_with_config({ "session_command" => "claude",
                                   "projects" => [{ "name" => "app", "path" => "/p" }] },
                                 nodes: [proj("app"), ws("a", path: "/wt/a")])
        rec = Creation.create(project: "app", name: "a", path: "/wt/a", task: "")
        Creation.transition(rec["id"], from: :queued, to: state, worktree_added: true)
        sb.send(:index_creations, Creation.all)
        captured = :unset
        stub_method(Tmux, :go, ->(_wt, start:) { captured = start }) { sb.send(:switch, ws("a", path: "/wt/a")) }
        assert_equal ["echo", Creation.notice(:reentry_building)], Shellwords.split(captured), state
      end
    end

    # Value: protects=a sidebar rename tells YOU the Claude session will follow (its agent sees
    # /rename appear); fails_when=the notice is dropped or fires when no worker spawned;
    # why_new=red-team (the CLI had the notice, the sidebar didn't); seam=none
    def test_rename_posts_a_status_line_notice_only_when_the_session_sync_spawned
      File.write(Config.path, YAML.dump("projects" => [{ "name" => "app", "path" => "/repos/app" }]))
      [[true, 1], [false, 0]].each do |spawned, notices|
        sb = sidebar(nodes: [proj("app"), ws("old")], cursor: 1)
        sb.instance_variable_set(:@config, Config.new)
        said = []
        stub_method(sb, :prompt_line, ->(*, **) { "new" }) do
          stub_method(sb, :reload, -> {}) do
            stub_method(Rename, :perform, ->(*) { Rename::Result.new(:ok, "/wt/new", spawned) }) do
              stub_method(Tmux, :notify, ->(msg) { said << msg }) { sb.send(:rename) }
            end
          end
        end
        assert_equal notices, said.grep(/Claude session there will be renamed/).size, "spawned=#{spawned}"
      end
    end
  end
end
