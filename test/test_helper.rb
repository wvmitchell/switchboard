# frozen_string_literal: true

# Zero-dependency test harness: Minitest ships with Ruby, so the suite honors
# switchboard's "stdlib only, no Gemfile" rule. Run a file directly
# (`ruby -Itest test/installer_test.rb`) or the whole suite via `bin/test`
# (which wraps `ruby -Itest -e 'Dir["test/*_test.rb"]...'`).
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "yaml"
require "shellwords"
require "stringio"

require_relative "../lib/switchboard"

# Nothing in the suite may wait on the keyboard: an idle inherited stdin would hang it forever.
$stdin.reopen(File::NULL)

class Minitest::Test
  # Temporarily swap one method on a module/object for the block, then restore —
  # a version-proof stand-in for minitest/mock's stub (not loadable in every
  # bundled minitest). Used to fake a single shell-out seam, e.g. Git.branch_history.
  def stub_method(receiver, name, impl)
    original = receiver.method(name)
    receiver.define_singleton_method(name, impl)
    yield
  ensure
    receiver.define_singleton_method(name, original)
  end

  # The scaffold leaves the nested-map headers (sounds/tmux_keys/sidebar_keys)
  # present but EMPTY (nil) so a child override is one uncomment away with its
  # parent already in place. An empty header reads identically to absent
  # (@data["sounds"] is nil either way), so the EFFECTIVE config is just the keys
  # that carry values — assert THAT equals default_data, ignoring the nil headers.
  def assert_effective_default_config(parsed)
    assert_equal Switchboard::Config.default_data, parsed.reject { |_, v| v.nil? },
                 "the scaffold's empty headers must not change the effective config"
  end

  # Swap $stdin for the block (restored after) so a test can drive the sidebar's
  # raw-mode read_key against a controllable IO — e.g. a closed pipe to hit EOF.
  def with_stdin(io)
    original = $stdin
    $stdin = io
    yield
  ensure
    $stdin = original
  end
end

