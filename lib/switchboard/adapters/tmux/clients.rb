# frozen_string_literal: true

module Switchboard
  # The terminals attached to tmux: which one pressed a key, and reaching just that one.
  module Tmux
    # One attached terminal. `name` is what tmux's -c/-t take; `features` and `termtype` are
    # empty on a tmux too old to report them.
    Client = Struct.new(:name, :tty, :pid, :session, :activity, :control, :width, :features, :termtype, keyword_init: true)
    CLIENT_FORMAT = %w[name tty pid session_id activity control_mode width termfeatures termtype]
                    .map { |f| f == "session_id" ? "\#{session_id}" : "\#{client_#{f}}" }.join("\t").freeze
    LINK_BUFFER = "switchboard-link" # named, so it never displaces what prefix-] pastes

    module_function

    # Every attached client, or nil when tmux can't say.
    def clients
      out = query("list-clients", "-F", CLIENT_FORMAT) or return nil
      parse_client_rows(out)
    end

    def parse_client_rows(out)
      out.lines.filter_map do |line|
        name, tty, pid, session, activity, control, width, features, termtype = line.chomp.split("\t", 9)
        next if tty.to_s.empty? || !pid.to_s.match?(/\A\d+\z/)

        Client.new(name: name, tty: tty, pid: pid.to_i, session: session, activity: activity.to_i, control: control == "1",
                   width: width.to_i, features: features.to_s.split(","), termtype: termtype.to_s)
      end
    end

    # The client whose key just reached `pane`: the last one used on its session. Read it at the
    # keypress, since another client may be newest a moment later. nil whenever that's a guess.
    def acting_client(pane)
      return nil if pane.to_s.empty?

      session, grouped = query("display-message", "-p", "-t", pane, "\#{session_id}\t\#{session_grouped}").to_s.chomp.split("\t", 2)
      return nil unless grouped == "0" # a grouped session's other clients sit on its siblings

      newest_client((clients || []).select { |c| c.session == session })
    end

    # A control-mode client's keys don't move its activity, so beside one nobody can be picked.
    # Activity is in whole seconds, so two can tie.
    def newest_client(list)
      return nil if list.empty? || list.any?(&:control)

      top = list.map(&:activity).max
      newest = list.select { |c| c.activity == top }
      newest.first if newest.size == 1
    end

    # That client as it is now, or nil once it has left. A tty name is reused, so the pid must match.
    def client_at(tty, pid)
      (clients || []).find { |c| c.tty == tty && c.pid == pid }
    end

    # Put `text` on the client's own clipboard. True when tmux sent it; whether the terminal took
    # it can't be known. tmux also exits 0 having sent nothing, so the terminal's feature decides,
    # and -w ignores `set-clipboard off`, which we honour.
    def copy_to(client, text)
      return false unless client.features.include?("clipboard")
      return false if query("show-options", "-sv", "set-clipboard").to_s.strip == "off"

      IO.popen(["tmux", "-u", "load-buffer", "-w", "-b", LINK_BUFFER, "-t", client.name, "-"], "w", err: File::NULL) { |io| io.write(text) }
      $?.success?
    rescue SystemCallError
      false
    end

    def redraw(client) = run("refresh-client", "-t", client.name)
  end
end
