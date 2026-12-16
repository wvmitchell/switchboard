# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # `o`/`O` over SSH: finding the link (a fake gh on PATH) and handing it to a client (tmux stubbed).
  class OpenLinkTest < SandboxTest
    URL = "https://github.com/o/r/pull/181"
    TTY = "/dev/ttys009"

    def setup
      super
      FileUtils.mkdir_p(path("wt"))
      FileUtils.mkdir_p(path("fake"))
      ENV["PATH"] = "#{path('fake')}:#{ENV['PATH']}"
    end

    def fake_gh(script)
      File.write(path("fake", "gh"), "#!/bin/sh\necho \"$@\" > #{path('gh-args')}; pwd -P > #{path('gh-dir')}\n#{script}\n")
      File.chmod(0o755, path("fake", "gh"))
    end

    def request(kind: "pr", branch: "feat", dir: path("wt")) = OpenLink::Request.new(TTY, 20, dir, kind, branch)

    def find(script, **req)
      fake_gh(script)
      stub_method(OpenLink, :host, -> { "studio" }) { OpenLink.find_url(request(**req)) }
    end

    # --- the worker's arguments ------------------------------------------------

    def test_arguments_the_worker_cant_trust_are_refused
      good = [TTY, "20", "/wt", "pr", "feat"]
      assert OpenLink.parse(good)
      assert OpenLink.parse([TTY, "20", "/wt", "project"])
      [good.first(4), [], ["/etc/x", *good.drop(1)], [TTY, "x", *good.drop(2)], [*good.first(3), "nope"],
       [*good.first(4), "--web"], [*good.first(4), ""], [*good, "more"]].each { |bad| assert_nil OpenLink.parse(bad), bad.inspect }
      _, err = capture_io { assert_equal 2, OpenLink.run([]) }
      assert_includes err, "usage:"
    end

    # --- finding the link ------------------------------------------------------

    def test_each_kind_asks_gh_for_the_link_without_opening_it
      { { kind: "pr" } => "pr view feat --json url -q .url", { kind: "repo" } => "browse --no-browser --branch feat",
        { kind: "repo", branch: nil } => "browse --no-browser", { kind: "project", branch: nil } => "browse --no-browser" }.each do |req, args|
        assert_equal [URL, nil], find("echo #{URL}; echo 'a new release is out' >&2", **req)
        assert_equal args, File.read(path("gh-args")).chomp
        assert_equal File.realpath(path("wt")), File.read(path("gh-dir")).chomp, "gh reads the repo from the row's folder"
      end
    end

    # Value: protects=each failure names its cause and what to do; fails_when=the login remedy, which gh
    # prints on a later line, is lost, or one failure reads as another; why_new=new; seam=none;
    # no_claim=real gh's wording (checked by hand, see CLAUDE.md)
    def test_each_failure_says_what_to_do
      {
        "echo 'no pull requests found for branch \"feat\"' >&2; exit 1" => "no PR for feat",
        "printf 'HTTP 401: Bad credentials\\nTry authenticating with:  gh auth login\\n' >&2; exit 1" =>
          "gh isn't logged in on studio: run `gh auth login` there",
        "printf '\\n  could not resolve host\\nmore\\n' >&2; exit 1" => "`gh pr view feat` failed: could not resolve host",
        "exit 4" => "`gh pr view feat` failed (exit 4)",
        "kill -9 $$" => "`gh pr view feat` failed (killed)",
        "echo 'ftp://x'" => "gh returned no usable link: ftp://x",
        "printf '%s\\n%s\\n' #{URL} #{URL}" => "gh returned no usable link: #{URL}"
      }.each { |script, text| assert_equal [nil, text], find(script), script }
      assert_equal [nil, "`gh browse` failed (exit 1)"], find("exit 1", kind: "repo")
    end

    # Value: protects=gh's own reason survives a C locale; fails_when=a byte-tagged branch is joined with
    # gh's UTF-8 text; why_new=the suite runs in UTF-8; seam=none; no_claim=none beyond protects
    def test_a_branch_from_a_c_locale_joins_ghs_text
      req = OpenLink.parse([TTY, "20", path("wt"), "pr", "caf\u00e9".b])
      fake_gh("echo 'r\u00e9seau' >&2; exit 1")
      assert_equal "`gh pr view caf\u00e9` failed: r\u00e9seau", OpenLink.find_url(req)[1]
    end

    def test_a_missing_gh_and_a_missing_folder_are_told_apart
      ENV["PATH"] = path("fake")
      stub_method(OpenLink, :host, -> { "studio" }) do
        assert_equal [nil, "gh isn't installed on studio: install it, then try again"], OpenLink.find_url(request)
      end
      gone = path("gone")
      assert_equal [nil, "#{gone} is gone: `git worktree prune` clears its row"], OpenLink.find_url(request(dir: gone))
      assert_equal [nil, "#{gone} is gone: remove the project"], OpenLink.find_url(request(dir: gone, kind: "project"))
    end

    def test_a_gh_that_hangs_is_stopped_and_reported
      stopped = []
      fake_gh("exec sleep 30")
      stub_method(ProcessIdentity, :wait_within, ->(*) {}) do
        stub_method(ProcessIdentity, :terminate_group, ->(pid, **) { stopped << pid; Process.kill("KILL", -pid); Process.wait(pid) }) do
          assert_equal [nil, "gh timed out after 15s: try again"], OpenLink.find_url(request)
        end
      end
      assert_equal 1, stopped.size
    end

    # Value: protects=no credentials or control characters on screen, and no good link refused;
    # fails_when=redact decides what a credential is (it reads any later @ as one); why_new=new;
    # seam=none; no_claim=none beyond protects
    def test_credentials_are_refused_and_an_at_sign_in_a_branch_is_not
      at = "https://github.com/o/r/tree/dependabot/npm/@types/node-1"
      login = "sam:tok"
      assert_equal [at, nil], find("echo #{at}", kind: "repo")
      assert_equal [nil, "gh returned no usable link: https://***@github.com/o/r"], find("echo https://#{login}@github.com/o/r")
      assert_equal "`gh pr view feat` failed: bad [31mthing https://***@h/x", find("printf 'bad \\033[31mthing https://#{login}@h/x' >&2; exit 1")[1]
    end

    # --- delivering it ---------------------------------------------------------

    def deliver(client, wrote: :sent, copies: true)
      did = []
      stub_method(Tmux, :client_at, ->(*) { client }) do
        stub_method(Iterm, :send_url, ->(tty, url) { did << [:send, tty, url]; wrote }) do
          stub_method(Tmux, :copy_to, ->(_, url) { did << [:copy, url]; copies }) do
            stub_method(Tmux, :redraw, ->(_) { did << [:redraw] }) { return [OpenLink.deliver(TTY, 20, URL), did] }
          end
        end
      end
    end

    def client(termtype = "iTerm2 3.7.9", width: 200) = Tmux::Client.new(name: TTY, tty: TTY, pid: 20, width: width, features: [], termtype: termtype)

    # Value: protects=the page or the link reaches the person, their clipboard is left alone when the
    # page was sent, and the text claims no more than happened; fails_when=a sent page is copied too,
    # or a failed one isn't; why_new=new; seam=Iterm, Tmux; no_claim=the terminal's own response
    def test_each_terminal_gets_the_best_it_can_take
      send = [:send, TTY, URL]
      assert_equal ["sent to your browser: #{URL}", [send]], deliver(client)
      assert_equal ["sent to your clipboard: #{URL}", [send, [:copy, URL]]], deliver(client, wrote: :unsent)
      assert_equal ["sent to your clipboard: #{URL}", [send, [:redraw], [:copy, URL]]], deliver(client, wrote: :short)
      assert_equal ["sent to your clipboard: #{URL}", [[:copy, URL]]], deliver(client("WezTerm"))
      assert_equal ["open this: #{URL}", [[:copy, URL]]], deliver(client(""), copies: false)
      assert_equal ["open this: #{URL}", [send, [:copy, URL]]], deliver(client, wrote: :unsent, copies: false)
      assert_equal [nil, []], deliver(nil), "the client left"
    end

    # Value: protects=a cut link, which can be a real link to another PR, is never shown; fails_when=
    # width is ignored; why_new=new; seam=none; no_claim=none beyond protects
    def test_a_link_is_shown_whole_or_not_at_all
      full = "sent to your browser: #{URL}"
      text = ->(width, **kw) { OpenLink.message(URL, width, sent: false, copied: false, **kw) }
      assert_equal full, text.(full.length, sent: true)
      assert_equal URL, text.(full.length - 1, sent: true)
      assert_equal "sent to your browser", text.(URL.length - 1, sent: true)
      assert_equal "sent to your clipboard", text.(URL.length - 1, copied: true)
      assert_equal OpenLink::TOO_NARROW, text.(URL.length - 1)
    end

    # --- the whole worker ------------------------------------------------------

    def run_worker(client: self.client)
      shown = []
      code = nil
      _, err = capture_io do
        stub_method(Tmux, :client_at, ->(*) { client }) do
          stub_method(Tmux, :notify_live, ->(text, client:, hold:) { shown << [text, client, hold] }) do
            stub_method(Iterm, :send_url, ->(*) { :sent }) { code = OpenLink.run([TTY, "20", path("wt"), "pr", "feat"]) }
          end
        end
      end
      [code, shown, err]
    end

    def test_a_run_says_its_working_then_what_happened
      fake_gh("echo #{URL}")
      code, shown, err = run_worker
      assert_equal 0, code
      assert_equal [["getting the link…", TTY, OpenLink::PENDING_MS], ["sent to your browser: #{URL}", TTY, OpenLink::HOLD_MS]], shown
      assert_empty err
      assert_operator OpenLink::PENDING_MS, :>, (OpenLink::LOOKUP_SECS + 4) * 1000, "outlasts gh and the time to stop it"
    end

    def test_a_failure_is_shown_and_exits_1
      fake_gh("exit 4")
      code, shown, err = run_worker
      assert_equal [1, "`gh pr view feat` failed (exit 4)"], [code, shown.last[0]]
      assert_equal "#{shown.last[0]}\n", err
    end

    def test_a_client_that_left_is_shown_nothing
      fake_gh("echo #{URL}")
      code, shown, err = run_worker(client: nil)
      assert_equal [1, [], "that terminal has left\n"], [code, shown, err]
    end

    def test_an_unexpected_error_is_shown_not_swallowed
      fake_gh("echo #{URL}")
      stub_method(OpenLink, :deliver, ->(*) { raise ArgumentError, "odd\nmore" }) do
        code, shown, = run_worker
        assert_equal [1, "couldn't get the link: ArgumentError: odd"], [code, shown.last[0]]
      end
    end

    # --- who gets a worker at all ----------------------------------------------

    def test_only_a_client_surely_on_ssh_is_remote
      pressed = client
      stub_method(Processes, :table, -> { :table }) do
        stub_method(Tmux, :acting_client, ->(pane) { pressed if pane == "%1" }) do
          { true => TTY, false => nil, nil => nil }.each do |ssh, want|
            got = stub_method(Processes, :under_sshd?, ->(pid, table) { ssh if [pid, table] == [20, :table] }) { OpenLink.remote_client("%1") }
            want ? assert_equal(want, got&.tty) : assert_nil(got)
          end
          assert_nil OpenLink.remote_client("%2"), "nobody placed at that pane"
        end
      end
    end
  end
end
