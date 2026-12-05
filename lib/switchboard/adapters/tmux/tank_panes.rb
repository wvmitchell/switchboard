# frozen_string_literal: true

module Switchboard
  # The home tank's pane: its tags, and whether it's on screen. "Tagged" means
  # @sb_tank is set, and a tagged pane whose @sb_tank pid is a live child of the pane's
  # process is running the tank itself, so it holds no work.
  module Tmux
    TANK_TITLE = "sb-tank"
    TANK_OPTIONS = %w[@sb_tank @sb_tank_bin @sb_tank_still @sb_tank_respawn].freeze

    module_function

    # Home's work-pane command: an argv, or nil for a plain shell. Tmux (adapters) can't
    # read the config (state), so lib/switchboard.rb wires this to HomeTank.command;
    # tests leave it unset, which keeps today's shell.
    def home_work_command=(source)
      @home_work_command = source
    end

    def home_work_argv = @home_work_command&.call

    # On screen, zoom-aware: true, false, or nil when tmux didn't answer (the server is
    # gone). A pane behind another pane's zoom counts as hidden.
    def pane_shown?(pane)
      out = query("display-message", "-p", "-t", pane,
                  "#\{window_active},#\{session_attached},#\{window_zoomed_flag},#\{pane_active}")
      return nil unless out

      active, attached, zoomed, pane_active = out.strip.split(",")
      active == "1" && attached.to_i.positive? && !(zoomed == "1" && pane_active != "1")
    end

    def pane_option(pane, name)
      out = query("show-options", "-p", "-q", "-v", "-t", pane, name)
      out && !out.strip.empty? ? out.strip : nil
    end

    def set_pane_option(pane, name, value) = run("set-option", "-p", "-t", pane, name, value.to_s)

    # A new tank starts fresh: a still frame its predecessor flagged (pane options
    # survive respawn-pane) is no longer true.
    def tag_tank(pane, pid:, bin:)
      run("set-option", "-p", "-u", "-t", pane, "@sb_tank_still")
      set_pane_option(pane, "@sb_tank", pid)
      set_pane_option(pane, "@sb_tank_bin", bin) if bin
      run("select-pane", "-t", pane, "-T", TANK_TITLE)
    end

    # tmux keeps pane options and the title across respawn-pane, so anything that
    # replaces or ends the tank clears them all.
    def untag_tank(pane)
      TANK_OPTIONS.each { |o| run("set-option", "-p", "-u", "-t", pane, o) }
      run("select-pane", "-t", pane, "-T", "")
    end

    # [pane_pid, tank pid, title] for a pane, or nil.
    def tank_facts(pane)
      out = query("display-message", "-p", "-t", pane, "#\{pane_pid}\t#\{pane_title}") or return nil
      pane_pid, title = out.chomp.split("\t", 2)
      [pane_pid.to_i, pane_option(pane, "@sb_tank").to_i, title.to_s]
    end

    def live_tank?(pane)
      pane_pid, tank_pid, title = tank_facts(pane)
      return false unless pane_pid&.positive? && tank_pid.positive? && title == TANK_TITLE

      parent_pid(tank_pid) == pane_pid
    end

    def parent_pid(pid)
      out = IO.popen(["ps", "-o", "ppid=", "-p", pid.to_s], err: File::NULL, &:read)
      $?.success? ? out.strip.to_i : nil
    rescue SystemCallError
      nil
    end
  end
end
