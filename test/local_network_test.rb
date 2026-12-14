# frozen_string_literal: true

require_relative "test_helper"
require "stringio"
require "yaml"

module Switchboard
  # Local Network access for sessions started at login: the probe, boot's check, the login
  # item's launcher shape and what reads it, readiness after a reload, and `doctor --lan`.
  # The permission itself is macOS's and is checked live (the plan's spikes 7 and 9).
  class LocalNetworkTest < SandboxTest
    Status = Struct.new(:ok) do
      def success? = ok
      def exitstatus = ok ? 0 : 5
    end
    Ifaddr = Struct.new(:name, :addr, :flags)
    LAUNCHER = File.expand_path("../launcher/#{LoginItem::LAUNCHER_SUFFIX}", __dir__)
    UP = Socket::IFF_UP | Socket::IFF_RUNNING

    def setup
      super
      File.write(Config.path, YAML.dump("worktree_root" => path("wts"), "projects" => []))
      ENV["SWITCHBOARD_BIN"] = "/opt/homebrew/bin/switchboard"
      @print = ""      # what `launchctl print <service>` answers
      @loaded = false
    end

    def iface(name, ip, flags = UP) = Ifaddr.new(name, Addrinfo.ip(ip), flags)

    # ---- the probe ----

    # Value: protects=offline is decided from the physical interface, never from a send that
    # a VM bridge's default route lets through (spike 9 case D); fails_when=a bridge or a
    # link-local address counts, or a down en0 does; why_new=new; seam=getifaddrs list;
    # no_claim=the real interface table on every Mac
    def test_only_an_up_physical_interface_counts
      bridge = iface("bridge100", "192.168.64.1")
      assert_nil LanProbe.physical_address([bridge, iface("utun3", "100.64.0.1")])
      assert_nil LanProbe.physical_address([iface("en0", "169.254.3.4")])
      assert_nil LanProbe.physical_address([iface("en0", "10.0.0.9", Socket::IFF_UP)])
      assert_equal "10.0.0.9", LanProbe.physical_address([bridge, iface("en0", "10.0.0.9")])
    end

    # Value: protects=the check's outcomes: offline sends nothing, 65 retries to the budget and
    # is undecided (never "blocked"), a later 0 is allowed, offline errnos don't wait, anything
    # else is unchecked, and nothing raises into boot; fails_when=any branch is reordered or
    # an exception escapes; why_new=new; seam=sender and clock injected; no_claim=macOS's answers
    def test_the_check_classifies_each_answer
      now = 0.0
      clock = -> { now }
      sleeper = ->(s) { now += s }
      check = ->(answers, address: "10.0.0.9") do
        sent = answers.dup
        LanProbe.check(budget: 15, address: -> { address }, sender: ->(_) { sent.shift || LanProbe::EHOSTUNREACH }, clock: clock, sleeper: sleeper)
      end
      sent = 0
      r = LanProbe.check(budget: 15, address: -> {}, sender: ->(_) { sent += 1 }, clock: clock, sleeper: sleeper)
      assert_equal ["offline", 0], [r["outcome"], sent]
      now = 0.0
      assert_equal "undecided", check.call([]).fetch("outcome")
      assert_operator now, :<=, 15
      now = 0.0
      r = check.call([LanProbe::EHOSTUNREACH, LanProbe::EHOSTUNREACH, 0])
      assert_equal ["allowed", 0], [r["outcome"], r["errno"]]
      assert_equal "offline", check.call([Errno::ENETUNREACH::Errno])["outcome"]
      assert_equal "unchecked", check.call([Errno::EACCES::Errno])["outcome"]
      r = LanProbe.check(budget: 15, address: -> { raise "boom" }, clock: clock, sleeper: sleeper)
      assert_equal "unchecked", r["outcome"]
    end

    # ---- boot ----

    def fake_boot(home: false, server: nil, servers_after: nil)
      s = self
      @order = []
      stub_method(Boot, :tmux_on_path?, -> { true }) do
        stub_method(Boot, :size_windows, -> {}) do
          stub_method(Tmux, :has_session?, ->(_n) { home }) do
            stub_method(Tmux, :ensure_session, lambda { |*, **|
              s.order << :ensure
              home = true
            }) do
              stub_method(Tmux, :ensure_sidebar, ->(_n) {}) do
                stub_method(Tmux, :window_sidebar_pane, ->(_n) { "%9" }) do
                  ids = [server, servers_after]
                  stub_method(Tmux, :server_identity, -> { home ? "9-9" : ids.shift }) do
                    stub_method(Boot, :queue_restore, ->(_s) { "nothing_pending" }) { yield }
                  end
                end
              end
            end
          end
        end
      end
    end

    attr_reader :order

    def boot(lan: nil, folders: ->(**) {}, in_server: -> { "0" }, holder: ->(ch) { @held = ch })
      out = StringIO.new
      err = StringIO.new
      lan ||= lambda { |budget:, sleeper:|
        @order << :lan
        assert_equal "waiting", BootStatus.read.dig("lan", "outcome"), "waiting is written before the send"
        { "outcome" => "allowed", "errno" => 0, "waited" => 2 }
      }
      code = Boot.run(origin: :login_item, out: out, err: err, sleeper: ->(_) {}, lan: lan, folders: folders,
                      in_server: in_server, holder: holder)
      [code, out.string, err.string]
    end

    # Value: protects=the check runs only for a launcher item, before the server starts, and
    # its result (with the launcher id) survives finish; neither plist key reaches the panes
    # (G: env markers); fails_when=it runs for an opted-out item, after ensure_session, or the
    # final write drops `lan`; why_new=new; seam=tmux faked; no_claim=the permission (live)
    def test_a_launcher_item_checks_before_the_server_starts
      ENV[LoginItem::OPT_OUT_VAR] = "off"
      fake_boot { assert_equal 0, boot(lan: ->(**) { flunk "no check without a launcher id" }).first }
      refute BootStatus.read.key?("lan")
      assert_nil ENV.fetch(LoginItem::OPT_OUT_VAR, nil)

      ENV[LoginItem::ID_VAR] = "rev1"
      code, out, = fake_boot { boot }
      assert_equal 0, code
      assert_equal %i[lan ensure], order
      assert_nil ENV.fetch(LoginItem::ID_VAR, nil), "panes never inherit it"
      rec = BootStatus.read
      assert_equal({ "outcome" => "allowed", "errno" => 0, "waited" => 2, "launcher_id" => "rev1", "server" => "0" }, rec["lan"])
      assert_equal [0, "started"], [rec["exit"], rec["outcome"]]
      assert_match(/\A\[lan-allowed\] .*waited 2s, errno 0 \(reference-cli\.md#lan-check-allowed\)/, out)
    end

    # Value: protects=a failed boot still records the LAN result, and its fix reruns through
    # launchd; fails_when=failed rebuilds the record without `lan`, or says `switchboard boot`;
    # why_new=new; seam=tmux faked; no_claim=none beyond protects
    def test_a_failed_boot_keeps_the_lan_result_and_reruns_through_launchd
      ENV[LoginItem::ID_VAR] = "rev1"
      lan = ->(**) { { "outcome" => "undecided", "errno" => 65, "waited" => 15 } }
      code, out, err = stub_method(Tmux, :ensure_session, ->(*, **) { false }) do
        fake_boot { stub_method(Tmux, :ensure_session, ->(*, **) { false }) { boot(lan: lan) } }
      end
      assert_equal 1, code
      assert_equal %w[failed undecided 1], [BootStatus.read["outcome"], BootStatus.read.dig("lan", "outcome"), BootStatus.read["exit"].to_s]
      assert_match(/\[lan-undecided\].*fix: answer the Local Network prompt on this Mac's screen/, out)
      assert_match(/rerun `switchboard login-item on`/, err)
    end

    # Value: protects=panes inherit whoever started the server, so one that existed before the
    # check finished (with or without home) is "found", never "started" under the launcher;
    # fails_when=only the home session is checked, or the resample after the wait is dropped;
    # why_new=new; seam=server identity faked; no_claim=a real race with a terminal
    def test_a_server_that_already_existed_is_found
      ENV[LoginItem::ID_VAR] = "rev1"
      fake_boot(server: "1-1") { boot }
      assert BootStatus.read["server_found"]
      ENV[LoginItem::ID_VAR] = "rev1"
      fake_boot(server: nil, servers_after: "2-2") { boot } # a terminal started one during the wait
      assert BootStatus.read["server_found"]
      ENV[LoginItem::ID_VAR] = "rev1"
      fake_boot(server: nil, servers_after: nil) { boot }
      refute BootStatus.read.key?("server_found")
    end

    # Value: protects=macOS 27 credits the server only while Switchboard.app lives, so a
    # launcher item that started the server ends by holding (recording its pid), and nothing
    # else holds; fails_when=the hold is skipped, or holds a found server, an opted-out item or
    # a failed boot; why_new=new (macOS 27); seam=holder injected; no_claim=the permission (live)
    def test_only_a_launcher_item_that_started_the_server_holds
      ENV[LoginItem::ID_VAR] = "rev1"
      fake_boot { boot }
      assert_equal "sb-hold-#{Process.pid}", @held
      assert_equal Process.pid, BootStatus.read["hold"]

      [-> { fake_boot(server: "1-1") { boot } },
       -> { fake_boot(home: true) { boot } },
       -> { fake_boot { stub_method(Tmux, :ensure_session, ->(*, **) { false }) { boot } } }].each do |run|
        @held = nil
        ENV[LoginItem::ID_VAR] = "rev1"
        run.call
        assert_nil @held
        refute BootStatus.read.key?("hold")
      end
      @held = nil
      fake_boot { boot(lan: ->(**) { flunk "no launcher id" }) }
      assert_nil @held

      # A boot that started the server but exits 1 (or raises) still holds it, and records the
      # server, which every hold check keys on (a failed start's record has none otherwise).
      [-> { fake_boot { stub_method(Boot, :queue_restore, ->(_s) { "spawn_failed" }) { boot } } },
       -> { fake_boot { stub_method(Tmux, :window_sidebar_pane, ->(_n) {}) { boot } } },
       -> { fake_boot { stub_method(Tmux, :ensure_sidebar, ->(_n) { raise "boom" }) { boot } } }].each do |run|
        @held = nil
        ENV[LoginItem::ID_VAR] = "rev1"
        assert_equal 1, run.call.first
        refute_nil @held
        rec = BootStatus.read
        assert_equal [Process.pid, Process.ppid, "9-9"], rec.values_at("hold", "launcher", "server")
        stub_method(Tmux, :server_identity, -> { "9-9" }) do
          print = "\tstate = running\n\tpid = #{Process.ppid}\n"
          stub_method(LoginItem, :launchctl, ->(*) { [print, "", Status.new(true)] }) { assert_equal :live, LoginItem.hold_state }
        end
      end
    end

    # Value: protects=the record readiness takes as the result (the first one past
    # "starting") already carries the server's answer, so `login-item on` never prints the
    # boot process's own green; fails_when=the server is asked after the final write;
    # why_new=review found the window; seam=BootStatus.write observed; no_claim=none
    def test_readiness_sees_the_servers_answer
      writes = []
      write = BootStatus.method(:write)
      ENV[LoginItem::ID_VAR] = "rev1"
      stub_method(BootStatus, :write, ->(d) { writes << d && write.call(d) }) do
        fake_boot(home: true) { boot(in_server: -> { "65" }) }
      end
      final = writes.find { |w| w["outcome"] != "starting" }
      assert_equal %w[already_running refused], [final["outcome"], final.dig("lan", "outcome")]
    end

    # Value: protects=a reload's bootout ends the hold, and the run it starts finds the same
    # server: the record keeps that server's hold so doctor can still name the cause; a new
    # server drops it; fails_when=already_running rewrites the record without it, or carries a
    # hold to another server; why_new=seen live (a reload's record lost the hold); seam=tmux
    # faked; no_claim=launchd's bootout
    def test_a_reload_keeps_the_hold_it_ended
      BootStatus.write({ "origin" => "login_item", "outcome" => "started", "server" => "9-9", "hold" => 42 })
      ENV[LoginItem::ID_VAR] = "rev1"
      fake_boot(home: true) { boot(in_server: -> { "65" }) }
      rec = BootStatus.read
      assert_equal ["already_running", "9-9", 42, "refused"], [rec["outcome"], rec["server"], rec["hold"], rec.dig("lan", "outcome")]
      assert_nil @held, "a found server is never held again"

      BootStatus.write({ "origin" => "login_item", "outcome" => "started", "server" => "1-1", "hold" => 42 })
      ENV[LoginItem::ID_VAR] = "rev1"
      fake_boot(home: true) { boot }
      refute BootStatus.read.key?("hold")
    end

    # Value: protects=boot's own send proves nothing about the server's panes, so the
    # server's definite answer settles it: allowed + 65 is refused (with its fix), a late
    # answer turns undecided into allowed, anything else keeps the first result;
    # fails_when=the in-server probe is skipped or overrides with a non-answer; why_new=the
    # false green seen live on macOS 27; seam=in_server injected; no_claim=run-shell (smoke)
    def test_the_server_settles_the_lan_outcome
      {
        ["allowed", "65"] => "refused", ["undecided", "0"] => "allowed", ["allowed", "timeout"] => "allowed",
        ["undecided", "65"] => "undecided", ["offline", "offline"] => "offline"
      }.each do |(first, word), want|
        ENV[LoginItem::ID_VAR] = "rev1"
        lan = ->(**) { { "outcome" => first, "errno" => first == "allowed" ? 0 : 65, "waited" => 1 } }
        code, out, = fake_boot { boot(lan: lan, in_server: -> { word }) }
        assert_equal 0, code
        rec = BootStatus.read["lan"]
        assert_equal [want, word], [rec["outcome"], rec["server"]], "#{first} + #{word}"
        assert_equal(want != first, out.include?("[lan-#{want}]") && out.scan("[lan-").size == 2, "#{first} + #{word}: #{out}")
      end
      assert_match(/\[lan-refused\] .*errno 65.*fix: run `switchboard doctor --lan`.*\(reference-cli\.md#lan-check-refused\)/,
                   (ENV[LoginItem::ID_VAR] = "rev1") && fake_boot { boot(in_server: -> { "65" }) }[1])
    end

    # Value: protects=the hold waits on the server, ends (exit 0) when it does, and a TERM
    # ends it and its client without touching the server; fails_when=the trap or the wait is
    # wrong, leaving an orphaned client or a nonzero exit launchd reports; why_new=new;
    # seam=a fake tmux on PATH that sleeps; no_claim=a real wait-for (verified live)
    def test_the_hold_ends_cleanly
      dir = Dir.mktmpdir
      File.write(File.join(dir, "tmux"), "#!/bin/sh\necho $$ > #{dir}/client\nexec sleep ${HOLD_FOR:-30}\n")
      File.chmod(0o755, File.join(dir, "tmux"))
      env = { "PATH" => "#{dir}:/usr/bin:/bin" }
      pid = Process.spawn(env.merge("HOLD_FOR" => "0.2"), "/bin/sh", "-c", Boot::HOLD, "switchboard-hold", "ch")
      _, st = Process.wait2(pid)
      assert_equal 0, st.exitstatus, "the server ended"
      File.delete(File.join(dir, "client"))

      pid = Process.spawn(env, "/bin/sh", "-c", Boot::HOLD, "switchboard-hold", "ch")
      sleep 0.05 until File.size?(File.join(dir, "client"))
      client = File.read(File.join(dir, "client")).to_i
      Process.kill("TERM", pid)
      _, st = Process.wait2(pid)
      assert_equal 0, st.exitstatus, "a bootout"
      sleep 0.1
      assert_raises(Errno::ESRCH) { Process.kill(0, client) }
    ensure
      FileUtils.rm_rf(dir) if dir
    end

    # Value: protects=a bootout during the 15s wait leaves "failed" with `lan`, not "waiting"
    # forever; fails_when=the trap is missing or drops lan; why_new=Ruby's rescue never sees a
    # signal; seam=none (a real SIGTERM to a child); no_claim=launchd's timing
    def test_a_signal_during_the_check_is_recorded
      ENV[LoginItem::ID_VAR] = "rev1"
      pid = fork do
        fake_boot { boot(lan: ->(**) { sleep 30 }) }
      end
      deadline = Time.now + 10
      until BootStatus.read&.dig("lan", "outcome") == "waiting"
        flunk "the child exited before the check: #{BootStatus.read.inspect}" if Process.wait(pid, Process::WNOHANG)
        flunk "the check never started" if Time.now > deadline
        sleep 0.05
      end
      Process.kill("TERM", pid)
      _, status = Process.wait2(pid)
      assert_equal "TERM", Signal.signame(status.termsig)
      rec = BootStatus.read
      assert_equal ["failed", "waiting", 143], [rec["outcome"], rec.dig("lan", "outcome"), rec["exit"]]
    end

    # Value: protects=the folder pass runs only for a watched reload of a launcher item (the
    # nonce), and is killed at its bound; fails_when=it runs at an unattended login, or a
    # stuck listing outlives boot (spike 9 case E); why_new=new; seam=a sleeping child;
    # no_claim=macOS's folder prompt
    def test_the_folder_pass_needs_a_watched_reload_and_is_bounded
      ENV[LoginItem::ID_VAR] = "rev1"
      calls = 0
      fake_boot { boot(folders: ->(**) { calls += 1 }) }
      assert_equal 0, calls, "no request, no folder pass"
      BootRequest.write
      ENV[LoginItem::ID_VAR] = "rev1"
      fake_boot { boot(folders: ->(**) { calls += 1 }) }
      assert_equal 1, calls
      refute File.exist?(BootRequest.path), "single use"

      dir = path("Documents", "proj")
      FileUtils.mkdir_p(dir)
      stub_method(Process, :spawn, ->(*, **) { Kernel.spawn("sleep", "30", pgroup: true) }) do
        t = Time.now
        Boot.touch_folders(sleeper: ->(s) { sleep s }, dirs: [dir], bound: 0.3)
        assert_operator Time.now - t, :<, 5
      end
    end

    # Value: protects=a TERM mid-pass still kills the listing, so an unanswered folder prompt
    # can't keep it alive past boot; fails_when=the kill runs only after the loop; why_new=Codex
    # and the adversarial pass both found it; seam=the sleeper raises like a signal; no_claim=launchd
    def test_a_stopped_folder_pass_kills_its_listing
      bin = path("slowbin")
      FileUtils.mkdir_p(bin)
      File.write(File.join(bin, "ls"), "#!/bin/sh\nexec sleep 30\n")
      File.chmod(0o755, File.join(bin, "ls"))
      ENV["PATH"] = "#{bin}:#{ENV['PATH']}"
      pid = nil
      spawn = Process.method(:spawn)
      record = ->(*a, **k) { pid = spawn.call(*a, **k) }
      stub_method(Process, :spawn, record) do
        assert_raises(SignalException) do
          Boot.touch_folders(sleeper: ->(_) { raise SignalException, "TERM" }, dirs: [path], bound: 5)
        end
      end
      # The KILLed `sleep` is an orphaned zombie until init reaps it (slower under load, e.g.
      # bin/test -j), and a zombie still answers kill(0): poll for the group to go, bounded.
      deadline = Time.now + 5
      sleep 0.05 while (Process.kill(0, -pid) rescue false) && Time.now < deadline
      assert_raises(Errno::ESRCH) { Process.kill(0, -pid) }
    end

    # Value: protects=the folder pass stops at the first folder it can't list (a denial reads
    # the same as a missing folder from inside), so a "Don't Allow" never raises the next
    # prompt in the same reload; fails_when=a failed listing is skipped; why_new=the bound test
    # only covers a hang; seam=none (a real child over real folders); no_claim=macOS's own denial
    def test_the_folder_pass_stops_at_the_first_unlistable_folder
      bin = path("fakebin")
      log = path("ls.log")
      FileUtils.mkdir_p(bin)
      File.write(File.join(bin, "ls"), "#!/bin/sh\necho \"$2\" >> #{log}\n[ -d \"$2\" ]\n")
      File.chmod(0o755, File.join(bin, "ls"))
      reached = path("reached")
      FileUtils.mkdir_p(reached)
      ENV["PATH"] = "#{bin}:#{ENV['PATH']}"
      Boot.touch_folders(sleeper: ->(s) { sleep s }, dirs: [path("missing"), reached], bound: 5)
      assert_equal [path("missing")], File.readlines(log, chomp: true), "the pass stopped at the first failure"
      File.delete(log)
      Boot.touch_folders(sleeper: ->(s) { sleep s }, dirs: [reached, reached], bound: 5)
      assert_equal 2, File.readlines(log).size, "listable folders are all listed"
    end


    # Value: protects=only folders macOS protects are listed, and never a network volume;
    # fails_when=every project is listed or a dead SMB mount can be touched; why_new=new;
    # seam=mount table injected; no_claim=none beyond protects
    def test_only_protected_local_folders_are_listed
      docs = File.join(Dir.home, "Documents", "proj")
      code = path("code", "proj")
      smb = "/Volumes/share/proj"
      mounts = ->(d) { !d.start_with?("/Volumes/share") }
      # Chosen by path alone: a stat could block on an unanswered folder prompt or a dead mount.
      touch = ->(*) { flunk "selection touched the filesystem" }
      stub_method(File, :directory?, touch) do
        stub_method(File, :realpath, touch) do
          dirs = Boot.protected_project_dirs([{ "path" => docs }, { "path" => code }, { "path" => smb }], mounts: mounts)
          assert_equal [docs], dirs
        end
      end
    end

    # Value: protects=a probe that hangs in the server is reported as no answer within the cap,
    # never as a crash, even if the client exits as the cap fires; fails_when=the timeout path
    # raises ESRCH or waits forever; why_new=every other doctor --lan test injects the probe;
    # seam=Process.spawn stubbed with a sleeper; no_claim=tmux run-shell itself (smoke)
    def test_the_in_server_probe_times_out_cleanly
      stub_method(Process, :spawn, ->(*, **) { Kernel.spawn("sleep", "5") }) do
        assert_equal "timeout", LanProbe.in_server(0.2)
      end
    end

    # ---- the item ----

    # Value: protects=the revision follows the slices' LC_UUIDs (read with no tools) and
    # Info.plist, matching MANIFEST; fails_when=the Mach-O walk breaks or Info.plist is left
    # out; why_new=new; seam=none (the committed bundle); no_claim=macOS keys on the same bytes
    def test_the_revision_reads_the_committed_launcher
      skip "no launcher built" unless File.exist?(LAUNCHER)
      manifest = File.read(File.expand_path("../launcher/MANIFEST", __dir__)).scan(/^uuid \S+ (\S+)/).flatten.map { |u| u.delete("-") }
      assert_equal manifest.sort, LoginItem.macho_uuids(File.binread(LAUNCHER)).sort
      assert_match(/\A\h{64}\z/, LoginItem.revision(LAUNCHER))
      assert_empty LoginItem.macho_uuids("not a mach-o")
    end

    # Value: protects=shell_of in both shapes, and the shape an older release's rewrite leaves
    # ([launcher, -l, -c, …]) reading as the fallback shell; fails_when=a shell named -l is
    # rendered; why_new=new; seam=none; no_claim=none beyond protects
    def test_shell_of_reads_both_shapes
      assert_equal "/bin/zsh", LoginItem.shell_of(["/bin/zsh", "-l", "-c", "x"])
      assert_equal "/opt/homebrew/bin/fish", LoginItem.shell_of(["/x/#{LoginItem::LAUNCHER_SUFFIX}", "/opt/homebrew/bin/fish", "-l"])
      assert_equal LoginItem::FALLBACK_SHELL, LoginItem.shell_of(["/x/#{LoginItem::LAUNCHER_SUFFIX}", "-l", "-c", "x"])
      refute LoginItem.launcher?("/x/switchboard.app/contents/macos/switchboard"), "case-sensitive"
    end

    def item(env: {}, launcher: LAUNCHER, opted_out: false)
      LoginItem.render(shell: "/bin/zsh", bin: ENV["SWITCHBOARD_BIN"], env: env, log: "/s/boot.log", opted_out: opted_out, launcher: launcher)
    end

    def fields(xml)
      args = xml[%r{<key>ProgramArguments</key>\s*<array>(.*?)</array>}m, 1].scan(%r{<string>(.*?)</string>}).flatten
      env = xml[%r{<key>EnvironmentVariables</key>\s*<dict>(.*?)</dict>}m, 1].scan(%r{<key>(.*?)</key>\s*<string>(.*?)</string>}m).to_h
      { "ProgramArguments" => args, "EnvironmentVariables" => env, "StandardOutPath" => "/s/boot.log" }
    end

    # Value: protects=the shape matrix: a fresh launcher or opted-out item isn't stale; an
    # opted-out one stays out; a missing-app fallback and a pre-feature item migrate; a changed
    # launcher revision is stale; the "-" shape heals (D3, D4); fails_when=expected and on
    # render differently, or an opt-out is lost; why_new=new; seam=launcher path injected;
    # no_claim=launchd
    def test_expected_keeps_choices_and_migrates_the_rest
      skip "no launcher built" unless File.exist?(LAUNCHER)
      stub_method(LoginItem, :launcher_path, ->(*) { LAUNCHER }) do
        fresh = item
        assert_equal fresh, LoginItem.expected(fields(fresh)), "fresh launcher item"
        out = item(opted_out: true)
        assert_equal out, LoginItem.expected(fields(out)), "opted out stays out"
        assert_equal "off", fields(LoginItem.expected(fields(out)))["EnvironmentVariables"][LoginItem::OPT_OUT_VAR]
        old = item(launcher: nil)
        assert_equal fresh, LoginItem.expected(fields(old)), "pre-feature or fallback migrates"
        changed = fresh.sub(/(#{LoginItem::ID_VAR}<\/key>\s*<string>)\h+/, '\1oldrev')
        assert_equal fresh, LoginItem.expected(fields(changed)), "a new launcher revision"
        downgraded = fields(fresh)
        downgraded["ProgramArguments"] = [LAUNCHER, "-l", "-c", downgraded["ProgramArguments"].last]
        assert_equal fresh, LoginItem.expected(downgraded), "the - shape heals"
      end
      stub_method(LoginItem, :launcher_path, ->(*) {}) do
        assert_equal item(launcher: nil), LoginItem.expected(fields(item(launcher: nil))), "no app: today's shape"
        assert_equal :missing, LoginItem.shape(fields(item(launcher: nil)))
      end
    end

    # Value: protects=the note prints for a move onto the launcher or a new revision, never for
    # a plain bin-path rewrite, and follows the load result; fails_when=every upgrade nags;
    # why_new=new; seam=none; no_claim=none beyond protects
    def test_the_reload_note_prints_only_for_a_launcher_change
      skip "no launcher built" unless File.exist?(LAUNCHER)
      old = fields(item(launcher: nil))
      assert_match(/allow "Switchboard" if macOS asks now/, LoginItem.lan_note(old, item, :loaded).first)
      assert_match(/asks at your next login/, LoginItem.lan_note(old, item, :next_login).first)
      assert_empty LoginItem.lan_note(fields(item), item, :loaded)
      changed = fields(item)
      changed["EnvironmentVariables"][LoginItem::ID_VAR] = "oldrev"
      refute_empty LoginItem.lan_note(changed, item, :loaded)
      assert_empty LoginItem.lan_note(old, item(opted_out: true), :loaded)
    end

    def print_out(args, env)
      "#{LoginItem.service} = {\n\tstate = running\n\targuments = {\n#{args.map { |a| "\t\t#{a}" }.join("\n")}\n\t}\n\n" \
        "\tenvironment = {\n#{env.map { |k, v| "\t\t#{k} => #{v}" }.join("\n")}\n\t}\n}\n"
    end

    # Value: protects=the loaded job is compared on arguments and the whole environment, and an
    # unreadable print is :unknown (no signal); fails_when=a same-path launcher change or a
    # changed TMUX_TMPDIR reads current, or a format change reads stale and loops upgrades;
    # why_new=new; seam=launchctl print text; no_claim=launchd's format on every macOS
    def test_loaded_current_is_tri_state
      data = { "ProgramArguments" => %w[/l /bin/zsh -l -c x], "EnvironmentVariables" => { "TMUX_TMPDIR" => "/t", LoginItem::ID_VAR => "r1" } }
      answer = ->(out) { stub_method(LoginItem, :launchctl, ->(*) { [out, "", Status.new(true)] }) { LoginItem.loaded_current?(data) } }
      assert_equal :current, answer.call(print_out(data["ProgramArguments"], data["EnvironmentVariables"].merge("XPC" => "1")))
      assert_equal :stale, answer.call(print_out(data["ProgramArguments"], { "TMUX_TMPDIR" => "/other", LoginItem::ID_VAR => "r1" }))
      assert_equal :stale, answer.call(print_out(%w[/l /bin/bash -l -c x], data["EnvironmentVariables"]))
      # A managed key the new plist dropped (a removed proxy) but launchd still holds.
      assert_equal :stale, answer.call(print_out(data["ProgramArguments"], data["EnvironmentVariables"].merge("HTTPS_PROXY" => "http://p")))
      assert_equal :unknown, answer.call("some new format")
    end

    # Value: protects=only the Homebrew install's own binary refreshes, and an enabled, current
    # item a failed migration left unloaded counts (bootout ok, bootstrap failed); fails_when=a
    # clone takes over the item, or the unloaded item reads up to date; why_new=new;
    # seam=installer and launchctl stubbed; no_claim=none beyond protects
    def test_refreshable_needs_the_installed_homebrew_binary
      FileUtils.mkdir_p(File.dirname(LoginItem.plist_path))
      File.write(LoginItem.plist_path, "x")
      stub_method(LoginItem, :stale?, -> { false }) do
        stub_method(LoginItem, :status, -> { :not_loaded }) do
          stub_method(LoginItem, :gui_session?, -> { true }) do
            stub_method(Installer, :installed_bin?, -> { true }) do
              stub_method(Installer, :homebrew?, -> { false }) { refute LoginItem.refreshable?, "a clone never refreshes" }
              stub_method(Installer, :homebrew?, -> { true }) { assert LoginItem.refreshable?, "unloaded but current" }
              stub_method(Installer, :homebrew?, -> { true }) do
                stub_method(LoginItem, :status, -> { :loaded }) do
                  stub_method(LoginItem, :loaded_current?, ->(*) { :stale }) do
                    assert LoginItem.refreshable?, "a stale registration with no hold reloads"
                    stub_method(LoginItem, :hold_state, ->(*) { :live }) do
                      refute LoginItem.refreshable?, "a reload deferred for a live hold isn't unfinished setup"
                    end
                  end
                end
              end
            end
          end
        end
      end
    end

    # Value: protects=the revision changes when only Info.plist changes (spike 2: that edit
    # re-prompts), so an upgrade reloads the item while someone is there; fails_when=the revision
    # hashes the binary alone; why_new=the other revision test only checks the committed bundle;
    # seam=none; no_claim=macOS's own identity rules (live)
    def test_an_info_plist_edit_changes_the_revision
      skip "no launcher built" unless File.exist?(LAUNCHER)
      app = path("Switchboard.app")
      FileUtils.cp_r(File.expand_path("../launcher/Switchboard.app", __dir__), app)
      exe = File.join(app, "Contents", "MacOS", "Switchboard")
      before = LoginItem.revision(exe)
      File.write(File.join(app, "Contents", "Info.plist"), File.read(File.join(app, "Contents", "Info.plist")).sub("devices", "things"))
      refute_equal before, LoginItem.revision(exe)
    end

    # Value: protects=a loaded job that differs from the plist is named by doctor and status,
    # with the reload to run, not only fixed silently by `on`; fails_when=either reads the file
    # alone; why_new=loaded_current? was only exercised through on and refreshable?;
    # seam=launchctl stubbed; no_claim=launchd's print format on every macOS
    def test_doctor_and_status_name_a_stale_registration
      FileUtils.mkdir_p(File.dirname(LoginItem.plist_path))
      File.write(LoginItem.plist_path, "x")
      stub_method(LoginItem, :status, -> { :loaded }) do
        stub_method(LoginItem, :loaded_current?, ->(*) { :stale }) do
          stub_method(LoginItem, :read, -> { { "ProgramArguments" => %w[/bin/zsh -l -c x], "StandardOutPath" => "/s/l" } }) do
            stub_method(LoginItem, :launchctl, ->(*) { ["", "", Status.new(false)] }) do
              assert_match(/launchd still runs an older copy of it/, CLI.login_item_status_line)
              out, = capture_io { Doctor.doctor_login_item(Config.new) }
              assert_match(/✗ login item: launchd still runs an older copy of it than the file — run `switchboard login-item on`/, out)
            end
          end
        end
      end
    end

    # Value: protects=an upgrade that rewrites an item while Switchboard.app is missing says so
    # on stderr with [launcher-missing], as `on` does; fails_when=the warning is dropped on the
    # upgrade path; why_new=only `on` was tested; seam=launchctl stubbed; no_claim=none beyond protects
    def test_an_upgrade_without_the_app_warns
      FileUtils.mkdir_p(File.dirname(LoginItem.plist_path))
      File.write(LoginItem.plist_path, item(launcher: nil))
      parse = method(:fields)
      stub_method(LoginItem, :read, -> { parse.call(File.read(LoginItem.plist_path)) }) do
        stub_method(LoginItem, :launcher_path, ->(*) {}) do
          stub_method(LoginItem, :status, -> { :not_loaded }) do
            stub_method(LoginItem, :load_now, -> { [0, ["login item written; it loads at your next login"], []] }) do
              ok, _line, _notes, warnings = LoginItem.reensure
              assert ok
              assert_match(/\A\[launcher-missing\] Switchboard\.app is missing/, warnings.first)
            end
          end
        end
      end
    end

    # ---- readiness ----

    def await(nonce, exit_code: nil, deadline: 45)
      now = 0.0
      out = exit_code ? "\tlast exit code = #{exit_code}\n" : "\tlast exit code = (never exited)\n"
      stub_method(LoginItem, :launchctl, ->(*) { [out, "", Status.new(true)] }) do
        LoginItem.await_ready(nonce, deadline: deadline, clock: -> { now }, sleeper: ->(s) { now += s })
      end
    end

    # Value: protects=readiness reads this launch's record by nonce, so a job that finished
    # before the first poll is still "started", an earlier record never counts, "started" with
    # exit 1 is a failure, an early non-zero exit stops at once, and the deadline exits 0;
    # fails_when=pid or time correlation returns; why_new=new; seam=launchctl and clock;
    # no_claim=real launchd timing
    def test_readiness_follows_this_launchs_record
      BootStatus.write("origin" => "login_item", "outcome" => "started", "nonce" => "n1", "exit" => 0,
                       "lan" => { "outcome" => "allowed" }, "at" => 1)
      code, out, = await("n1")
      assert_equal 0, code
      assert_match(/running in the background; run `switchboard` to attach; Local Network: allowed/, out.first)
      code, out, = await("n2", deadline: 1)
      assert_equal 0, code
      assert_match(/still starting/, out.first)
      code, _out, err = await("n2", exit_code: 127)
      assert_equal 1, code
      assert_match(/exited 127 before switchboard started/, err.first)
      BootStatus.write("origin" => "login_item", "outcome" => "started", "nonce" => "n3", "exit" => 1, "at" => 1)
      code, _out, err = await("n3")
      assert_equal 1, code
      assert_match(/restore didn't start/, err.first)
      BootStatus.write("origin" => "login_item", "outcome" => "already_running", "nonce" => "n4", "exit" => 0, "at" => 1,
                       "lan" => { "outcome" => "refused", "server" => "65" })
      assert_match(/already running, so its sessions keep whatever Local Network access that server has; Local Network: refused in the tmux server.*doctor --lan/,
                   await("n4")[1].first)
    end

    # Value: protects=a nonce is single use and expires, so a later login never mistakes an old
    # request for its own; fails_when=consume leaves it or ignores age; why_new=new; seam=now
    # injected; no_claim=none beyond protects
    def test_a_boot_request_is_single_use_and_short_lived
      nonce = BootRequest.write(now: Time.at(1000))
      assert_equal nonce, BootRequest.consume(now: Time.at(1030))
      assert_nil BootRequest.consume(now: Time.at(1030))
      BootRequest.write(now: Time.at(1000))
      assert_nil BootRequest.consume(now: Time.at(1000 + BootRequest::MAX_AGE + 1))
    end

    # Value: protects=a second reload's request written while a boot consumes the first survives
    # for its own boot; fails_when=consume deletes by path after reading; why_new=Codex found the
    # read-then-delete window; seam=File.read stubbed to write mid-consume; no_claim=none
    def test_consuming_a_request_never_takes_a_newer_one
      first = BootRequest.write(now: Time.at(1000))
      second = nil
      read = File.method(:read)
      racing = lambda do |f, *a|
        text = read.call(f, *a)
        second ||= BootRequest.write(now: Time.at(1010)) if f.to_s.start_with?(BootRequest.path)
        text
      end
      stub_method(File, :read, racing) { assert_equal first, BootRequest.consume(now: Time.at(1010)) }
      assert_equal second, BootRequest.consume(now: Time.at(1020))
    end

    # Value: protects=the probe is a valid mDNS question (one question, no answers), not junk on
    # the LAN; fails_when=the header counts drift; why_new=the header once declared an answer;
    # seam=the constant; no_claim=any responder's reply
    def test_the_probe_is_one_well_formed_question
      id, flags, qd, an, ns, ar = LanProbe::QUERY.unpack("n6")
      assert_equal [0, 0, 1, 0, 0, 0], [id, flags, qd, an, ns, ar]
      assert_equal [12, 1], LanProbe::QUERY[-4..].unpack("n2"), "PTR, class IN"
    end

    # ---- doctor ----

    def doctor_lan(word, macos: true, server: "1-1")
      out = nil
      code = nil
      stub_method(LoginItem, :macos?, -> { macos }) do
        stub_method(Tmux, :server_identity, -> { server }) do
          stub_method(LoginItem, :read, -> {}) do
            out, = capture_io { code = Doctor.doctor_lan(probe: -> { word }) }
          end
        end
      end
      [code, out]
    end

    # Value: protects=`doctor --lan`'s one result token and exit code per answer, the refusal
    # worded as observed with the restart last, and the reasons for unchecked (D: result
    # contract); fails_when=a token or exit changes, or "refused" claims more than it saw;
    # why_new=new; seam=probe injected; no_claim=run-shell in a real server
    def test_doctor_lan_ends_with_one_token
      code, out = doctor_lan("0")
      assert_equal 0, code
      assert_match(/may use your local network \(a test packet was allowed\).*\n\[lan-sent\]/m, out)
      code, out = doctor_lan("65")
      assert_equal 1, code
      assert_match(/refused \(errno 65\); usually that's macOS Local Network permission, but a VPN route can do the same/, out)
      assert_operator out.index("switch Switchboard off and on"), :<, out.index("restart tmux")
      assert_match(/^\[lan-refused\]/, out)
      assert_match(/^\[lan-unchecked\] offline/, doctor_lan("offline")[1])
      assert_match(/^\[lan-unchecked\] no answer from the probe \(timeout\)/, doctor_lan("timeout")[1])
      assert_match(/^\[lan-unchecked\] no tmux server running/, doctor_lan("0", server: nil)[1])
      assert_match(/^\[lan-unchecked\] not macOS/, doctor_lan("0", macos: false)[1])
    end

    # Value: protects=exit 126/127 names the launcher only when its token is the log's last
    # word (zsh exits 127 too); fails_when=the code alone is mapped; why_new=new; seam=log
    # file; no_claim=none beyond protects
    def test_spawn_failure_needs_the_launchers_token
      FileUtils.mkdir_p(File.dirname(LoginItem.log_path))
      File.write(LoginItem.log_path, "zsh: no such file or directory: /gone/switchboard\n")
      out, = capture_io { Doctor.doctor_last_exit("127") }
      refute_match(/launcher-spawn-failed/, out)
      File.write(LoginItem.log_path, "[launcher-spawn-failed] couldn't start zsh: No such file or directory; fix: run switchboard doctor\n")
      out, = capture_io { Doctor.doctor_last_exit("127") }
      assert_match(/\[launcher-spawn-failed\].*`switchboard login-item on`.*--no-launcher/, out)
    end

    # Value: protects=a refused `doctor --lan` leads with the fix doctor can prove (an old-shape
    # item, a missing app, a launcher changed since it was loaded) and only otherwise the
    # Settings remedies; fails_when=the generic toggle advice hides a cause doctor already
    # knows, or a current item gets an upgrade line; why_new=the token test reads no item;
    # seam=item fields and launcher path injected; no_claim=that the named fix restores access
    def test_a_refusal_leads_with_the_fix_doctor_can_prove
      skip "no launcher built" unless File.exist?(LAUNCHER)
      fix = lambda do |data, launcher: LAUNCHER|
        stub_method(LoginItem, :launcher_path, ->(*) { launcher }) do
          stub_method(LoginItem, :read, -> { data }) { Doctor.lan_fix }
        end
      end
      stub_method(LoginItem, :launcher_path, ->(*) { LAUNCHER }) do
        @fresh = fields(item)
        @old = fields(item(launcher: nil))
      end
      assert_match(/\Athe login item uses the old shape: run `switchboard upgrade`/, fix.call(@old).first)
      assert_match(/\ASwitchboard\.app is missing: brew reinstall/, fix.call(@old, launcher: nil).first)
      changed = Marshal.load(Marshal.dump(@fresh))
      changed["EnvironmentVariables"][LoginItem::ID_VAR] = "oldrev"
      assert_match(/\Athe launcher changed: run `switchboard upgrade`/, fix.call(changed).first)
      current = fix.call(@fresh)
      assert_match(/\Aif switchboard started at login: .*switch Switchboard off and on/, current.first)
      refute(current.any? { |l| l.include?("switchboard upgrade") })
    end

    # Value: protects=a job still running beside the server it held is healthy (not "waiting
    # for input"), and a hold that ended for this server is named, in doctor and first in a
    # refusal's fix; fails_when=the hold reads as a stuck login, or a lost hold goes unnamed
    # or is claimed for another server; why_new=new (macOS 27); seam=launchd state and server
    # identity stubbed; no_claim=that the access is gone (doctor --lan tests that)
    def test_doctor_reads_the_hold
      BootStatus.write({ "origin" => "login_item", "outcome" => "started", "server" => "1-1", "hold" => 42, "launcher" => 7 })
      look = lambda do |state, pid: 7, server: "1-1"|
        print = state == "running" ? "\tstate = running\n\tpid = #{pid}\n" : "\tstate = not running\n"
        stub_method(Tmux, :server_identity, -> { server }) do
          stub_method(LoginItem, :launchctl, ->(*) { [print, "", Status.new(true)] }) do
            out, = capture_io { Doctor.doctor_hold({ state: state }) }
            fix = stub_method(LoginItem, :read, -> {}) { Doctor.lan_fix }
            [out, fix.first]
          end
        end
      end
      out, fix = look.call("running")
      assert_match(/✓.*runs beside the tmux server it started/, out)
      refute_match(/no longer runs/, fix)
      out, fix = look.call("not running")
      assert_match(/no longer runs beside the tmux server it started.*doctor --lan/, out)
      assert_match(/\ASwitchboard\.app no longer runs .*starts the tmux server again.*launchctl kickstart -k gui\/\d+\/com\.github\.wvmitchell\.switchboard/, fix)
      out, fix = look.call("running", pid: 99) # a reload's job, stuck in its login shell
      refute_match(/✓/, out)
      assert_match(/may be waiting for input.*\n.*no longer runs beside/, out)
      assert_match(/\ASwitchboard\.app no longer runs/, fix)
      out, fix = look.call("not running", server: "2-2")
      assert_empty out
      refute_match(/no longer runs/, fix)
      assert_match(/may be waiting for input/, look.call("running", server: "2-2").first)
    end

    # Value: protects=an unattended upgrade never reloads an item that's holding the running
    # server (the file waits for the next login), an explicit `on` still reloads but says what
    # it costs, and doctor reads the deferred file as waiting rather than broken;
    # fails_when=reensure boots out a live hold, or `on` reloads silently; why_new=a reload's
    # bootout ends the server's access on macOS 27; seam=launchctl and hold_state stubbed;
    # no_claim=launchd loading the file at login
    def test_a_live_hold_defers_an_unattended_reload
      FileUtils.mkdir_p(File.dirname(LoginItem.plist_path))
      File.write(LoginItem.plist_path, "old")
      calls = []
      data = { "ProgramArguments" => %w[/bin/zsh -l -c x], "StandardOutPath" => "/s/l" }
      stub_method(LoginItem, :hold_state, ->(*) { :live }) do
        stub_method(LoginItem, :status, -> { :loaded }) do
          stub_method(LoginItem, :read, -> { data }) do
            stub_method(LoginItem, :launchctl, ->(*a) { calls << a.first && ["", "", Status.new(true)] }) do
              ok, line, = LoginItem.reensure
              assert ok
              assert_match(/updated for your next login; not reloaded now, since reloading it ends the running tmux server's Local Network access/, line)
              refute_equal "old", File.read(LoginItem.plist_path)
              refute_includes calls, "bootout"
              stub_method(LoginItem, :loaded_current?, ->(*) { :stale }) do
                assert_match(/the file changed and loads at your next login .*reloading it ends the running tmux server's/,
                             CLI.login_item_status_line)
              end
              stub_method(LoginItem, :loaded_current?, ->(*) { :stale }) do
                out, = capture_io { Doctor.doctor_login_item(Config.new) }
                assert_match(/loads at your next login; `switchboard login-item on` reloads it now, but reloading it ends/, out)
                refute_match(/✗ login item: launchd still runs an older copy/, out)
              end
            end
          end
        end
      end
    end

    # ---- the cli ----

    # Value: protects=the hidden probe's one word is the one `doctor --lan` reads (0 sent, 65
    # refused, offline unchecked), and a hung check prints "timeout" and still exits 0;
    # fails_when=the probe prints the outcome name where doctor expects an errno, or a
    # timeout escapes; why_new=doctor's test injects the word, so the two ends are never
    # joined; seam=LanProbe.check stubbed; no_claim=run-shell in a real server
    def test_the_hidden_probe_speaks_doctors_words
      { { "outcome" => "allowed", "errno" => 0 } => "lan-sent",
        { "outcome" => "undecided", "errno" => 65 } => "lan-refused",
        { "outcome" => "offline", "errno" => nil } => "lan-unchecked] offline",
        { "outcome" => "offline", "errno" => Errno::ENETUNREACH::Errno } => "lan-unchecked] offline" }.each do |result, token|
        word = nil
        stub_method(LanProbe, :check, ->(**) { result }) do
          out, = capture_io { assert_equal 0, CLI.lan_probe }
          word = out.strip
        end
        assert_includes doctor_lan(word)[1], "[#{token}", "#{result} printed #{word.inspect}"
      end
      stub_method(LanProbe, :check, ->(**) { raise Timeout::Error }) do
        out, = capture_io { assert_equal 0, CLI.lan_probe }
        assert_equal "timeout", out.strip
      end
    end

    # Value: protects=a plain `switchboard` started while start at login waits on the Local
    # Network prompt warns first (that server would keep the terminal's access) and still goes
    # home; a stale, finished or non-waiting record stays silent; fails_when=the hint never
    # shows, nags after a crashed boot, or blocks the start; why_new=no test calls start;
    # seam=go_home stubbed; no_claim=the race with launchd's job
    def test_a_terminal_start_during_the_lan_wait_warns_first
      homes = 0
      waiting = ->(at, outcome: "starting", lan: "waiting") do
        File.delete(BootStatus.path) if File.exist?(BootStatus.path)
        BootStatus.write("origin" => "login_item", "outcome" => outcome, "at" => at, "lan" => { "outcome" => lan })
        capture_io { CLI.start }[1]
      end
      stub_method(Tmux, :go_home, -> { homes += 1 }) do
        assert_empty capture_io { CLI.start }[1], "no record"
        assert_match(/start at login is still checking Local Network; answer the prompt on this Mac's screen/, waiting.call(Time.now.to_i))
        assert_empty waiting.call(Time.now.to_i - 120), "a boot that died mid-wait"
        assert_empty waiting.call(Time.now.to_i, outcome: "started")
        assert_empty waiting.call(Time.now.to_i, lan: "allowed")
      end
      assert_equal 5, homes
    end

    # Value: protects=conflicting or ineffective launcher flags are refused before anything is
    # written; fails_when=install --no-launcher without --at-login is silently ignored;
    # why_new=new; seam=none; no_claim=none beyond protects
    def test_launcher_flags_are_checked_first
      _out, err = capture_io { assert_equal 2, CLI.install(%w[--no-launcher]) }
      assert_match(/\[unknown-flag\] install's --no-launcher goes with --at-login/, err)
      _out, err = capture_io { assert_equal 2, CLI.login_item(%w[on --launcher --no-launcher]) }
      assert_match(/\[unknown-flag\]/, err)
      refute File.exist?(LoginItem.plist_path)
    end
  end
end
