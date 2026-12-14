# frozen_string_literal: true

require_relative "test_helper"
require "yaml"

module Switchboard
  # LoginItem: the plist it writes, and on/off/status with launchctl faked.
  class LoginItemTest < SandboxTest
    BIN = "/opt/homebrew/bin/switchboard"

    # A Process::Status stand-in.
    Status = Struct.new(:ok) do
      def success? = ok
      def exitstatus = ok ? 0 : 5
    end

    def setup
      super
      File.write(Config.path, YAML.dump("worktree_root" => path("wts"), "projects" => [{ "name" => "proj", "path" => path("proj") }]))
      @calls = []
      @loaded = false
      @disabled = false
      @gui = true
    end

    # launchctl faked: bootstrap loads, bootout unloads, print answers from the state.
    def with_launchctl
      calls = @calls
      state = self
      ok = Status
      stub_method(LoginItem, :launchctl, lambda { |*args|
        calls << args
        case args.first
        when "print-disabled" then [state.disabled_out, "", ok.new(true)]
        when "print" then ["", "", ok.new(args.last.include?("/") && args.last.count("/") > 1 ? state.loaded? : state.gui?)]
        when "bootstrap"
          state.gui? ? state.load! : nil
          ["", state.gui? ? "" : "Bootstrap failed: 125: Domain does not support specified action", ok.new(state.gui?)]
        when "bootout" then state.unload! && ["", "", ok.new(true)]
        end
      }) do
        stub_method(Installer, :homebrew?, -> { true }) do
          stub_method(Installer, :installed_bin?, -> { true }) do
            stub_method(LoginItem, :shell_returns?, ->(*) { true }) do
              # CI runs on Linux: no launchd's platform check, no plutil.
              fields = state.method(:plist_fields)
              stub_method(LoginItem, :macos?, -> { true }) do
                stub_method(LoginItem, :read, -> { File.exist?(LoginItem.plist_path) ? fields.call(File.read(LoginItem.plist_path)) : nil }) { yield }
              end
            end
          end
        end
      end
    end

    def loaded? = @loaded
    def gui? = @gui
    def load! = (@loaded = true)
    def unload!
      @loaded = false
      true
    end
    def disabled_out = @disabled ? %(disabled services = {\n\t"#{LoginItem::LABEL}" => disabled\n}) : "disabled services = {\n}"

    def plist(**opts)
      LoginItem.plist(shell: "/bin/zsh", bin: BIN, env: {}, log: "/s/boot.log", **opts)
    end

    # Value: protects=the item starts boot through the login shell with the origin flag, abandons its process group, runs interactive, reads no stdin (S12, S21, G8, G11); fails_when=any key the live checks rely on is missing; why_new=new; seam=none; no_claim=launchd's reading of it (live check)
    def test_the_plist_runs_boot_through_the_login_shell
      xml = plist(env: { "XDG_STATE_HOME" => "/x/state", "PATH" => "/opt/homebrew/bin:/usr/bin" })
      assert_includes xml, "<string>/bin/zsh</string>\n\t\t<string>-l</string>\n\t\t<string>-c</string>\n\t\t<string>exec /opt/homebrew/bin/switchboard boot --from-login-item</string>"
      %w[RunAtLoad AbandonProcessGroup].each { |k| assert_match(%r{<key>#{k}</key>\n\t<true/>}, xml) }
      assert_includes xml, "<key>ProcessType</key>\n\t<string>Interactive</string>"
      assert_includes xml, "<key>StandardInPath</key>\n\t<string>/dev/null</string>"
      assert_includes xml, "<key>XDG_STATE_HOME</key>\n\t\t<string>/x/state</string>"
      assert_includes xml, "<key>LANG</key>\n\t\t<string>en_US.UTF-8</string>"
      refute_includes xml, "KeepAlive"
    end

    # Value: protects=a bin path with a space, or XML-special characters, survive into a runnable -c line (G12); fails_when=the bin isn't shell-escaped or the XML isn't escaped; why_new=new; seam=none; no_claim=none
    def test_the_bin_is_escaped_for_the_shell_and_the_xml
      xml = plist(bin: "/Users/a b/<x>&/switchboard")
      assert_includes xml, "<string>exec /Users/a\\ b/\\&lt;x\\&gt;\\&amp;/switchboard boot --from-login-item</string>"
    end

    def test_an_unknown_shell_falls_back_to_zsh
      assert_equal "/bin/zsh", LoginItem.shell("/bin/tcsh")
      assert_equal "/bin/zsh", LoginItem.shell("/nonexistent/fish")
      assert_equal "/bin/bash", LoginItem.shell("/bin/bash")
    end

    # Value: protects=the PATH launchd starts tmux with never includes a project's or a temp folder's bin (G7, Codex security); fails_when=the installing PATH is copied whole; why_new=new; seam=a config with a project; no_claim=what .zprofile adds later
    def test_the_login_path_leaves_out_projects_temp_and_relative_entries
      FileUtils.mkdir_p([path("proj", "bin"), path("tools"), path("scratch", "x")])
      assert_includes LoginItem.untrusted_roots(Config.new), File.realpath(path("proj"))
      # The sandbox itself sits in a temp folder, so a stand-in plays the temp root here.
      roots = [File.realpath(path("proj")), File.realpath(path("scratch"))]
      login, dropped = LoginItem.login_path("#{path('proj', 'bin')}:bin::#{path('tools')}:#{path('scratch', 'x')}:/usr/bin", roots)
      assert_equal [path("tools"), "/usr/bin"], login.split(":").first(2)
      assert_includes login.split(":"), "/opt/homebrew/bin"
      assert_equal [path("proj", "bin"), "bin", path("scratch", "x")], dropped
    end

    def test_only_the_variables_switchboard_reads_are_captured
      env = { "XDG_CONFIG_HOME" => "/c", "CODEX_HOME" => "", "GITHUB_TOKEN" => "secret", "HTTPS_PROXY" => "p:1" }
      assert_equal({ "XDG_CONFIG_HOME" => "/c", "HTTPS_PROXY" => "p:1" }, LoginItem.captured_env(env))
    end

    # Value: protects=on writes and loads the item, a re-run with nothing changed does nothing, a change reloads it (S4); fails_when=the comparison or bootout/bootstrap order is wrong; why_new=new; seam=launchctl stubbed; no_claim=real launchd (live check)
    def test_on_loads_it_once_and_reloads_only_a_change
      ENV["SWITCHBOARD_BIN"] = BIN
      with_launchctl do
        code, lines, problems, changed = LoginItem.on(Config.new)
        assert_equal [0, [], true], [code, problems, changed]
        assert(lines.any? { |l| l.start_with?("login item on") }, lines.inspect)
        assert File.exist?(LoginItem.plist_path)
        assert(@calls.include?(["bootstrap", LoginItem.domain, LoginItem.plist_path]))
        @calls.clear
        code, lines, = LoginItem.on(Config.new)
        assert_equal 0, code
        assert_match(/already on/, lines.last)
        refute(@calls.any? { |c| %w[bootstrap bootout].include?(c.first) })
        ENV["XDG_CACHE_HOME"] = path("other-cache") # a captured variable changed
        _, lines, = LoginItem.on(Config.new)
        assert_equal %w[bootout bootstrap], @calls.map(&:first).select { |c| %w[bootstrap bootout].include?(c) }
        refute(lines.any? { |l| l.include?("Local Network access until your next login") })
        ENV["XDG_CACHE_HOME"] = path("third-cache") # an explicit `on` reloads a live hold, and says so
        _, lines, = stub_method(LoginItem, :hold_state, ->(*) { :live }) { LoginItem.on(Config.new) }
        assert(lines.any? { |l| l.include?("reloading it ends the running tmux server's Local Network access") }, lines.inspect)
      end
    end

    def test_with_no_login_session_it_is_written_for_the_next_login
      @gui = false
      with_launchctl do
        code, lines, problems, = LoginItem.on(Config.new)
        assert_equal [0, []], [code, problems]
        assert(lines.any? { |l| l.include?("loads at your next login") }, lines.inspect)
      end
    end

    # Value: protects=an item switched off in Login Items is reported as needing the user, not silently re-enabled (S31); fails_when=disabled reads as not loaded; why_new=new; seam=launchctl stubbed; no_claim=macOS's print-disabled format on every version
    def test_an_item_switched_off_in_login_items_needs_the_user
      with_launchctl do
        LoginItem.on(Config.new)
        @disabled = true
        @loaded = false
        File.write(LoginItem.plist_path, "stale")
        code, _lines, problems, = LoginItem.on(Config.new)
        assert_equal 1, code
        assert_equal ["login-item-disabled"], problems.map(&:token)
        assert_equal :disabled, LoginItem.status
      end
    end

    def test_refusals_change_nothing
      with_launchctl do
        stub_method(LoginItem, :macos?, -> { false }) do
          assert_equal ["login-item-macos-only"], LoginItem.on(Config.new)[2].map(&:token)
        end
        stub_method(Installer, :homebrew?, -> { false }) do
          code, _lines, problems, = LoginItem.on(Config.new)
          assert_equal [1, ["login-item-homebrew-only"]], [code, problems.map(&:token)]
        end
        stub_method(Installer, :installed_bin?, -> { false }) do
          assert_equal ["login-item-not-installed-bin"], LoginItem.on(Config.new)[2].map(&:token)
        end
        refute File.exist?(LoginItem.plist_path)
        assert_empty @calls
      end
    end

    def test_off_removes_the_item_and_its_boot_files_only
      with_launchctl do
        LoginItem.on(Config.new)
        File.write(BootStatus.path, "{}")
        File.write(LoginItem.log_path, "x")
        BootRequest.write # a reload's note the boot never consumed
        _code, lines = LoginItem.off
        assert_match(/login item off/, lines.last)
        refute File.exist?(LoginItem.plist_path)
        refute File.exist?(BootStatus.path)
        refute File.exist?(BootRequest.path)
        refute File.exist?(LoginItem.log_path)
        assert_equal ["already off"], LoginItem.off.last.map { |l| l.delete_prefix("login item: ") }
      end
    end

    def test_the_bin_is_read_back_from_the_installed_plist
      assert_equal BIN, LoginItem.started_bin({ "ProgramArguments" => ["/bin/zsh", "-l", "-c", "exec #{BIN} boot --from-login-item"] })
      assert_equal "/a b/sb", LoginItem.started_bin({ "ProgramArguments" => ["/bin/zsh", "-l", "-c", "exec /a\\ b/sb boot"] })
      assert_nil LoginItem.started_bin(nil)
    end

    # Value: protects=no test reaches the real launchctl (G10); fails_when=the guard is missing; why_new=new; seam=SWITCHBOARD_NO_LAUNCHCTL; no_claim=none
    def test_the_suite_refuses_a_real_launchctl
      assert_raises(RuntimeError) { LoginItem.launchctl("print", "gui/0") }
      assert_equal File.join(Dir.home, "Library", "LaunchAgents", "#{LoginItem::LABEL}.plist"), LoginItem.plist_path
      assert LoginItem.plist_path.start_with?(path("")), "under the sandbox HOME"
    end

    def test_a_big_log_is_rotated_when_the_item_is_written
      with_launchctl do
        FileUtils.mkdir_p(File.dirname(LoginItem.log_path))
        File.write(LoginItem.log_path, "x" * (LoginItem::LOG_ROTATE + 1))
        LoginItem.on(Config.new)
        assert File.exist?("#{LoginItem.log_path}.1")
        refute File.exist?(LoginItem.log_path)
      end
    end

    def test_problem_lines_carry_the_token_and_its_docs_anchor
      problem = LoginItem::Problem.new(token: "login-item-disabled", message: "off", fix: "turn it on", exit: 1)
      assert_equal "[login-item-disabled] off; changed: nothing; fix: turn it on (reference-cli.md#start-at-login-login-item-disabled)",
                   LoginItem.line(problem, "nothing")
    end

    def doctor_out
      capture_io { Doctor.doctor_login_item(Config.new) }.first
    end

    # Value: protects=doctor answers "is it set up, and did the last start at login work" without a re-login (D2, G9); fails_when=the row ignores the item's state or the login item's own result; why_new=new; seam=launchctl stubbed; no_claim=launchd's print format on every macOS
    def test_doctor_shows_the_item_and_the_last_start_at_login
      assert_equal "", doctor_out, "silent with no item"
      ENV["SWITCHBOARD_BIN"] = "/bin/sh" # an executable that exists
      with_launchctl do
        LoginItem.on(Config.new)
        assert_match(/✓ login item: on \(starts switchboard at login\); no start at login yet/, doctor_out)
        BootStatus.write("origin" => "login_item", "outcome" => "failed", "error" => "tmux isn't on PATH", "at" => Time.now.to_i)
        BootStatus.write("origin" => "manual", "outcome" => "started", "at" => Time.now.to_i)
        # A launcher item reruns through launchd: a boot by hand would start tmux outside Switchboard.app.
        assert_match(/✗ login item: on .*failed \(tmux isn't on PATH; retry with `switchboard login-item on`\)/, doctor_out)
        File.write(LoginItem.plist_path, File.read(LoginItem.plist_path).sub("exec /bin/sh", "exec /gone/switchboard"))
        assert_match(%r{✗ login item: starts /gone/switchboard, which is gone}, doctor_out)
        File.write(LoginItem.plist_path, File.read(LoginItem.plist_path).sub("<string>#{LoginItem.shell}</string>", "<string>/gone/zsh</string>"))
        assert_match(%r{✗ login item: starts through /gone/zsh, which is gone}, doctor_out)
      end
    end

    # Value: protects=after a restore, doctor names the monitors that came back but haven't declared their loop (S30, D15); fails_when=it reports success from the launch alone; why_new=new; seam=a .last written by hand, Monitoring markers; no_claim=a real monitor cycle (release acceptance)
    def test_doctor_names_restored_monitors_that_arent_looping
      repo = temp_git_repo
      wt = path("wts", "proj", "mon")
      git(repo, "worktree", "add", "-q", "-b", "mon", wt)
      File.write(Config.path, YAML.dump("worktree_root" => path("wts"), "projects" => [{ "name" => "proj", "path" => repo }]))
      real = File.realpath(wt)
      Restore.write_json(Restore.last_file, { "at" => Time.now.to_i, "results" => [{ "workspace" => real, "code" => "resumed", "monitor" => true }] })
      out, = capture_io { Doctor.doctor_restored_monitors(Config.new) }
      assert_match(%r{restored monitors not looping yet: proj/mon}, out)
      Monitoring.mark(real)
      out, = capture_io { Doctor.doctor_restored_monitors(Config.new) }
      assert_match(/✓ restored monitors: all 1 looping again/, out)
    end

    # Value: protects=an upgrade that moves the binary points the login item at the new one, keeping the shell and the settings captured at install (D17); fails_when=upgrade ignores the item, or rebuilds it from the upgrading shell's env; why_new=new; seam=launchctl and plutil stubbed; no_claim=Homebrew's real paths
    def test_upgrade_repoints_the_item_and_keeps_what_install_captured
      ENV["SWITCHBOARD_BIN"] = "/old/switchboard"
      ENV["XDG_CONFIG_HOME"] = "/captured/config"
      with_launchctl do
        LoginItem.on(Config.new)
        ENV["XDG_CONFIG_HOME"] = "/upgrading/shell"
        ENV["SWITCHBOARD_BIN"] = "/new/switchboard"
        assert LoginItem.stale?
        ok, line = LoginItem.reensure
        assert ok, line
        refute LoginItem.stale?
        xml = File.read(LoginItem.plist_path)
        assert_includes xml, "exec /new/switchboard boot"
        assert_includes xml, "/captured/config"
        refute_includes xml, "/upgrading/shell"
      end
    end

    # Value: protects=--no-launcher writes today's shape and a plain `on` keeps it (the fix lines
    # say "rerun login-item on"), --launcher opts back in, and status names each shape (D4, X1);
    # fails_when=a plain on undoes an MDM user's opt-out; why_new=new; seam=launchctl stubbed;
    # no_claim=launchd
    def test_an_opt_out_survives_a_plain_on
      ENV["SWITCHBOARD_BIN"] = BIN
      with_launchctl do
        LoginItem.on(Config.new, launcher: false)
        refute_includes File.read(LoginItem.plist_path), LoginItem::LAUNCHER_SUFFIX
        assert_includes File.read(LoginItem.plist_path), "<key>#{LoginItem::OPT_OUT_VAR}</key>"
        assert_match(/opted out with --no-launcher/, CLI.login_item_status_line)
        LoginItem.on(Config.new)
        refute_includes File.read(LoginItem.plist_path), LoginItem::LAUNCHER_SUFFIX, "a plain on keeps the opt-out"
        LoginItem.on(Config.new, launcher: true)
        assert_includes File.read(LoginItem.plist_path), LoginItem::LAUNCHER_SUFFIX
        assert_match(/through Switchboard\.app \(Local Network access\)/, CLI.login_item_status_line)
      end
    end

    # Value: protects=a missing app writes today's shape with a [launcher-missing] warning (exit
    # 0), so a later upgrade heals it; fails_when=it refuses, or writes an opt-out marker;
    # why_new=new; seam=launcher path stubbed; no_claim=none beyond protects
    def test_a_missing_app_falls_back_with_a_warning
      with_launchctl do
        stub_method(LoginItem, :launcher_path, ->(*) {}) do
          code, _lines, problems, = LoginItem.on(Config.new)
          assert_equal [0, ["launcher-missing"]], [code, problems.map(&:token)]
          xml = File.read(LoginItem.plist_path)
          refute_includes xml, LoginItem::OPT_OUT_VAR
          refute_includes xml, LoginItem::LAUNCHER_SUFFIX
        end
        assert LoginItem.stale?, "the app is back: the next upgrade heals it"
      end
    end

    # Value: protects=`on` reloads a current item whose last start failed instead of saying
    # "already on" (the spawn-failure fix is `login-item on`); fails_when=registration alone
    # proves readiness; why_new=new; seam=launchctl stubbed; no_claim=none beyond protects
    def test_on_reloads_after_a_failed_start
      ENV["SWITCHBOARD_BIN"] = BIN
      with_launchctl do
        LoginItem.on(Config.new)
        BootStatus.write("origin" => "login_item", "outcome" => "failed", "error" => "x", "at" => 1)
        @calls.clear
        LoginItem.on(Config.new)
        assert(@calls.any? { |c| c.first == "bootstrap" })
      end
    end

    # Value: protects=upgrade moves an old item onto the launcher and says to allow the prompt;
    # a failed reload goes to stderr with its token and fails the upgrade (D: migration);
    # fails_when=the failure prints as an ordinary line, or the note is lost; why_new=new;
    # seam=launchctl stubbed; no_claim=Homebrew's real paths
    def test_upgrade_migrates_and_reports_a_failed_reload
      ENV["SWITCHBOARD_BIN"] = BIN
      with_launchctl do
        LoginItem.on(Config.new, launcher: false)
        File.write(LoginItem.plist_path, File.read(LoginItem.plist_path).sub(%r{\t\t<key>#{LoginItem::OPT_OUT_VAR}</key>\n\t\t<string>off</string>\n}, ""))
        assert LoginItem.refreshable?
        out, = capture_io { assert Upgrade.refresh_login_item }
        assert_match(/allow "Switchboard" if macOS asks now/, out)
        assert_includes File.read(LoginItem.plist_path), LoginItem::LAUNCHER_SUFFIX
        refute LoginItem.refreshable?
        File.write(LoginItem.plist_path, File.read(LoginItem.plist_path).sub("exec #{BIN}", "exec /old/switchboard"))
        @gui = true
        stub_method(LoginItem, :load_now, -> { [1, [], [LoginItem::Problem.new(token: "login-item-load-failed", message: "m", fix: "f", exit: 1)]] }) do
          _out, err = capture_io { refute Upgrade.refresh_login_item }
          assert_match(/\[login-item-load-failed\]/, err)
        end
      end
    end

    # Value: protects=doctor's shape rows: an item whose Switchboard.app is gone is named first
    # (not as a misleading shell row), a launcher whose bytes changed since it was loaded, a
    # pre-feature item, and a missing app each get a ✗ row, and an opted-out item none;
    # fails_when=a shape row is dropped, misworded, shown for an opt-out, or the gone app
    # surfaces as "starts through <shell>"; why_new=the doctor test above covers only the shell
    # and bin rows; seam=launchctl stubbed, launcher path stubbed for the missing case;
    # no_claim=macOS's view of the launcher's identity
    def test_doctor_names_the_items_shape_against_this_install
      ENV["SWITCHBOARD_BIN"] = "/bin/sh" # an executable that exists
      with_launchctl do
        LoginItem.on(Config.new)
        refute_match(/✗/, doctor_out, "a fresh launcher item")
        xml = File.read(LoginItem.plist_path)
        File.write(LoginItem.plist_path, xml.sub(%r{(#{LoginItem::ID_VAR}</key>\s*<string>)\h+}, '\1oldrev'))
        assert_match(/✗ login item: the launcher changed since it was loaded — run `switchboard upgrade` to reload it/, doctor_out)
        gone = "/gone/#{LoginItem::LAUNCHER_SUFFIX}"
        File.write(LoginItem.plist_path, xml.sub(%r{<string>[^<]*/#{Regexp.escape(LoginItem::LAUNCHER_SUFFIX)}</string>}, "<string>#{gone}</string>"))
        out = doctor_out
        assert_match(/✗ login item: starts through Switchboard\.app at #{Regexp.escape(gone)}, which is gone/, out)
        refute_match(/starts through \S*zsh/, out)

        LoginItem.on(Config.new, launcher: false)
        refute_match(/old shape|missing|launcher changed/, doctor_out, "an opt-out shows no shape row")
        File.write(LoginItem.plist_path, File.read(LoginItem.plist_path).sub(%r{\t\t<key>#{LoginItem::OPT_OUT_VAR}</key>\n\t\t<string>off</string>\n}, ""))
        assert_match(/✗ login item: uses the old shape, so sessions started at login can't reach your local network — run `switchboard upgrade`/, doctor_out)
        stub_method(LoginItem, :launcher_path, ->(*) {}) do
          assert_match(/✗ login item: Switchboard\.app is missing, so sessions started at login can't reach your local network/, doctor_out)
        end
      end
    end

    # Value: protects=when bootout leaves the old job loaded, `on` stops with
    # [login-item-load-failed] (exit 1, the plist written) and never bootstraps or leaves a
    # readiness request behind; fails_when=the unload result is ignored and a bootstrap is
    # attempted over a still-loaded job, or a stale boot request outlives it; why_new=no test
    # makes bootout fail; seam=launchctl stubbed; no_claim=launchd's real bootout timing
    def test_on_stops_when_the_old_job_stays_loaded
      ENV["SWITCHBOARD_BIN"] = BIN
      with_launchctl do
        LoginItem.on(Config.new)
        File.delete(BootRequest.path) if File.exist?(BootRequest.path)
        define_singleton_method(:unload!) { true } # bootout "succeeds" but the job stays loaded
        ENV["SWITCHBOARD_BIN"] = "/new/switchboard"
        @calls.clear
        code, _lines, problems, changed, nonce = LoginItem.on(Config.new)
        assert_equal [1, ["login-item-load-failed"], true, nil], [code, problems.map(&:token), changed, nonce]
        assert_includes File.read(LoginItem.plist_path), "exec /new/switchboard boot"
        refute(@calls.any? { |c| c.first == "bootstrap" })
        refute File.exist?(BootRequest.path)
      end
    end

    # What plutil would read back from our own plist (the fields reensure uses).
    def plist_fields(xml)
      return nil unless xml.include?("<key>ProgramArguments</key>") # plutil can't read it either

      args = xml[%r{<key>ProgramArguments</key>\s*<array>(.*?)</array>}m, 1].scan(%r{<string>(.*?)</string>}).flatten
      env = xml[%r{<key>EnvironmentVariables</key>\s*<dict>(.*?)</dict>}m, 1].scan(%r{<key>(.*?)</key>\s*<string>(.*?)</string>}m).to_h
      unxml = ->(v) { v.gsub("&lt;", "<").gsub("&gt;", ">").gsub("&amp;", "&") }
      { "ProgramArguments" => args.map(&unxml), "EnvironmentVariables" => env.transform_values(&unxml),
        "StandardOutPath" => xml[%r{<key>StandardOutPath</key>\s*<string>(.*?)</string>}, 1] }
    end
  end
end