module Switchboard
  # Isolates every test from real state. A fresh tmpdir plus a wall of env
  # overrides so NOTHING reads or writes outside the sandbox: the config, the
  # symlink dir, the agent-state + PR-cache dirs, the XDG roots the reporter materializes
  # its reporter into, the git global/system config, HOME, and gh's config dir.
  # TMUX is unset AND tmux's socket dir is redirected into the sandbox, so no
  # test pokes a live tmux server. Everything is restored on teardown by
  # replacing ENV wholesale.
  class SandboxTest < Minitest::Test
    HARNESS_ENV = %w[SWITCHBOARD_CODEX_SMOKE].freeze # the real-codex smoke's opt-in

    def setup
      @dir = Dir.mktmpdir("switchboard-test")
      @env = ENV.to_h

      # Drop every inherited switchboard var first: a suite run inside a dispatched workspace
      # inherits SWITCHBOARD_BRIEF_FROM/TASK (and a sandbox SWITCHBOARD_SANDBOX), which change
      # what the code under test does. The knobs a test needs are set explicitly below.
      # HARNESS_ENV are the developer's opt-ins to the suite itself, so they survive.
      (ENV.keys.grep(/\ASWITCHBOARD_/) - HARNESS_ENV).each { |k| ENV.delete(k) }

      # switchboard's own knobs
      ENV["SWITCHBOARD_CONFIG"]    = path("config.yml")
      ENV["SWITCHBOARD_BIN_DIR"]   = path("bin")
      ENV["SWITCHBOARD_STATE_DIR"]     = path("state")     # AgentState (T3 seam)
      ENV["SWITCHBOARD_ATTENTION_DIR"] = path("attention") # Attention markers (bold-until-viewed)
      ENV["SWITCHBOARD_MONITORING_DIR"] = path("monitoring") # Monitoring markers (background-monitor ∞)
      ENV["SWITCHBOARD_NOTIFY_DIR"]    = path("notify")    # Notify markers (declared "come look" alert)
      ENV["SWITCHBOARD_OFFSTAGE_HOLD_DIR"] = path("offstage_hold") # OffstageHold markers (held ◷ chime)
      ENV["SWITCHBOARD_SESSION_NAME_DIR"] = path("session-name") # SessionName outcome markers + typing locks
      ENV["SWITCHBOARD_CREATION_DIR"]  = path("creation")  # Creation records (background dispatch lifecycle)
      ENV["SWITCHBOARD_COLLAPSE_DIR"]  = path("collapse")  # Collapse folds (shared project collapse state)
      ENV["SWITCHBOARD_ORDER_DIR"]     = path("order")     # Order ranks (J/K-moved workspaces)
      ENV["SWITCHBOARD_PROJECT_ORDER_FILE"] = path("project_order") # ProjectOrder (J/K-moved projects)
      ENV["SWITCHBOARD_FULL_HEADER_FILE"] = path("full_header") # FullHeader toggle (full header on every session)
      ENV["SWITCHBOARD_WIDTH_FILE"]    = path("width")     # Width (shared sidebar pane width, ←/→ resize)
      ENV["SWITCHBOARD_TANK_FILE"]     = path("tank.json") # TankSnapshot (the home tank's one input)
      ENV["SWITCHBOARD_TANK_LOG"]      = path("tank.log")  # the tank's error log
      ENV["SWITCHBOARD_CACHE_DIR"]     = path("cache")     # Pr cache (T3 seam)
      ENV["SWITCHBOARD_NAMES_DIR"]     = path("names")     # Names (what each workspace is called)
      ENV["SWITCHBOARD_CLAUDE_SESSIONS_DIR"] = path("claude-sessions") # RemoteLink (Claude's live session files, /rc links)
      ENV["SWITCHBOARD_RELEASES_URL"] = path("no-releases") # LatestRelease: never GitHub from a test
      ENV["SWITCHBOARD_UPDATE_CACHE"] = path("update", "latest.json") # UpdateCheck's cache (#47)
      ENV["SWITCHBOARD_NO_UPDATE_CHECK"] = "1" # ...and no background check, smoke sidebars included
      ENV.delete("SWITCHBOARD_BIN") # else installed_bin? answers differently in a switchboard pane than in CI

      # Anything that reads $HOME / XDG / git-global must land in the sandbox —
      # HookFile.ensure_script writes a reporter into XDG_DATA_HOME, Creator shells
      # git, etc. Without this, "no real state touched" would be a lie.
      ENV["HOME"]              = @dir
      # An exported CODEX_HOME would outrank HOME and point install/uninstall at the developer's
      # real codex config; pin it to where HOME alone would put it.
      ENV["CODEX_HOME"]        = File.join(@dir, ".codex")
      ENV["XDG_DATA_HOME"]     = path("xdg-data")
      ENV["XDG_STATE_HOME"]    = path("xdg-state")
      ENV["XDG_CONFIG_HOME"]   = path("xdg-config")
      ENV["XDG_CACHE_HOME"]    = path("xdg-cache")
      ENV["GIT_CONFIG_GLOBAL"] = path("gitconfig") # need not exist; isolates host global
      ENV["GIT_CONFIG_SYSTEM"] = File::NULL        # ignore /etc/gitconfig
      # Newer git detaches `maintenance --auto` after commands; one still writing
      # objects/maintenance.lock races teardown's remove_entry (ENOENT mid-walk).
      # Env-scoped config so it covers the code under test's git shell-outs too.
      ENV["GIT_CONFIG_COUNT"]   = "2"
      ENV["GIT_CONFIG_KEY_0"]   = "maintenance.auto"
      ENV["GIT_CONFIG_VALUE_0"] = "false"
      ENV["GIT_CONFIG_KEY_1"]   = "gc.auto"
      ENV["GIT_CONFIG_VALUE_1"] = "0"
      ENV["GH_CONFIG_DIR"]     = path("gh")
      ENV.delete("GH_TOKEN")
      ENV.delete("NO_COLOR") # Marks reads it; a developer's export must not change what tests see
      ENV.delete("GIT_SSH_COMMAND") # the clone fetch and release lookup honor a user's ssh choice
      ENV.delete("GIT_SSH")
      # Restores never wait on the network (a test that wants the wait sets its own and
      # stubs NetWait.probe), and a developer's proxy or probe override doesn't steer one.
      ENV["SWITCHBOARD_RESTORE_NET_WAIT"] = "0"
      ENV["SWITCHBOARD_NO_LAUNCHCTL"] = "1" # LoginItem.launchctl raises: a test stubs it or never reaches it
      %w[SWITCHBOARD_NET_PROBE HTTPS_PROXY https_proxy NO_PROXY no_proxy].each { |k| ENV.delete(k) }
      ENV.delete("TMUX")
      ENV.delete("TMUX_PANE") # the developer's own pane id would name some pane on a test server
      # The CLI memoizes its config: one an earlier test's CLI.run read belongs to that test's sandbox.
      Switchboard::CLI.instance_variable_set(:@config, nil) if defined?(Switchboard::CLI)
      # Unsetting TMUX only stops a test from looking like it's INSIDE a server;
      # a fresh `tmux` shell-out still talks to the default socket. Point that
      # socket dir at the empty sandbox so even the deliberately-ungated server
      # ops (uninstall's teardown_live runs `tmux unbind-key`/`set-hook -gu`
      # without the TMUX gate, by design) can't reach — let alone clobber — the
      # developer's real tmux. No server lives here, so those calls just no-op.
      ENV["TMUX_TMPDIR"] = @dir
    end

    def teardown
      ENV.replace(@env) if @env # guard: setup may have raised before @env was set
      FileUtils.remove_entry(@dir) if @dir && File.directory?(@dir)
    end

    def path(*parts)
      File.join(@dir, *parts)
    end

    # A throwaway git repo under the sandbox, deterministic and hermetic so tests
    # never depend on the host's git defaults: a fixed `main` initial branch (not
    # the runner's init.defaultBranch), a seeded commit, and local identity (the
    # global config is isolated to an empty file). With `origin:`, also wires an
    # origin remote backed by a bare clone AND sets refs/remotes/origin/HEAD, so
    # Git.remote_head / Registrar see a real default-branch symref. With
    # `object_format:` (e.g. "sha256"), passes it through to `git init` — the
    # `git` helper raises if the local build lacks the format, so callers can
    # rescue to `skip`. Returns the path.
    def temp_git_repo(name = "repo", origin: false, object_format: nil)
      repo = path(name)
      FileUtils.mkdir_p(repo)
      init = ["init", "-q", "-b", "main"]
      init << "--object-format=#{object_format}" if object_format
      git(repo, *init)
      git(repo, "config", "user.email", "test@example.com")
      git(repo, "config", "user.name", "Switchboard Test")
      File.write(File.join(repo, "README.md"), "seed\n")
      git(repo, "add", "-A")
      git(repo, "commit", "-q", "-m", "init")
      wire_origin(repo) if origin
      repo
    end

    # Run git (under `dir` when given), raising with output on failure so a
    # broken fixture fails loudly instead of producing a silently-empty repo.
    def git(dir, *args)
      full = (dir ? ["-C", dir] : []) + args
      out = `git #{full.map { |a| Shellwords.escape(a) }.join(' ')} 2>&1`
      raise "git #{args.join(' ')} failed: #{out}" unless $?.success?

      out
    end

    private

    def wire_origin(repo)
      bare = "#{repo}.git"
      git(nil, "clone", "-q", "--bare", repo, bare)
      git(repo, "remote", "add", "origin", bare)
      git(repo, "fetch", "-q", "origin")
      git(bare, "symbolic-ref", "HEAD", "refs/heads/main")
      git(repo, "remote", "set-head", "origin", "main") # creates refs/remotes/origin/HEAD
    end
  end
end
