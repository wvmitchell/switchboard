# frozen_string_literal: true

require_relative "test_helper"
require "pty"
require "io/console"

module Switchboard
  # The escape code that asks iTerm2 to open a URL, written to a throwaway pty, never a real terminal.
  class ItermTest < SandboxTest
    URL = "https://github.com/o/r/pull/181"
    CODE = "\e]1337;OpenURL=:aHR0cHM6Ly9naXRodWIuY29tL28vci9wdWxsLzE4MQ==\a"

    # A terminal that takes `first` bytes of the first write, or raises.
    FakeTty = Struct.new(:first, :writes) do
      def write_nonblock(bytes)
        writes << bytes
        raise IO::EAGAINWaitWritable if first.nil? || (first == :stuck_after && writes.size > 1)
        return 5 if first == :stuck_after

        writes.size == 1 ? [first, bytes.bytesize].min : bytes.bytesize
      end
    end

    # Value: protects=the exact bytes iTerm2 reads; fails_when=the base64 gains newlines (a long URL) or
    # the code loses its end; why_new=new; seam=none; no_claim=iTerm2 opening the page
    def test_the_code_is_one_line_however_long_the_url
      assert_equal CODE, Iterm.open_url(URL)
      refute_includes Iterm.open_url("https://github.com/#{'x' * 300}"), "\n"
    end

    def test_only_iterm2_is_asked
      assert Iterm.terminal?("iTerm2 3.7.10")
      ["", nil, "tmux 3.8a", "WezTerm iTerm2"].each { |t| refute Iterm.terminal?(t) }
    end

    def test_the_whole_code_reaches_the_terminal
      PTY.open do |master, slave|
        slave.raw!
        assert_equal :sent, Iterm.send_url(slave.path, URL)
        assert_equal CODE, master.readpartial(4096)
      end
    end

    # Value: protects=a part-written code can't swallow the screen, and is never resumed into tmux's
    # output; fails_when=the end is left off or the rest is retried; why_new=new; seam=none;
    # no_claim=how iTerm2 treats the stub of a code
    def test_a_short_write_is_ended_not_resumed
      tty = FakeTty.new(5, [])
      assert_equal :short, Iterm.write_once(tty, CODE)
      assert_equal [CODE, "\a"], tty.writes

      assert_equal :short, Iterm.write_once(FakeTty.new(:stuck_after, []), CODE), "even when the end won't go out"
    end

    def test_a_terminal_that_cant_be_written_is_unsent
      assert_raises(IO::EAGAINWaitWritable) { Iterm.write_once(FakeTty.new(nil, []), CODE) } # send_url turns it into :unsent
      stub_method(Iterm, :write_once, ->(*) { raise IO::EAGAINWaitWritable }) do
        PTY.open { |_, slave| assert_equal :unsent, Iterm.send_url(slave.path, URL) }
      end
      assert_equal :unsent, Iterm.send_url(path("gone"), URL)
      File.write(path("a-file"), "")
      assert_equal :unsent, Iterm.send_url(path("a-file"), URL), "not a terminal"
      assert_empty File.read(path("a-file"))
    end

    # Value: protects=never writing to another user's terminal; fails_when=the ownership check goes;
    # why_new=the other refusals don't reach it; seam=none; no_claim=none beyond protects
    def test_a_device_someone_else_owns_is_unsent
      skip "root owns /dev/null" if Process.euid.zero?
      assert_equal :unsent, Iterm.send_url(File::NULL, URL)
    end
  end
end
