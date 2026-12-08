# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "open3"

module Switchboard
  # Only the installed binary replaces shared wiring: the global codex block (its commands
  # call back into whichever binary wrote it) and the reporter every hooked worktree runs.
  # Any other binary (a dogfood checkout, a sandbox sidebar) may only add what's missing,
  # and says what it left alone. CODEX_HOME, XDG and PATH are all sandboxed.
  class SharedWiringTest < SandboxTest
    HOMEBREW = "/opt/homebrew/bin/switchboard"
    OLD_REPORTER = "#!/bin/sh\n# the installed release's reporter\n"

    def setup
      super
      ENV["CODEX_HOME"] = path("codexhome")
      FileUtils.mkdir_p(ENV["CODEX_HOME"])
      @checkout = path("checkout", "bin", "switchboard")
    end

    def quietly
      out, orig = StringIO.new, $stdout
      $stdout = out
      result = yield
      [result, out.string]
    ensure
      $stdout = orig
    end

    def as(owner, &blk)
      stub_method(Installer, :ownership, -> { owner }, &blk)
    end

    # A block the installed binary wrote, and an older reporter beside it.
    def installed_wiring!
      ENV["SWITCHBOARD_BIN"] = HOMEBREW
      as(:self) { CodexHook.install_global }
      File.write(HookFile.script_path, OLD_REPORTER)
      File.chmod(0o755, HookFile.script_path)
      ENV["SWITCHBOARD_BIN"] = @checkout
      File.read(CodexHook.config_path)
    end

    def run_cli(*argv)
      code = 0
      _, out = quietly do
        CLI.run(argv)
      rescue SystemExit => e
        code = e.status
      end
      [code, out]
    end

    # --- enable-hooks --------------------------------------------------------

    # Value: protects=a checkout's enable-hooks adds a missing reporter so its worktree's dots
    # work; fails_when=add-only also skips a missing file; why_new=new add/replace split; seam=ownership
    def test_enable_hooks_from_a_checkout_writes_a_missing_reporter
      ENV["SWITCHBOARD_BIN"] = @checkout
      repo = temp_git_repo
      out = as(:other) { Dir.chdir(repo) { quietly { CLI.enable_hooks } } }.last
      assert HookFile.script_current?
      assert_includes out, "reporter: #{HookFile.script_path} — created from #{@checkout}"
    end

    # Value: protects=the incident's message names both binaries; fails_when=the line drops
    # either path; why_new=DX amendment; seam=path_switchboard stub
    def test_left_alone_names_the_running_and_installed_binaries
      before = installed_wiring!
      repo = temp_git_repo
      out = stub_method(Installer, :path_switchboard, -> { HOMEBREW }) do
        as(:other) { Dir.chdir(repo) { quietly { CLI.enable_hooks } } }.last
      end
      assert_equal before, File.read(CodexHook.config_path)
      assert_includes out, "left alone: this is #{@checkout}; the installed switchboard is #{HOMEBREW}"
      assert_includes out, "kept (another release's"
      assert_equal OLD_REPORTER, File.read(HookFile.script_path)
    end

    # Value: protects=a checkout never fails the worktree it wired over a block it didn't touch,
    # and names the install to run; fails_when=the codex line sets the exit code; why_new=d1; seam=ownership
    def test_enable_hooks_from_a_checkout_notes_an_unsafe_block
      installed_wiring!
      File.write(CodexHook.config_path, File.read(CodexHook.config_path).sub("[hooks]", "[hooks]\nmine = 1"))
      repo = temp_git_repo
      code, out = stub_method(Installer, :path_switchboard, -> { HOMEBREW }) do
        as(:other) { Dir.chdir(repo) { run_cli("enable-hooks") } }
      end
      assert_equal 0, code
      assert_includes out, "#{HOMEBREW} install"
    end

    # Value: protects=scripts and agents see a failure when nothing was wired; fails_when=the
    # warn's nil reads as success again; why_new=exit 0 today; seam=none
    def test_enable_hooks_outside_a_worktree_exits_1
      FileUtils.mkdir_p(path("plain"))
      code = nil
      _, err = capture_io { code, = Dir.chdir(path("plain")) { run_cli("enable-hooks") } }
      assert_equal 1, code
      assert_includes err, path("plain")
    end

    # Value: protects=an unreadable config isn't reported as "not enabled" (wrong recovery);
    # fails_when=the readable check is dropped or catches a missing file; why_new=DX; seam=none
    def test_enable_hooks_reports_an_unreadable_codex_config
      repo = temp_git_repo
      out = as(:other) { Dir.chdir(repo) { quietly { CLI.enable_hooks } } }.last
      assert_includes out, "codex:  not enabled", "no file is plain not-enabled"
      skip "root reads anything" if Process.uid.zero?
      File.write(CodexHook.config_path, "x = 1\n")
      File.chmod(0o000, CodexHook.config_path)
      out = as(:other) { Dir.chdir(repo) { quietly { CLI.enable_hooks } } }.last
      assert_includes out, "couldn't read #{CodexHook.config_path}"
    ensure
      File.chmod(0o600, CodexHook.config_path) if File.exist?(CodexHook.config_path)
    end

    # Value: protects=the installed binary still self-heals both pieces of shared wiring;
    # fails_when=the gate also blocks :self; why_new=only negative cases otherwise; seam=ownership
    def test_installed_binary_self_heals_a_stale_reporter_and_block
      installed_wiring! # block names HOMEBREW, reporter is old
      ENV["SWITCHBOARD_BIN"] = "/opt/homebrew/Cellar/switchboard/9/bin/switchboard"
      repo = temp_git_repo
      as(:self) { Dir.chdir(repo) { quietly { CLI.enable_hooks } } }
      assert HookFile.script_current?
      assert_equal :current, CodexHook.block_state
    end

    # Value: protects=the real codex config never names a sandbox's temporary reporter;
    # fails_when=the sandbox gate is dropped; why_new=Eng (Codex); seam=SWITCHBOARD_SANDBOX
    def test_sandbox_never_writes_the_global_codex_block
      before = installed_wiring!
      ENV["SWITCHBOARD_SANDBOX"] = "1"
      repo = temp_git_repo
      out = as(:self) { Dir.chdir(repo) { quietly { CLI.enable_hooks } } }.last
      assert_includes out, "not touched inside the sandbox"
      as(:self) { stub_method(Installer, :codex_present?, -> { true }) { quietly { Installer.step_codex_hooks(nil, :self) } } }
      assert_equal before, File.read(CodexHook.config_path)
    end

    # Value: protects=sidebar `n` from a checkout never swaps the shared reporter;
    # fails_when=Creator.enable_hooks stops passing shared:; why_new=root cause path 2; seam=installed_bin?
    def test_creator_enable_hooks_from_a_checkout_keeps_an_existing_reporter
      installed_wiring!
      stub_method(Installer, :installed_bin?, -> { false }) { Creator.enable_hooks(temp_git_repo) }
      assert_equal OLD_REPORTER, File.read(HookFile.script_path)
    end

    # --- install -------------------------------------------------------------

    def with_codex(&blk) = stub_method(Installer, :codex_present?, -> { true }, &blk)

    # Value: protects=a checkout's install leaves the installed block alone; fails_when=the
    # re-ensure branch isn't gated; why_new=user decision (gate install too); seam=ownership
    def test_install_from_a_checkout_leaves_an_existing_codex_block_alone
      before = installed_wiring!
      ok, out = with_codex { quietly { Installer.step_codex_hooks(nil, :other) } }
      assert_nil ok
      assert_equal before, File.read(CodexHook.config_path)
      assert_includes out, "left alone"
    end

    # Value: protects=a fresh clone (nothing on PATH) can still opt in, without replacing a
    # reporter Claude's hooks already run; fails_when=:none is refused or replaces; why_new=Eng; seam=ownership
    def test_first_codex_opt_in_from_a_checkout_keeps_an_existing_reporter
      ENV["SWITCHBOARD_BIN"] = @checkout
      FileUtils.mkdir_p(File.dirname(HookFile.script_path))
      File.write(HookFile.script_path, OLD_REPORTER)
      File.chmod(0o755, HookFile.script_path)
      ok, = with_codex { quietly { Installer.step_codex_hooks(true, :none) } }
      assert ok
      assert CodexHook.installed?
      assert_equal OLD_REPORTER, File.read(HookFile.script_path)
    end

    # Value: protects=a non-owner never reaches the re-ensure when a block appears mid-step;
    # fails_when=step_codex_hooks reads installed? twice again; why_new=review (Codex); seam=ownership
    def test_a_block_appearing_mid_step_never_hands_a_non_owner_the_re_ensure
      reads = [false, true] # absent on the first read, present from then on
      rewrote = false
      stub_method(CodexHook, :installed?, -> { reads.size > 1 ? reads.shift : reads.first }) do
        stub_method(CodexHook, :install_global, ->(**) { rewrote = true }) do
          with_codex { quietly { Installer.step_codex_hooks(true, :other) } }
        end
      end
      refute rewrote, "a non-owner must not rewrite the block"
    end

    # Value: protects=a checkout can't point a first block at itself while another install
    # owns the command (uc1); fails_when=:other takes the consent path; why_new=uc1; seam=ownership
    def test_first_codex_opt_in_from_a_checkout_refuses_when_another_install_owns_the_command
      ENV["SWITCHBOARD_BIN"] = @checkout
      ok, out = stub_method(Installer, :path_switchboard, -> { HOMEBREW }) do
        with_codex { quietly { Installer.step_codex_hooks(true, :other) } }
      end
      assert_equal false, ok
      refute CodexHook.installed?
      assert_includes out, "#{HOMEBREW} install --codex-hooks"
    end

    # Value: protects=repairing a block whose commands changed tells the user to re-trust
    # them in codex; fails_when=install drops upgrade's note; why_new=DX (Codex); seam=ownership
    def test_install_repair_of_a_stale_block_asks_for_hooks_retrust
      installed_wiring! # block names HOMEBREW; this process is @checkout, now treated as the owner
      _, out = with_codex { quietly { Installer.step_codex_hooks(nil, :self) } }
      assert_includes out, "re-ensured"
      assert_includes out, "run `/hooks` in codex once to trust them again"
    end

    # Value: protects=no block is written that calls a reporter that isn't there;
    # fails_when=install_global ignores the reporter outcome; why_new=Eng; seam=none
    def test_codex_install_fails_when_the_reporter_cant_be_written
      FileUtils.mkdir_p(HookFile.script_path) # a directory where the script goes
      ok, out = with_codex { quietly { Installer.step_codex_hooks(true, :self) } }
      assert_equal false, ok
      refute CodexHook.installed?
      assert_includes out, "isn't a usable file"
    end

    # Value: protects=a checkout's install can't make itself the owner mid-run and then rewrite
    # the reporter or a hooked worktree; fails_when=ownership is read after step_symlink;
    # why_new=both Eng reviewers; seam=none (real PATH, real installed_bin?)
    def test_install_from_a_checkout_cannot_make_itself_the_owner
      brew = path("brew")
      FileUtils.mkdir_p(brew)
      File.write(File.join(brew, "switchboard"), "#!/bin/sh\n")
      File.chmod(0o755, File.join(brew, "switchboard"))
      ENV["PATH"] = "#{path('bin')}:#{brew}:#{ENV['PATH']}" # ~/.local/bin (empty) ahead of Homebrew
      ENV["SWITCHBOARD_BIN"] = Installer.bin_path
      assert_equal :other, Installer.ownership

      repo = temp_git_repo("app")
      File.write(Config.path, YAML.dump("projects" => [{ "name" => "app", "path" => repo }]))
      ENV["SWITCHBOARD_BIN"] = File.join(brew, "switchboard")
      ClaudeHook.enable(repo)
      settings = File.read(ClaudeHook.settings_path(repo))
      File.write(HookFile.script_path, OLD_REPORTER)
      ENV["SWITCHBOARD_BIN"] = Installer.bin_path

      stub_method(Installer, :codex_present?, -> { false }) { quietly { Installer.install(no_tmux: true) } }
      assert_equal :self, Installer.ownership, "install linked itself onto PATH"
      assert_equal OLD_REPORTER, File.read(HookFile.script_path)
      assert_equal settings, File.read(ClaudeHook.settings_path(repo))
    end

    # --- the writers -----------------------------------------------------------

    # Value: protects=install_global's precondition holds on the snapshot it rewrites;
    # fails_when=mode is ignored; why_new=Eng (opt-out race); seam=none
    def test_install_global_modes_refuse_a_changed_snapshot
      assert_equal :conflict, CodexHook.install_global(mode: :refresh), "no block: an uninstall isn't undone"
      refute CodexHook.installed?
      CodexHook.install_global(mode: :create)
      assert CodexHook.installed?
      assert_equal :conflict, CodexHook.install_global(mode: :create), "a block appeared: create doesn't replace it"
    end

    # Value: protects=a symlinked reporter path is never chmodded or written through;
    # fails_when=ensure_script follows links; why_new=Eng (Codex); seam=none
    def test_reporter_symlink_is_never_chmodded
      target = path("private")
      File.write(target, "secret")
      File.chmod(0o600, target)
      FileUtils.mkdir_p(File.dirname(HookFile.script_path))
      File.symlink(target, HookFile.script_path)
      assert_equal :failed, HookFile.ensure_script(replace_reporter: true)
      assert_equal 0o600, File.stat(target).mode & 0o777
      assert_equal "secret", File.read(target)
    end

    # Value: protects=add-only still restores a lost exec bit (else every hook exits 126) and
    # never rewrites another release's bytes; fails_when=the chmod moves under replace_reporter,
    # or add-only rewrites a stale file; why_new=only :failed was asserted; seam=none
    def test_add_only_reporter_outcomes
      FileUtils.mkdir_p(File.dirname(HookFile.script_path))
      assert_equal :created, HookFile.ensure_script
      assert_equal :kept, HookFile.ensure_script
      File.write(HookFile.script_path, OLD_REPORTER)
      File.chmod(0o644, HookFile.script_path)
      assert_equal :repaired, HookFile.ensure_script
      assert File.executable?(HookFile.script_path)
      assert_equal OLD_REPORTER, File.read(HookFile.script_path)
      assert_equal :replaced, HookFile.ensure_script(replace_reporter: true)
      assert HookFile.script_current?
    end

    # Value: protects=a fresh clone install (ownership :none) still gets the reporter its
    # worktrees will run; fails_when=refresh_wiring gates ensure_script on replace again;
    # why_new=add-only from a non-owner is new; seam=none
    def test_refresh_wiring_from_a_non_owner_adds_a_missing_reporter
      ok, = quietly { Installer.refresh_wiring(replace: false) }
      assert ok
      assert HookFile.script_current?
    end

    # Value: protects=a checkout's enable-hooks doesn't report success over a reporter no hook
    # can run; fails_when=the non-owner branch skips the usable-file check; why_new=only the
    # owner's script_current? check was exercised; seam=ownership
    def test_enable_hooks_from_a_checkout_fails_when_the_reporter_is_unusable
      ENV["SWITCHBOARD_BIN"] = @checkout
      FileUtils.mkdir_p(HookFile.script_path) # a directory where the script goes
      repo = temp_git_repo
      code, out = as(:other) { Dir.chdir(repo) { run_cli("enable-hooks") } }
      assert_equal 1, code
      assert_includes out, Installer.reporter_unwritable
      refute_includes out, "enabled agent-state hooks"
    end

    # Value: protects=install from a non-owner fails (not a quiet note) on a block install itself
    # would refuse, and says to install first when nothing is on PATH; fails_when=leave_codex_alone
    # notes every state, or installed_command loses its fallback; why_new=only the CLI twin was
    # pinned; seam=path_switchboard stub (the dev machine's PATH has one)
    def test_install_from_a_non_owner_fails_on_an_unsafe_block
      installed_wiring!
      File.write(CodexHook.config_path, File.read(CodexHook.config_path).sub("[hooks]", "[hooks]\nmine = 1"))
      before = File.read(CodexHook.config_path)
      ok, out = stub_method(Installer, :path_switchboard, -> {}) do
        with_codex { quietly { Installer.step_codex_hooks(nil, :none) } }
      end
      assert_equal false, ok
      assert_equal before, File.read(CodexHook.config_path)
      assert_includes out, "`switchboard install (install switchboard first)`"
    end

    # Value: protects=an unreadable codex config is named as such by install, not "couldn't
    # write"; fails_when=step_codex_hooks drops its readable check; why_new=only enable-hooks'
    # twin was pinned; seam=none
    def test_install_reports_an_unreadable_codex_config
      skip "root reads anything" if Process.uid.zero?
      File.write(CodexHook.config_path, "x = 1\n")
      File.chmod(0o000, CodexHook.config_path)
      ok, out = with_codex { quietly { Installer.step_codex_hooks(nil, :self) } }
      assert_equal false, ok
      assert_includes out, "couldn't read #{CodexHook.config_path}"
    ensure
      File.chmod(0o600, CodexHook.config_path) if File.exist?(CodexHook.config_path)
    end

    # Value: protects=the cross-version reporter contract (argv state, stdin optional);
    # fails_when=the reporter rejects a state it doesn't know or blocks on stdin; why_new=Eng; seam=none
    def test_reporter_writes_an_unknown_state_verbatim
      HookFile.ensure_script
      wt = path("wt")
      FileUtils.mkdir_p(wt)
      _, status = Open3.capture2(HookFile.script_path, "brand-new-state", stdin_data: '{"x":1}', chdir: wt)
      assert status.success?
      states = Dir[File.join(ENV["SWITCHBOARD_STATE_DIR"], "*")].map { |f| File.read(f).split("\t").first }
      assert_includes states, "brand-new-state"
    end
  end
end
