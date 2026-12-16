# frozen_string_literal: true

module Switchboard
  # iTerm2's escape code for opening a URL on the machine iTerm2 runs on, which over SSH is the
  # one you're sitting at. iTerm2 asks first (once per site, if you let it remember) and never
  # answers, so a sent code says nothing about whether the page opened.
  module Iterm
    module_function

    def terminal?(termtype) = termtype.to_s.start_with?("iTerm2")

    def open_url(url) = "\e]1337;OpenURL=:#{[url].pack('m0')}\a"

    # Straight to the client's terminal: tmux passes an escape code on only with an option that's
    # off by default, and then to every client showing the pane.
    # :sent, :short (part of it went out) or :unsent.
    def send_url(tty, url)
      File.open(tty, File::WRONLY | File::NOCTTY | File::NONBLOCK) do |io|
        stat = io.stat
        stat.chardev? && stat.owned? ? write_once(io, open_url(url)) : :unsent
      end
    rescue SystemCallError, IOError
      :unsent
    end

    # One write, never resumed: tmux writes here too, and could land in the middle. A part-written
    # code would swallow the screen until something ends it, so try once to end it.
    def write_once(io, code)
      return :sent if io.write_nonblock(code) == code.bytesize

      begin
        io.write_nonblock("\a")
      rescue SystemCallError
        nil
      end
      :short
    end
  end
end
