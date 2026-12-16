# frozen_string_literal: true

require_relative "smoke_helper"

module Switchboard
  # `o` over SSH, from the worker on: a real tmux client that says it's iTerm2 and keeps what it's sent.
  class OpenLinkSmokeTest < SmokeCase
    URL = "https://github.com/o/r/pull/7"

    # tmux asks each new client its name (CSI > q); answer as iTerm2 does, and keep everything.
    def start_drain
      @seen = +"".b
      answered = false
      @drain = Thread.new do
        loop do
          @seen << @pty.readpartial(4096).b
          next if answered || !@seen.match?(/\e\[>0?q/n)

          answered = true
          @pty_in.write("\eP>|iTerm2 3.7.9\e\\")
          @pty_in.flush
        end
      rescue StandardError
        nil
      end
    end

    def fake_gh(script)
      FileUtils.mkdir_p(path("fake"))
      File.write(path("fake", "gh"), "#!/bin/sh\n#{script}\n")
      File.chmod(0o755, path("fake", "gh"))
      ENV["PATH"] = "#{path('fake')}:#{ENV['PATH']}"
    end

    def client
      wait_until("tmux learns the client is iTerm2") { Tmux.clients&.any? { |c| Iterm.terminal?(c.termtype) } }
      Tmux.clients.first
    end

    # Value: protects=a page asked for over SSH reaches that terminal, through the real command and a
    # real tmux; fails_when=tmux names the client's fields otherwise, the worker writes elsewhere, or
    # the notice isn't drawn; why_new=stubs can't reach it; seam=none; no_claim=iTerm2 opening the
    # page, or the sshd check (nothing here comes through sshd)
    def test_the_link_reaches_the_client_and_the_status_line
      fake_gh("echo #{URL}")
      c = client
      assert_equal c, Tmux.acting_client(sidebar_pane_ids(HOME).first), "the one client pressed the key"

      assert run_bin(OpenLink::COMMAND, *OpenLink.to_args(c, @project, "pr", "feat"))
      wait_until("the escape code arrives") { @seen.include?(Iterm.open_url(URL).b) }
      wait_until("the status line says so") { @seen.include?("sent to your browser: #{URL}") }
      refute_includes tmux("list-buffers", "-F", fmt("buffer_name")), Tmux::LINK_BUFFER, "a sent page isn't copied too"
    end

    def test_a_failure_is_on_the_status_line
      fake_gh("echo 'no pull requests found for branch \"feat\"' >&2; exit 1")
      refute run_bin(OpenLink::COMMAND, *OpenLink.to_args(client, @project, "pr", "feat"))
      wait_until("the status line says why") { @seen.include?("no PR for feat") }
    end
  end
end
