# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # Config.scaffold / default_data — the single source of truth for an empty
  # config, shared by init, `config`, and install. The load-bearing guarantee is
  # "never clobber an existing file", since install runs scaffold unconditionally.
  class ConfigTest < SandboxTest
    def test_default_data_shape
      assert_equal({ "worktree_root" => Config::DEFAULT_ROOT, "projects" => [] }, Config.default_data)
    end

    def test_default_data_is_a_fresh_hash_each_call
      refute_same Config.default_data, Config.default_data
    end

    def test_scaffold_writes_empty_config_when_absent
      refute Config.exist?
      Config.scaffold
      assert Config.exist?
      assert_effective_default_config(YAML.safe_load_file(Config.path))
    end

    # The scaffold is an annotated template so a fresh install discovers the optional
    # knobs in the file itself. The invariant: only worktree_root + projects carry
    # VALUES, so the effective config equals default_data. The nested-map headers
    # (sounds/tmux_keys/sidebar_keys) are present but EMPTY (nil) — that reads
    # identically to absent everywhere (@data["sounds"] is nil either way), so a
    # child override is a single uncomment away with its parent already in place.
    def test_scaffold_template_parses_to_default_data
      assert_effective_default_config(YAML.safe_load(Config::SCAFFOLD_TEMPLATE))
    end

    def test_scaffold_nested_map_headers_are_present_but_empty
      parsed = YAML.safe_load(Config::SCAFFOLD_TEMPLATE)
      %w[sounds tmux_keys sidebar_keys].each do |header|
        assert parsed.key?(header), "#{header} header is active so a child is one uncomment away"
        assert_nil parsed[header], "#{header} header is empty, so it changes nothing (reads as absent)"
      end
    end

    def test_scaffold_template_advertises_the_optional_knobs
      %w[tmux_keys sidebar_keys sounds session_command worktree_creation_command base prune_on_launch
         projects_root auto_rename diff_counts prewarm remote_link_stale_after update_check
         sync_session_name count_indicator agent_dispatch max_branch_history sidebar_mouse home_tank].each do |knob|
        assert_includes Config::SCAFFOLD_TEMPLATE, knob, "a fresh config should advertise #{knob}"
      end
    end

    # A fresh install should show EVERY settable in-sidebar key (#108 follow-up), not
    # a teaser — so a new Keymap action can't be added without surfacing it in the
    # scaffold for a new user to discover.
    def test_scaffold_template_lists_every_sidebar_key_action
      Keymap::ACTIONS.each do |a|
        # The two-space indent BEFORE the comment marker is load-bearing: it keeps
        # each key a child of `sidebar_keys:` after the natural uncomment (delete the
        # `# `), instead of orphaning it at the margin where switchboard ignores it.
        assert_includes Config::SCAFFOLD_TEMPLATE, "  # #{a.name}: ",
                        "the scaffold should show the #{a.name} sidebar key, indented under sidebar_keys:"
      end
    end

    # The hardening that makes the misindent recoverable: with the header already
    # active, enabling a key is a SINGLE uncomment of one child the natural way (delete
    # the leading `# `, keep the indent) — it must land in the nested map, not as a
    # stray top-level key. Guards against a regression to the flush-left `#   child`
    # style (or a re-commented header) that produced the original trap.
    def test_scaffold_sidebar_key_uncomments_into_a_nested_map
      enabled = Config::SCAFFOLD_TEMPLATE.sub("  # new_workspace: n", "  new_workspace: w")
      data = YAML.safe_load(enabled)
      assert_equal({ "new_workspace" => "w" }, data["sidebar_keys"])
      refute data.key?("new_workspace"), "an uncommented child must not land at the top level"
    end

    def test_scaffold_writes_the_annotated_template_but_parses_to_defaults
      Config.scaffold
      body = File.read(Config.path)
      assert_includes body, "tmux_keys", "the written file shows the keybinding knob"
      assert_includes body, "# switchboard config", "and the header pointer to the README"
      assert_effective_default_config(YAML.safe_load_file(Config.path))
    end

    def test_scaffold_returns_the_path
      assert_equal Config.path, Config.scaffold
    end

    def test_scaffold_never_clobbers_an_existing_config
      File.write(Config.path, "worktree_root: /custom\nprojects:\n  - name: x\n    path: /p\n")
      before = File.read(Config.path)
      Config.scaffold
      assert_equal before, File.read(Config.path)
    end

    def test_scaffold_never_clobbers_a_malformed_config
      File.write(Config.path, "}{ definitely not yaml")
      Config.scaffold
      assert_equal "}{ definitely not yaml", File.read(Config.path)
    end

    def test_scaffold_never_clobbers_an_empty_file
      File.write(Config.path, "")
      Config.scaffold
      assert_equal "", File.read(Config.path)
    end

    # add_project shares default_data for its fresh-file fallback (changed in this
    # PR) — the single config-write path behind CLI add/clone and the sidebar.
    def test_add_project_writes_a_wellformed_config_when_absent
      refute Config.exist?
      entry = Config.add_project("app", "/repos/app", "origin/main")
      data = YAML.safe_load_file(Config.path)
      assert_equal Config::DEFAULT_ROOT, data["worktree_root"]
      assert_equal([{ "name" => "app", "path" => "/repos/app", "base" => "origin/main" }], data["projects"])
      assert_equal "app", entry["name"]
    end

    def test_add_project_appends_preserving_existing_projects
      File.write(Config.path, "worktree_root: /mine\nprojects:\n  - name: a\n    path: /p\n")
      Config.add_project("b", "/q")
      names = YAML.safe_load_file(Config.path)["projects"].map { |p| p["name"] }
      assert_equal %w[a b], names
    end

    # Every config write must be atomic (temp+rename), not a raw File.write. A
    # sidebar now re-reads config on every rebuild and stats it in warm_fingerprint,
    # so a plain File.write's O_TRUNC window would let a peer read the empty file —
    # valid YAML, so load_error wouldn't catch it — and adopt a zero-project config,
    # blanking its whole tree. Assert all three write paths route through
    # MarkerBlock.atomic_write, the shared symlink-/mode-aware temp+rename writer.
    def test_every_config_write_is_atomic
      calls = []
      stub_method(MarkerBlock, :atomic_write, ->(f, c) { calls << f; File.write(f, c) }) do
        Config.scaffold                        # first write (create)
        Config.add_project("app", "/repos/app") # O_TRUNC an existing file — the hot race
        Config.remove_project("app")            # ...and its inverse
      end
      assert_equal [Config.path, Config.path, Config.path], calls,
                   "scaffold, add_project, and remove_project all persist via the atomic temp+rename writer"
    end

    # --- remove_project: the inverse write path (single source of truth) ------

    def test_remove_project_drops_the_named_entry_and_keeps_the_rest
      File.write(Config.path, YAML.dump("worktree_root" => "/mine", "projects" => [
                                          { "name" => "a", "path" => "/p" },
                                          { "name" => "b", "path" => "/q", "base" => "origin/dev" }
                                        ]))
      removed = Config.remove_project("a")
      data = YAML.safe_load_file(Config.path)
      assert_equal({ "name" => "a", "path" => "/p" }, removed, "returns the removed raw entry")
      assert_equal %w[b], data["projects"].map { |p| p["name"] }
      assert_equal "/mine", data["worktree_root"], "preserves the rest of the config"
      assert_equal "origin/dev", data["projects"].first["base"], "preserves the survivor's keys"
    end

    def test_remove_project_returns_nil_for_an_unknown_name
      File.write(Config.path, YAML.dump("projects" => [{ "name" => "a", "path" => "/p" }]))
      assert_nil Config.remove_project("nope")
      assert_equal %w[a], YAML.safe_load_file(Config.path)["projects"].map { |p| p["name"] },
                   "an unknown name leaves the config untouched"
    end

    def test_remove_project_returns_nil_when_no_config_exists
      refute Config.exist?
      assert_nil Config.remove_project("a")
    end

    # --- resolution accessors (extends #18's scaffold/add_project coverage) ---
    # The session_command chain is the part issue #10 specifically named and #18
    # didn't touch: global default, per-project override, empty->global fallback,
    # unknown project.

    # Build a Config from a raw hash written to the sandboxed config path.
    def cfg(data)
      File.write(Config.path, YAML.dump(data))
      Config.new
    end

    def test_worktree_root_defaults_and_expands
      assert_equal File.expand_path(Config::DEFAULT_ROOT), cfg({}).worktree_root
      assert_equal File.expand_path("/tmp/wt"), cfg("worktree_root" => "/tmp/wt").worktree_root
    end

    def test_projects_root_defaults_and_overrides
      assert_equal File.expand_path(Config::DEFAULT_PROJECTS_ROOT), cfg({}).projects_root
      assert_equal File.expand_path("/src"), cfg("projects_root" => "/src").projects_root
    end

    def test_base_defaults_to_origin_main_and_overrides
      assert_equal "origin/main", cfg({}).base
      assert_equal "origin/main", cfg("base" => "").base   # empty -> default
      assert_equal "main", cfg("base" => "main").base
    end

    def test_branch_prefix_is_nil_unless_set
      assert_nil cfg({}).branch_prefix
      assert_nil cfg("branch_prefix" => "").branch_prefix
      assert_equal "wvmitchell", cfg("branch_prefix" => "wvmitchell").branch_prefix
    end

    # A user-typed surrounding slash must be stripped — switchboard owns the
    # separator, so "wvmitchell/" would otherwise build the invalid ref
    # "wvmitchell//<name>" and silently break every create + rename.
    def test_branch_prefix_strips_surrounding_slashes
      assert_equal "wvmitchell", cfg("branch_prefix" => "wvmitchell/").branch_prefix
      assert_equal "wvmitchell", cfg("branch_prefix" => "wvmitchell//").branch_prefix
      assert_equal "wvmitchell", cfg("branch_prefix" => "/wvmitchell/").branch_prefix
      assert_equal "team/wvmitchell", cfg("branch_prefix" => "team/wvmitchell/").branch_prefix
      assert_nil cfg("branch_prefix" => "/").branch_prefix
    end

    def test_auto_rename_on_by_default_off_only_when_false
      assert cfg({}).auto_rename?
      assert cfg("auto_rename" => true).auto_rename?
      refute cfg("auto_rename" => false).auto_rename?
    end

    # The global×project matrix: an explicit per-project value wins; absent inherits.
    def test_auto_rename_for_resolution_matrix
      proj = ->(extra) { { "projects" => [{ "name" => "p", "path" => "/p" }.merge(extra)] } }
      # per-project false beats global true; per-project true beats global false
      refute cfg(proj.call("auto_rename" => false).merge("auto_rename" => true)).auto_rename_for("p")
      assert cfg(proj.call("auto_rename" => true).merge("auto_rename" => false)).auto_rename_for("p")
      # no per-project key -> inherit the global
      assert cfg(proj.call({}).merge("auto_rename" => true)).auto_rename_for("p")
      refute cfg(proj.call({}).merge("auto_rename" => false)).auto_rename_for("p")
      # nothing set anywhere -> on (inherits the global default)
      assert cfg(proj.call({})).auto_rename_for("p")
    end

    def test_agent_dispatch_on_by_default_off_only_when_false
      assert cfg({}).agent_dispatch?
      refute cfg("agent_dispatch" => false).agent_dispatch?
      assert_empty cfg("agent_dispatch" => false).unknown_keys, "doctor knows the key"
    end
    
    def test_agent_dispatch_for_resolution_matrix
      proj = ->(extra) { { "projects" => [{ "name" => "p", "path" => "/p" }.merge(extra)] } }
      refute cfg(proj.call("agent_dispatch" => false).merge("agent_dispatch" => true)).agent_dispatch_for("p")
      assert cfg(proj.call("agent_dispatch" => true).merge("agent_dispatch" => false)).agent_dispatch_for("p")
      refute cfg(proj.call({}).merge("agent_dispatch" => false)).agent_dispatch_for("p")
      assert cfg(proj.call({})).agent_dispatch_for("p")
    end
    
    def test_background_presence_on_by_default_off_only_when_false
      assert cfg({}).background_presence?
      assert cfg("background_presence" => true).background_presence?
      refute cfg("background_presence" => false).background_presence?
    end

    # The global×project matrix, mirroring auto_rename.
    def test_background_presence_for_resolution_matrix
      proj = ->(extra) { { "projects" => [{ "name" => "p", "path" => "/p" }.merge(extra)] } }
      refute cfg(proj.call("background_presence" => false).merge("background_presence" => true)).background_presence_for("p")
      assert cfg(proj.call("background_presence" => true).merge("background_presence" => false)).background_presence_for("p")
      assert cfg(proj.call({}).merge("background_presence" => true)).background_presence_for("p")
      refute cfg(proj.call({}).merge("background_presence" => false)).background_presence_for("p")
      assert cfg(proj.call({})).background_presence_for("p"), "nothing set -> inherits the on default"
    end

    def test_sync_session_name_on_by_default_off_only_when_false
      assert cfg({}).sync_session_name?
      refute cfg("sync_session_name" => false).sync_session_name?
    end

    def test_sync_session_name_for_resolution_matrix
      proj = ->(extra) { { "projects" => [{ "name" => "p", "path" => "/p" }.merge(extra)] } }
      refute cfg(proj.call("sync_session_name" => false).merge("sync_session_name" => true)).sync_session_name_for("p")
      assert cfg(proj.call("sync_session_name" => true).merge("sync_session_name" => false)).sync_session_name_for("p")
      refute cfg(proj.call({}).merge("sync_session_name" => false)).sync_session_name_for("p")
      assert cfg(proj.call({})).sync_session_name_for("p"), "nothing set -> inherits the on default"
    end

    def test_prune_on_launch_on_by_default_off_only_when_false
      assert cfg({}).prune_on_launch?
      assert cfg("prune_on_launch" => true).prune_on_launch?
      refute cfg("prune_on_launch" => false).prune_on_launch?
    end

    # Value: protects=the cap's default and that any positive whole number is used as written;
    # fails_when=the default moves or a bound creeps in; why_new=the key is new; seam=none;
    # no_claim=that the value reaches the rows (tree and sidebar tests)
    def test_max_branch_history_defaults_to_10_and_uses_a_valid_value_as_written
      assert_equal 10, cfg({}).max_branch_history
      assert_equal 10, cfg("max_branch_history" => nil).max_branch_history, "a bare key reads as unset"
      [1, 16, 500, 2**63 - 1].each { |n| assert_equal n, cfg("max_branch_history" => n).max_branch_history }
      assert_empty cfg("max_branch_history" => 12).unknown_keys, "a known key, so doctor never flags it"
    end

    # Value: protects=no bad value reaches Git, where -1, "10", true and 2**63 raise on the
    # rebuild path and false means no cap; fails_when=the validation loosens; why_new=the key is
    # new; seam=none; no_claim=none beyond protects
    def test_max_branch_history_falls_back_on_anything_but_a_usable_count
      [0, -1, 10.5, "10", "abc", true, false, 2**63, [3], { "a" => 1 }].each do |bad|
        assert_equal 10, cfg("max_branch_history" => bad).max_branch_history, "#{bad.inspect} should fall back"
      end
    end

    # Minutes in the file, seconds out; false / 0 turn the grey stale ⇅ off, and a
    # value that makes no sense keeps the 120-minute default rather than misbehaving.
    def test_remote_link_stale_after_minutes_with_off_and_a_safe_default
      assert_equal 7200, cfg({}).remote_link_stale_after
      assert_equal 1800, cfg("remote_link_stale_after" => 30).remote_link_stale_after
      assert_nil cfg("remote_link_stale_after" => false).remote_link_stale_after
      assert_nil cfg("remote_link_stale_after" => 0).remote_link_stale_after
      assert_equal 7200, cfg("remote_link_stale_after" => -5).remote_link_stale_after
      assert_equal 7200, cfg("remote_link_stale_after" => "soon").remote_link_stale_after
      assert_empty cfg("remote_link_stale_after" => 30).unknown_keys, "a known key, so doctor never flags it"
      # YAML's .inf / .nan are Floats that pass positive?-style guards, then raise in to_i
      # (every ⇅ would silently vanish); a fractional minute is still a real threshold
      assert_equal 7200, cfg("remote_link_stale_after" => Float::INFINITY).remote_link_stale_after
      assert_equal 7200, cfg("remote_link_stale_after" => Float::NAN).remote_link_stale_after
      assert_equal 30, cfg("remote_link_stale_after" => 0.5).remote_link_stale_after
    end

    # Value: protects=a finite but huge value (1e308 overflows to Infinity at * 60) falls back
    # instead of raising — the raise lands in warm_fingerprint and switches prewarm off for every
    # hidden pane — and a sub-second value floors at 1s instead of greying every idle link at
    # once; fails_when=the guard checks the minutes, not the seconds; why_new=ship adversarial
    # review (reproduced FloatDomainError); seam=none; no_claim=none beyond protects
    def test_remote_link_stale_after_judges_the_seconds_not_the_minutes
      assert_equal 7200, cfg("remote_link_stale_after" => 1e308).remote_link_stale_after
      assert_equal 1, cfg("remote_link_stale_after" => 0.001).remote_link_stale_after
    end

    def test_home_tank_on_by_default_off_only_when_false
      assert cfg({}).home_tank?
      assert cfg("home_tank" => true).home_tank?
      assert cfg("home_tank" => "off").home_tank?, "a non-boolean is treated as true (doctor warns)"
      refute cfg("home_tank" => false).home_tank?
      assert_empty cfg("home_tank" => false).unknown_keys
    end

    def test_sidebar_mouse_on_by_default_off_only_when_false
      assert cfg({}).sidebar_mouse?
      assert cfg("sidebar_mouse" => true).sidebar_mouse?
      refute cfg("sidebar_mouse" => false).sidebar_mouse?
      assert_empty cfg("sidebar_mouse" => false).unknown_keys
    end

    def test_prewarm_on_by_default_off_only_when_false
      assert cfg({}).prewarm?
      assert cfg("prewarm" => true).prewarm?
      refute cfg("prewarm" => false).prewarm?
    end

    def test_diff_counts_on_by_default_off_only_when_false
      assert cfg({}).diff_counts?
      assert cfg("diff_counts" => true).diff_counts?
      refute cfg("diff_counts" => false).diff_counts?
    end

    def test_update_check_on_by_default_off_only_when_false
      assert cfg({}).update_check?
      assert cfg("update_check" => true).update_check?
      refute cfg("update_check" => false).update_check?
      assert cfg("update_check" => "no").update_check?, "only a real false turns it off, like diff_counts"
      assert_empty cfg("update_check" => false).unknown_keys, "doctor knows the key"
    end

    def test_count_indicator_on_by_default_off_only_when_false
      assert cfg({}).count_indicator?
      assert cfg("count_indicator" => true).count_indicator?
      refute cfg("count_indicator" => false).count_indicator?
      assert_empty cfg("count_indicator" => false).unknown_keys, "doctor knows the key"
    end

    def test_session_command_global_is_nil_unless_set
      assert_nil cfg({}).session_command
      assert_nil cfg("session_command" => "").session_command
      assert_equal "claude", cfg("session_command" => "claude").session_command
    end

    def test_session_command_for_uses_global_default
      c = cfg("session_command" => "claude", "projects" => [{ "name" => "app", "path" => "/p" }])
      assert_equal "claude", c.session_command_for("app")
    end

    def test_session_command_for_honors_per_project_override
      c = cfg("session_command" => "claude",
              "projects" => [{ "name" => "app", "path" => "/p", "session_command" => "codex" }])
      assert_equal "codex", c.session_command_for("app")
    end

    def test_session_command_for_empty_override_falls_back_to_global
      c = cfg("session_command" => "claude",
              "projects" => [{ "name" => "app", "path" => "/p", "session_command" => "" }])
      assert_equal "claude", c.session_command_for("app")
    end

    def test_session_command_for_unknown_project_uses_global
      assert_equal "claude", cfg("session_command" => "claude", "projects" => []).session_command_for("nope")
    end

    def test_session_command_for_nil_when_no_global_and_no_override
      c = cfg("projects" => [{ "name" => "app", "path" => "/p" }])
      assert_nil c.session_command_for("app")
    end

    # --- worktree_creation_command (#83) ------------------------------------
    #
    # The setup script run ONCE in a new worktree, before the agent. Two things
    # make it more than a second session_command: the value is normalized (a list
    # of steps, or a whole multi-line script, which must survive VERBATIM because
    # the caller hands it to `sh -ec`), and the per-project override is THREE-state
    # (absent ⇒ inherit, value ⇒ override, false ⇒ off) so a project can opt out of
    # a global setup.

    def test_worktree_creation_command_global_is_nil_unless_set
      assert_nil cfg({}).worktree_creation_command
      assert_nil cfg("worktree_creation_command" => "").worktree_creation_command
      assert_nil cfg("worktree_creation_command" => "   ").worktree_creation_command
      assert_equal "bundle install", cfg("worktree_creation_command" => "bundle install").worktree_creation_command
    end

    # A list is a list of STEPS, joined for `sh -ec` (which runs them under set -e).
    def test_worktree_creation_command_accepts_a_list_of_steps
      c = cfg("worktree_creation_command" => ["cp ../.env .", "bundle install"])
      assert_equal "cp ../.env .\nbundle install", c.worktree_creation_command
      assert_nil cfg("worktree_creation_command" => []).worktree_creation_command
    end

    # The load-bearing one: a multi-line script must NOT be split and re-joined
    # with `&&` (that turns an if-block into "if …; then && cp x . && fi" — syntax
    # garbage — and lets a trailing `# comment` swallow the agent launch appended
    # after it). It rides through to `sh -ec` exactly as written.
    def test_worktree_creation_command_preserves_a_multiline_script_verbatim
      script = "if [ -f ../.env ]; then\n  cp ../.env .\nfi"
      assert_equal script, cfg("worktree_creation_command" => script).worktree_creation_command

      commented = "cp ../.env . # bring the env over"
      assert_equal commented, cfg("worktree_creation_command" => commented).worktree_creation_command
    end

    # `false` is this config's disable idiom (`sounds: false`). It must resolve to
    # "no setup" — NOT to the shell builtin `false`, which exits 1 and (under the
    # && that gates the agent) would stop the agent starting, forever.
    def test_worktree_creation_command_non_string_values_mean_no_setup
      assert_nil cfg("worktree_creation_command" => false).worktree_creation_command
      assert_nil cfg("worktree_creation_command" => true).worktree_creation_command
      assert_nil cfg("worktree_creation_command" => 42).worktree_creation_command
    end

    # A list with a junk entry is rejected WHOLESALE: running half a setup script
    # is worse than running none of it.
    def test_worktree_creation_command_rejects_a_mixed_list_entirely
      c = cfg("worktree_creation_command" => ["prepare", false, "install"])
      assert_nil c.worktree_creation_command, "a partial setup is worse than no setup"
      assert_nil cfg("worktree_creation_command" => ["", "   "]).worktree_creation_command,
                 "an all-blank list is nothing to run"
    end

    # Value: protects=which setup values the launcher refuses (fails the build) vs treats as off; fails_when=setup_invalid? flags an off value (every create fails) or misses junk (agent starts unset-up); why_new=setup_script maps both to nil, so nothing told them apart; seam=none; no_claim=the launch path itself (creator_dispatch_test)
    def test_setup_invalid_flags_junk_but_not_off
      { nil => false, false => false, "" => false, "make" => false, %w[a b] => false, [] => false,
        true => true, 42 => true, ["a", { "b" => "c" }] => true, { "a" => 1 } => true }.each do |value, invalid|
        data = value.nil? ? {} : { "worktree_creation_command" => value }
        assert_equal invalid, cfg(data.merge("projects" => [{ "name" => "app", "path" => "/p" }])).setup_invalid?("app"),
                     "global #{value.inspect}"
      end
      off = cfg("worktree_creation_command" => 42, "projects" => [{ "name" => "app", "path" => "/p", "worktree_creation_command" => false }])
      refute off.setup_invalid?("app"), "a project's own `false` overrides a junk global"
      junk = cfg("worktree_creation_command" => "make", "projects" => [{ "name" => "app", "path" => "/p", "worktree_creation_command" => ["x", 1] }])
      assert junk.setup_invalid?("app"), "a project's junk is judged on its own"
    end

    # Junk at the PROJECT level must resolve to OFF, not fall back to the global — the
    # same fail-safe as `false`, on the three-state path.
    def test_worktree_creation_command_for_junk_override_is_off_not_inherited
      c = cfg("worktree_creation_command" => "bundle install",
              "projects" => [{ "name" => "app", "path" => "/p",
                               "worktree_creation_command" => ["prepare", 42] }])
      assert_nil c.worktree_creation_command_for("app"), "junk means OFF, never the global"
    end

    def test_worktree_creation_command_for_uses_global_default
      c = cfg("worktree_creation_command" => "bundle install",
              "projects" => [{ "name" => "app", "path" => "/p" }])
      assert_equal "bundle install", c.worktree_creation_command_for("app")
    end

    def test_worktree_creation_command_for_honors_per_project_override
      c = cfg("worktree_creation_command" => "bundle install",
              "projects" => [{ "name" => "app", "path" => "/p",
                               "worktree_creation_command" => ["cp ../.env .", "yarn"] }])
      assert_equal "cp ../.env .\nyarn", c.worktree_creation_command_for("app")
    end

    # The three-state gate, and the reason this key does NOT ride the `projects`
    # map like session_command: that map resolves `value || global`, so it can't
    # tell "no key" from "explicitly off" — an opted-out project would silently
    # inherit the global setup and run it anyway.
    def test_worktree_creation_command_for_false_disables_and_does_not_inherit
      c = cfg("worktree_creation_command" => "bundle install",
              "projects" => [{ "name" => "app", "path" => "/p", "worktree_creation_command" => false }])
      assert_nil c.worktree_creation_command_for("app"), "false means OFF, not 'inherit the global'"

      empty = cfg("worktree_creation_command" => "bundle install",
                  "projects" => [{ "name" => "app", "path" => "/p", "worktree_creation_command" => "" }])
      assert_nil empty.worktree_creation_command_for("app"), "an explicit empty value means OFF too"
    end

    # A bare `worktree_creation_command:` with no value parses to a PRESENT key holding
    # nil — which must read as OFF, not as "absent, so inherit". This is exactly why the
    # resolver can't ride `project_key` (which collapses a nil value into the same nil it
    # returns for a missing key); a DRY cleanup that did would silently run the global here.
    def test_worktree_creation_command_for_a_bare_key_means_off_not_inherit
      c = cfg("worktree_creation_command" => "bundle install",
              "projects" => [{ "name" => "app", "path" => "/p", "worktree_creation_command" => nil }])
      assert_nil c.worktree_creation_command_for("app"), "a valueless key is OFF, not 'inherit the global'"
    end

    def test_worktree_creation_command_for_unknown_project_uses_global
      c = cfg("worktree_creation_command" => "bundle install", "projects" => [])
      assert_equal "bundle install", c.worktree_creation_command_for("nope")
    end

    def test_worktree_creation_command_for_nil_when_no_global_and_no_override
      c = cfg("projects" => [{ "name" => "app", "path" => "/p" }])
      assert_nil c.worktree_creation_command_for("app")
    end

    # Without this the key is a stray top-level key and `doctor` flags it.
    def test_worktree_creation_command_is_a_known_key
      c = cfg("worktree_creation_command" => "bundle install", "projects" => [])
      assert_empty c.unknown_keys
    end

    def test_projects_resolves_paths_and_base_ref
      c = cfg("base" => "origin/trunk",
              "projects" => [{ "name" => "a", "path" => "~/x" },
                             { "name" => "b", "path" => "/y", "base" => "main" }])
      a, b = c.projects
      assert_equal File.expand_path("~/x"), a["path"]
      assert_equal "origin/trunk", a["base_ref"] # inherits global base
      assert_equal "main", b["base_ref"]         # per-project base
    end

    def test_projects_skips_entries_missing_name_or_path
      c = cfg("projects" => [{ "name" => "ok", "path" => "/p" }, { "name" => "noPath" }, { "path" => "/noName" }])
      assert_equal ["ok"], c.projects.map { |p| p["name"] }
    end

    # --- sounds: global + per-project resolution (mirrors session_command) -----

    def test_sound_for_defaults_to_built_ins_and_on
      c = cfg({})
      assert c.sounds_enabled?
      assert_equal "train", c.sound_for(nil, :done)
      assert_equal "chime", c.sound_for(nil, :waiting)
      assert_equal "alert", c.sound_for(nil, :alert), "the declared-notify state has its own distinct default"
      assert_equal "failed", c.sound_for(nil, :failed), "a ✘ dispatch has its own soft default, not the alert"
    end

    def test_sounds_global_mute_via_enabled_false
      c = cfg("sounds" => { "enabled" => false })
      refute c.sounds_enabled?
      assert_nil c.sound_for(nil, :done)
    end

    def test_sounds_global_mute_via_bare_false
      c = cfg("sounds" => false)
      refute c.sounds_enabled?
      assert_nil c.sound_for(nil, :waiting)
    end

    def test_sound_for_global_override
      c = cfg("sounds" => { "done" => "/horn.wav" })
      assert_equal "/horn.wav", c.sound_for(nil, :done)
      assert_equal "chime", c.sound_for(nil, :waiting) # untouched key falls to default
    end

    def test_sound_for_blank_override_inherits_never_mutes
      # Per-state keys are override-or-inherit only; muting is enabled:false.
      c = cfg("sounds" => { "done" => "" })
      assert_equal "train", c.sound_for(nil, :done)
    end

    def test_sound_for_per_project_override
      c = cfg("sounds" => { "done" => "Glass" },
              "projects" => [{ "name" => "app", "path" => "/p", "sounds" => { "done" => "Hero" } }])
      assert_equal "Hero", c.sound_for("app", :done)     # per-project wins
      assert_equal "chime", c.sound_for("app", :waiting) # inherits global (here: default)
      assert_equal "Glass", c.sound_for(nil, :done)      # global, no project
    end

    def test_sounds_per_project_mute
      c = cfg("projects" => [{ "name" => "app", "path" => "/p", "sounds" => { "enabled" => false } }])
      refute c.sounds_enabled?("app")
      assert_nil c.sound_for("app", :done)
      assert c.sounds_enabled? # global still on
      assert_equal "train", c.sound_for(nil, :done)
    end

    def test_sounds_per_project_enable_overrides_global_mute
      c = cfg("sounds" => { "enabled" => false },
              "projects" => [{ "name" => "app", "path" => "/p", "sounds" => { "enabled" => true } }])
      assert c.sounds_enabled?("app")
      assert_equal "train", c.sound_for("app", :done)
      refute c.sounds_enabled?(nil) # global still muted
    end

    # --- tmux_keys: configurable toggle/home keys (issue #15) ------------------

    def test_tmux_key_defaults_when_unset
      assert_equal "s", cfg({}).tmux_key("toggle")
      assert_nil cfg({}).tmux_key("home"), "home is unbound by default"
    end

    def test_tmux_key_uses_configured_values
      c = cfg("tmux_keys" => { "toggle" => "b", "home" => "H" })
      assert_equal "b", c.tmux_key("toggle")
      assert_equal "H", c.tmux_key("home")
    end

    def test_tmux_key_trims_and_accepts_modifier_and_named_keys
      assert_equal "C-Space", cfg("tmux_keys" => { "toggle" => "C-Space" }).tmux_key("toggle")
      assert_equal "F1", cfg("tmux_keys" => { "toggle" => " F1 " }).tmux_key("toggle"), "trims whitespace"
    end

    def test_tmux_key_falls_back_on_empty_or_whitespace
      assert_equal "s", cfg("tmux_keys" => { "toggle" => "" }).tmux_key("toggle")
      assert_equal "s", cfg("tmux_keys" => { "toggle" => "   " }).tmux_key("toggle")
    end

    def test_tmux_key_falls_back_on_invalid_token
      assert_equal "s", cfg("tmux_keys" => { "toggle" => "a b" }).tmux_key("toggle"), "internal space rejected"
      assert_equal "s", cfg("tmux_keys" => { "toggle" => "x\"y" }).tmux_key("toggle"), "quote rejected"
      assert_nil cfg("tmux_keys" => { "home" => "a b" }).tmux_key("home"), "invalid home -> unbound"
    end

    def test_tmux_key_rejects_non_string_yaml_types
      # YAML can hand us ints/bools/arrays/hashes; only strings are valid keys.
      assert_equal "s", cfg("tmux_keys" => { "toggle" => 1 }).tmux_key("toggle")
      assert_equal "s", cfg("tmux_keys" => { "toggle" => true }).tmux_key("toggle")
      assert_equal "s", cfg("tmux_keys" => { "toggle" => %w[a b] }).tmux_key("toggle")
    end

    def test_tmux_key_falls_back_when_tmux_keys_not_a_hash
      assert_equal "s", cfg("tmux_keys" => "nonsense").tmux_key("toggle")
      assert_nil cfg("tmux_keys" => "nonsense").tmux_key("home")
    end

    def test_tmux_key_drops_home_colliding_with_toggle
      c = cfg("tmux_keys" => { "toggle" => "b", "home" => "b" })
      assert_equal "b", c.tmux_key("toggle")
      assert_nil c.tmux_key("home"), "one key can't carry two actions; toggle wins"
    end

    def test_tmux_key_drops_home_colliding_with_default_toggle
      # home == the *default* toggle (s) should still collide.
      c = cfg("tmux_keys" => { "home" => "s" })
      assert_equal "s", c.tmux_key("toggle")
      assert_nil c.tmux_key("home")
    end

    def test_raw_tmux_key_returns_unvalidated_value
      c = cfg("tmux_keys" => { "toggle" => "a b" })
      assert_equal "a b", c.raw_tmux_key("toggle"), "raw value for doctor to show"
      assert_nil cfg({}).raw_tmux_key("toggle")
    end

    def test_valid_tmux_key_predicate
      c = cfg({})
      assert c.valid_tmux_key?("s")
      assert c.valid_tmux_key?("C-x")
      assert c.valid_tmux_key?("NPage")
      refute c.valid_tmux_key?(""), "empty"
      refute c.valid_tmux_key?("a b"), "whitespace"
      refute c.valid_tmux_key?("a'b"), "single quote"
      refute c.valid_tmux_key?(1), "non-string"
      refute c.valid_tmux_key?(nil), "nil"
    end

    # --- sidebar_keys: configurable in-sidebar keys (issue #108) ---------------

    def test_raw_sidebar_key_returns_unvalidated_value
      c = cfg("sidebar_keys" => { "new_workspace" => "c", "rename" => "foo" })
      assert_equal "c", c.raw_sidebar_key("new_workspace")
      assert_equal "foo", c.raw_sidebar_key("rename"), "raw (even invalid) value for doctor to show"
      assert_nil c.raw_sidebar_key("delete"), "unset action -> nil"
      assert_nil cfg({}).raw_sidebar_key("delete"), "no sidebar_keys block -> nil"
    end

    def test_raw_sidebar_key_accepts_symbol_or_string_action
      c = cfg("sidebar_keys" => { "quit" => "x" })
      assert_equal "x", c.raw_sidebar_key(:quit), "Keymap passes symbols; Config normalizes"
      assert_equal "x", c.raw_sidebar_key("quit")
    end

    def test_raw_sidebar_key_when_block_not_a_hash
      assert_nil cfg("sidebar_keys" => "nonsense").raw_sidebar_key("quit")
    end

    def test_valid_sidebar_key_predicate
      c = cfg({})
      assert c.valid_sidebar_key?("j"), "single printable ASCII char"
      assert c.valid_sidebar_key?("/")
      assert c.valid_sidebar_key?("?")
      assert c.valid_sidebar_key?(" "), "space is a printable single byte"
      refute c.valid_sidebar_key?("jk"), "more than one char (a named key) is rejected"
      refute c.valid_sidebar_key?(""), "empty"
      refute c.valid_sidebar_key?("\t"), "control char (non-printable)"
      refute c.valid_sidebar_key?("\e"), "Esc is reserved structurally"
      refute c.valid_sidebar_key?("é"), "multi-byte char is rejected"
      refute c.valid_sidebar_key?(1), "non-string"
      refute c.valid_sidebar_key?(nil), "nil"
    end

    # --- unknown_keys: the misindent backstop (doctor reads this) ----------------

    def test_unknown_keys_empty_for_a_default_config
      assert_empty cfg("worktree_root" => "/x", "projects" => []).unknown_keys
    end

    def test_unknown_keys_empty_for_the_scaffold
      assert_empty cfg(YAML.safe_load(Config::SCAFFOLD_TEMPLATE)).unknown_keys,
                   "every key the scaffold activates must be recognized"
    end

    def test_unknown_keys_flags_a_misindented_nested_key
      # The exact trap: a sidebar action uncommented to the top level instead of
      # nested under sidebar_keys: — parses fine, silently does nothing.
      c = cfg("worktree_root" => "/x", "new_workspace" => "w", "help" => "h")
      assert_equal %w[new_workspace help], c.unknown_keys
    end

    def test_unknown_keys_ignores_every_recognized_top_level_key
      data = Config::KNOWN_KEYS.to_h { |k| [k, nil] }
      assert_empty cfg(data).unknown_keys
    end

    def test_unknown_keys_degrades_on_a_non_hash_top_level
      File.write(Config.path, "- just\n- a list\n")
      assert_empty Config.new.unknown_keys, "a malformed non-map config yields [], never raises"
    end

    # --- malformed config degrades instead of crashing (decision #5) -----------

    def test_malformed_config_degrades_to_empty_with_load_error
      File.write(Config.path, "}{ definitely not yaml")
      c = Config.new
      assert c.load_error, "records why it failed to parse"
      assert_equal "s", c.tmux_key("toggle"), "still resolves defaults"
      assert_equal [], c.projects, "every consumer degrades, none crash"
    end

    def test_valid_config_has_no_load_error
      assert_nil cfg("worktree_root" => "/x").load_error
    end
  end
end
