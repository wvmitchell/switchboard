# frozen_string_literal: true

require "json"
require "shellwords"
require "securerandom"

module Switchboard
  # Resuming a workspace's agent conversation in a fresh session, Claude or Codex: what the
  # hooks record (ResumeRecord), the command that resumes it, whether a workspace may resume
  # and why not, and the check that a launched resume came up.
  #
  # The conversation is pinned by id rather than "the latest in this folder" (`claude
  # --continue`, `codex resume --last`): headless runs (`codex exec`, `claude -p`) land in the
  # same folders and would win "latest", and "an agent you ended stays ended" needs a record
  # per workspace anyway.
  module Resume
    # Sent to a resumed session that was running a background monitor or loop. Claude
    # restores only fixed-interval crons on resume and Codex's loop lived in a turn, so the
    # agent decides whether its loop is still scheduled.
    CARRY_ON = "Switchboard restarted and resumed this session. You were running a background " \
               "monitor or recurring loop here before the restart. If it isn't still scheduled, " \
               "pick it back up where you left off."

    # What else a resumed agent is told, by what the restart cut short. Each is one sentence
    # after RESUMED, so a monitor that was also mid-turn gets one message.
    RESUMED = "Switchboard restarted and resumed this session."
    INTERRUPTED = {
      "turn" => "It restarted while you were in the middle of a turn, so that turn was cut off. " \
                "Check where you got to and carry on.",
      "waiting" => "It restarted while you were waiting for the user to approve something, so that " \
                   "request was lost. Ask again; don't go ahead without the approval.",
      "background" => "Background work you had started (a background agent or shell) was still running " \
                      "and was stopped by the restart. Check what it was doing and restart it if it's still needed."
    }.freeze
    LOOP = "You were running a background monitor or recurring loop here before the restart. " \
           "If it isn't still scheduled, pick it back up where you left off."

    # Claude SessionEnd reasons that mean the session was killed, not ended by the user:
    # only these keep the record. `other` is a killed pane, tmux server or SIGTERM (checked
    # live on 2.1.337). Anything unrecognized deletes, so a new reason can only fail toward a
    # fresh start, never a resurrected conversation.
    CLAUDE_KILLED = %w[other].freeze
    # Every reason Claude is known to send, for doctor's canary. `resume` ends the conversation
    # `/resume` switches away from; the one it opens records itself at its SessionStart.
    CLAUDE_REASONS = %w[clear logout prompt_input_exit bypass_permissions_disabled other resume].freeze

    # Codex flags that take a value, so the word after them is never a subcommand.
    CODEX_VALUE_FLAGS = %w[-m --model -p --profile -s --sandbox -a --ask-for-approval -c --config -C --cd
                           -i --image --local-provider --enable --disable --add-dir].freeze
    CODEX_HEADLESS = %w[exec e review].freeze
    # Claude flags that already pick a conversation, or don't open one we can resume.
    CLAUDE_CONFLICTS = %w[-p --print --session-id --fork-session -c --continue -r --resume --from-pr].freeze

    LAUNCH_CHECK_AFTER = 10 # seconds before the launch check looks at the pane

    module_function

    # ---- writers (the agent's hooks and `switchboard monitoring`) ----

    # SessionStart: record the conversation this agent is in. Only an interactive agent in a
    # pane of the workspace's own session counts; headless runs (`codex exec`, `claude -p`,
    # review tools) in the same folder never touch the record.
    def session_start(config, wt, payload)
      return unless config.resume_on_restart_for(wt.project)

      id = payload["session_id"]
      return unless id.is_a?(String) && id.match?(ResumeRecord::ID)

      agent = agent_process or return
      return unless in_workspace_session?(wt, agent[:pid])

      fields = {
        "agent" => agent[:agent], "session_id" => id, "pid" => agent[:pid], "proc_start" => agent[:proc_start],
        "transcript" => real_file(payload["transcript_path"]), "cwd" => Paths.real_or_self(hook_cwd(payload, wt)),
        "generation" => generation(wt.path), "rc" => agent[:rc] == true, "at" => Time.now.to_i
      }
      ResumeRecord.update(wt.path) do |cur|
        same = cur && cur["agent"] == fields["agent"] && cur["session_id"] == id
        # A switch to another conversation drops `monitoring`: the carry-on prompt belongs to
        # the loop the old one ran. A SessionStart for the recorded id proves the resume came up.
        fields.merge("monitoring" => same && cur["monitoring"] == true, "attempts" => [], "failed" => false)
      end
    rescue StandardError
      nil
    end

    # SessionEnd: the user ended this agent, so it doesn't come back. Matched on the event's own
    # session id, so the end of some other conversation in the folder leaves the record. Runs
    # whatever `resume_on_restart` says: switching it off must not let an ended conversation
    # come back when it's switched on again.
    def session_end(wt, payload)
      id = payload["session_id"]
      return unless id.is_a?(String)

      ResumeRecord.update(wt.path) do |cur|
        next :keep unless cur && cur["session_id"] == id

        note_unknown_reason(payload["reason"]) if cur["agent"] == "claude"
        next :keep if cur["agent"] == "claude" && CLAUDE_KILLED.include?(payload["reason"])

        nil # Codex sends SessionEnd only for /quit, Ctrl-C and Ctrl-D: a kill sends none
      end
    rescue StandardError
      nil
    end

    # The last Claude SessionEnd reason we didn't know, for doctor: a new kill reason would
    # make every killed session forget its conversation, and nothing else would say so.
    def canary_file = File.join(KeyedMarkerStore.dir("SWITCHBOARD_RESUME_CANARY_DIR", "resume-canary"), "claude-end-reason")

    def note_unknown_reason(reason)
      return if CLAUDE_REASONS.include?(reason)

      KeyedMarkerStore.write(File.dirname(canary_file), File.basename(canary_file), reason.to_s[0, 60].gsub(/[^\w.-]/, "?"))
    end

    # The last reason Claude sent that switchboard didn't know, until a release learns it.
    def unknown_reason
      reason = File.read(canary_file).strip
      reason unless CLAUDE_REASONS.include?(reason)
    rescue StandardError
      nil
    end

    # `switchboard monitoring on` from the agent itself: its next resume gets the carry-on prompt.
    def monitoring_on(path)
      me = agent_process or return
      ResumeRecord.update(path) do |cur|
        next :keep unless cur && cur["agent"] == me[:agent] && same_process?(cur, me)

        cur.merge("monitoring" => true)
      end
    rescue StandardError
      nil
    end

    def monitoring_off(path)
      ResumeRecord.update(path) { |cur| cur && cur["monitoring"] ? cur.merge("monitoring" => false) : :keep }
    rescue StandardError
      nil
    end

    # The sidebar's Claude session read, per workspace: keep each Claude record's `rc` in step
    # with its own session's bridge (Remote Control toggled mid-conversation).
    def refresh_rc(sessions)
      (sessions || {}).each do |path, recs|
        rec = ResumeRecord.read(path)
        next unless rec && rec["agent"] == "claude"

        live = recs.find { |r| r[:session_id] == rec["session_id"] } or next
        rc = RemoteLink.linked?(live)
        next if rec["rc"] == rc

        ResumeRecord.update(path) { |cur| cur && cur["session_id"] == rec["session_id"] ? cur.merge("rc" => rc) : :keep }
      end
    rescue StandardError
      nil
    end

    # ---- the resume command ----

    # [command, nil] to resume, or [nil, reason] for a fresh start. `session_command` is the
    # project's. The user's settings (profile, sandbox, approvals, env) travel with the
    # resume; a command we can't extend safely is a fresh start, never a bare resume that
    # drops them.
    def command(rec, session_command)
      want = rec["agent"]
      words = parse(session_command)
      if words.nil? || words[:program] != want
        # The project runs another agent (or none we can read): this workspace's conversation
        # has no project settings to keep.
        return [nil, :command_not_plain] if words && words[:program].nil? && !session_command.to_s.strip.empty?

        return [bare(rec), nil]
      end
      return [nil, :command_not_plain] unless Creator.appendable?(session_command)

      args = words[:args]
      case want
      when "claude"
        return [nil, :command_not_plain] if args.any? { |a| CLAUDE_CONFLICTS.include?(a.split("=", 2).first) }

        extra = []
        # Before --resume: --remote-control takes an optional name and would swallow the prompt.
        extra << "--remote-control" if rec["rc"] && !args.any? { |a| %w[--remote-control --rc].include?(a.split("=", 2).first) }
        extra += ["--resume", rec["session_id"]]
      else
        return [nil, :command_not_plain] if codex_subcommand(args)

        extra = nil
      end
      prompt = [prompt_for(rec)].compact
      line = if want == "claude"
               words[:prefix] + [words[:program_word]] + args + extra + prompt
             else
               words[:prefix] + [words[:program_word], "resume", rec["session_id"]] + args + prompt
             end
      [join(line), nil]
    end

    # Words made only of the plain characters appendable? allows go as typed (`VAR=v` keeps
    # its `=`); anything else is escaped.
    def join(words)
      words.map { |w| w.match?(%r{\A[\w@%+=:,./-]+\z}) ? w : Shellwords.escape(w) }.join(" ")
    end

    # The one message a resumed agent gets, or nil when there's nothing to tell it.
    def prompt_for(rec)
      cut = Array(rec["interrupted"]) & INTERRUPTED.keys
      return rec["monitoring"] ? CARRY_ON : nil if cut.empty?

      [RESUMED, *cut.map { |k| INTERRUPTED[k] }, (LOOP if rec["monitoring"])].compact.join(" ")
    end

    def bare(rec)
      prompt = [prompt_for(rec)].compact
      argv = rec["agent"] == "claude" ? ["claude", *("--remote-control" if rec["rc"]), "--resume", rec["session_id"]] : ["codex", "resume", rec["session_id"]]
      join(argv + prompt)
    end

    # { prefix: [env words], program_word:, program:, args: } or nil when it can't be split.
    def parse(cmd)
      return nil unless cmd.is_a?(String) && !cmd.strip.empty?

      words = Shellwords.split(cmd)
      prefix = []
      prefix << words.shift while words.first && (words.first == "env" || words.first.match?(/\A\w+=/))
      return { prefix: prefix, program_word: nil, program: nil, args: [] } if words.empty?

      word = words.shift
      { prefix: prefix, program_word: word, program: File.basename(word), args: words }
    rescue ArgumentError
      nil
    end

    # The first positional word in Codex's args, when it's a subcommand (exec, resume, …).
    # A prompt is positional too, so only a word that names a subcommand counts.
    def codex_subcommand(args)
      skip = false
      args.each do |a|
        if skip
          skip = false
          next
        end
        if a.start_with?("-")
          skip = CODEX_VALUE_FLAGS.include?(a)
          next
        end
        return a if CODEX_HEADLESS.include?(a) || %w[resume fork apply login logout mcp app-server completion sandbox debug cloud].include?(a)

        return nil
      end
      nil
    end

    # ---- whether a workspace resumes ----

    # [command, nil] when opening this workspace should resume its conversation, else
    # [nil, reason] (reasons are the codes doctor and the sidebar show).
    def for_open(config, wt)
      return [nil, :no_record] unless (rec = ResumeRecord.read(wt.path))
      return [nil, :opted_out] unless config.resume_on_restart_for(wt.project)
      return [nil, :resume_failed] if rec["failed"]
      return [nil, :worktree_changed] unless rec["generation"] == generation(wt.path)
      return [nil, :transcript_gone] unless File.file?(rec["transcript"])

      case ProcessIdentity.identity(rec["pid"], rec["proc_start"])
      when :same then return [nil, :agent_alive]
      when :unknown then return [nil, :agent_unknown]
      end
      # `q` notes what it cut short; after a crash, the dots' files are still on disk to say.
      rec = rec.merge("interrupted" => cut_short(wt)) unless rec.key?("interrupted")
      cmd, reason = command(rec, config.session_command_for(wt.project))
      [cmd && in_cwd(cmd, rec, wt), reason]
    rescue StandardError
      [nil, :no_record]
    end

    # A workspace's session opens at its root, but agents key a conversation by the folder they
    # ran in, so one started in a subfolder resumes from there.
    def in_cwd(cmd, rec, wt)
      root = Paths.real_or_self(wt.path)
      cwd = rec["cwd"]
      return cmd if cwd == root || !cwd.start_with?("#{root}/") || !File.directory?(cwd)

      "cd #{Shellwords.escape(cwd)} && #{cmd}"
    end

    # The line doctor and the sidebar show for a reason code.
    REASONS = {
      no_record: "no conversation recorded",
      opted_out: "resume_on_restart is off",
      resume_failed: "the last two resumes didn't come up",
      worktree_changed: "the worktree was recreated since",
      transcript_gone: "its conversation file is gone",
      agent_alive: "its agent is still running",
      agent_unknown: "can't tell whether its agent is still running",
      command_not_plain: "session_command can't be extended to resume"
    }.freeze

    def code(reason) = reason.to_s.tr("_", "-")
    def describe(reason) = "[#{code(reason)}] #{REASONS.fetch(reason, reason.to_s)}"

    # [workspace, reason] for every recorded conversation that won't resume when its workspace
    # opens, for doctor. Only reasons the user can act on.
    def blocked(config)
      Model.new(config, with_dirty: false).projects.flat_map(&:worktrees).reject(&:primary).filter_map do |wt|
        next unless ResumeRecord.read(wt.path)

        cmd, reason = for_open(config, wt)
        [wt, reason] if cmd.nil? && %i[resume_failed worktree_changed transcript_gone command_not_plain].include?(reason)
      end
    rescue StandardError
      []
    end

    # ---- after a launch ----

    # Note a launch, then have a detached checker look at the pane once it has had time to
    # come up. Returns the attempt id.
    def launched(path)
      attempt = SecureRandom.hex(6)
      ResumeRecord.update(path) do |cur|
        next :keep unless cur

        cur.merge("attempts" => (cur["attempts"] || []).last(FAILED_KEEP) + [{ "id" => attempt, "at" => Time.now.to_i }],
                  "resumed" => true)
      end
      spawn_check(path, attempt)
      attempt
    rescue StandardError
      nil
    end
    FAILED_KEEP = 4

    def spawn_check(path, attempt)
      bin = ENV["SWITCHBOARD_BIN"] or return

      Process.detach(Process.spawn(bin, "resume-check", path, attempt, pgroup: true,
                                   in: File::NULL, out: File::NULL, err: File::NULL))
    rescue SystemCallError
      nil
    end

    # The launch check (`switchboard resume-check`): is the agent running in the workspace's
    # session? An unprompted Codex sends no SessionStart, so the pane is the evidence, not a
    # hook. Two attempts in a row that didn't come up mark the record failed, so it stops
    # retrying until the agent starts there again.
    def check_launch(wt, attempt, wait: LAUNCH_CHECK_AFTER)
      sleep wait
      rec = ResumeRecord.read(wt.path) or return
      name = Tmux.session_for(wt) or return
      up = agent_in_session?(name, rec["agent"])
      return if up.nil? # tmux or ps couldn't say: no evidence either way

      ResumeRecord.update(wt.path) do |cur|
        next :keep unless cur && cur["session_id"] == rec["session_id"]

        attempts = (cur["attempts"] || []).map { |a| a["id"] == attempt ? a.merge("outcome" => up ? "up" : "down") : a }
        recent = attempts.reverse.take_while { |a| a["outcome"] != "up" }.select { |a| a["outcome"] == "down" }
        cur.merge("attempts" => attempts, "failed" => recent.size >= ResumeRecord::FAILED_AFTER)
      end
    end

    # A resumed agent that was never prompted sends no SessionStart, and Codex sends no
    # SessionEnd for its /quit either (checked live, 0.174.0): when the pane is back at a
    # shell, the user ended it. Called from the sidebar's scan for its workspaces.
    def clear_ended_resumes(wts)
      wts.each do |wt|
        rec = ResumeRecord.read(wt.path)
        next unless rec && rec["resumed"]
        next unless (rec["attempts"] || []).last&.dig("outcome") == "up"

        name = Tmux.session_for(wt) or next
        next unless agent_in_session?(name, rec["agent"]) == false

        ResumeRecord.update(wt.path) { |cur| cur && cur["session_id"] == rec["session_id"] && cur["resumed"] ? nil : :keep }
      end
    rescue StandardError
      nil
    end

    # What a restart cut short in the workspace, from its agent's last hook report (mid-turn,
    # or waiting on an approval) and its background work: the Claude sessions' status when
    # `sessions` (a ClaudeSessions.scan) is given, else a held ◷ chime, which only `q` clears.
    def cut_short(wt, sessions: nil)
      cut = { thinking: "turn", waiting: "waiting" }.fetch(AgentState.new.last_report(wt.path), nil)
      background = if sessions
                     Array(sessions.fetch(wt.path, nil)).any? { |r| ClaudeSessions::OFFSTAGE_STATUSES.include?(r[:status]) }
                   else
                     OffstageHold.held([wt.path]).any?
                   end
      [cut, ("background" if background)].compact
    rescue StandardError
      []
    end

    # Before `q` kills the sessions: note on each record what it's about to cut short.
    def note_cut_short(running, sessions)
      running.each do |wt|
        cut = cut_short(wt, sessions: sessions || {})
        ResumeRecord.update(wt.path) { |cur| cur ? cur.merge("interrupted" => cut) : :keep }
      end
    end

    # ---- process evidence ----

    # The agent this process runs under: Claude through its sessions file (interactive only),
    # else the nearest `codex` ancestor that isn't a headless subcommand. nil when neither.
    def agent_process
      if (c = ClaudeSessions.ancestor)
        return nil unless c[:kind] == ClaudeSessions::INTERACTIVE

        return { agent: "claude", pid: c[:pid], proc_start: c[:proc_start], rc: RemoteLink.linked?(c), session_id: c[:session_id] }
      end
      x = ancestor_named("codex") or return nil
      return nil if codex_subcommand(x[:args]) && !%w[resume fork].include?(codex_subcommand(x[:args]))

      start = ProcessIdentity.start_of(x[:pid])
      start.empty? ? nil : { agent: "codex", pid: x[:pid], proc_start: start, rc: false }
    end

    def same_process?(rec, me)
      rec["pid"] == me[:pid] && rec["proc_start"] == me[:proc_start]
    end

    # The nearest ancestor whose program is `name` (node-wrapped installs included), as
    # { pid:, args: }, or nil when `ps` fails or none matches.
    def ancestor_named(name, pid = Process.ppid, depth: 10)
      depth.times do
        return nil unless pid.is_a?(Integer) && pid > 1

        out = IO.popen(["ps", "-o", "ppid=,args=", "-p", pid.to_s], err: File::NULL, &:read).to_s.strip
        ppid, args = out.split(/\s+/, 2)
        return nil unless ppid.to_s.match?(/\A\d+\z/)

        words = args.to_s.split
        i = words.first(2).index { |w| File.basename(w) == name }
        return { pid: pid, args: words.drop(i + 1) } if i

        pid = ppid.to_i
      end
      nil
    rescue StandardError
      nil
    end

    # Does the agent at `pid` run on a terminal of the workspace's own session?
    def in_workspace_session?(wt, pid)
      name = Tmux.session_for(wt) or return false
      tty = IO.popen(["ps", "-o", "tty=", "-p", pid.to_s], err: File::NULL, &:read).to_s.strip
      return false if tty.empty? || tty.start_with?("?")

      (Tmux.session_pane_ttys(name) || []).any? { |t| File.basename(t) == File.basename(tty) }
    rescue StandardError
      false
    end

    # true when a pane of the session (its sidebar aside) runs `agent`, false when none does,
    # nil when tmux or ps couldn't say.
    def agent_in_session?(name, agent)
      panes = Tmux.session_panes(name) or return nil
      roots = panes.reject { |p| p[:sidebar] }.map { |p| p[:pid] }
      table = process_table or return nil
      seen = roots.dup
      until seen.empty?
        pid = seen.shift
        info = table[pid]
        return true if info && info[:args].first(2).any? { |w| File.basename(w) == agent }

        seen.concat(table.select { |_, v| v[:ppid] == pid }.keys)
      end
      false
    end

    # { pid => { ppid:, args: } } for every process, or nil.
    def process_table
      out = IO.popen(["ps", "-A", "-o", "pid=,ppid=,args="], err: File::NULL, &:read)
      return nil unless $?&.success?

      out.each_line.each_with_object({}) do |line, h|
        pid, ppid, args = line.strip.split(/\s+/, 3)
        h[pid.to_i] = { ppid: ppid.to_i, args: args.to_s.split } if pid
      end
    rescue StandardError
      nil
    end

    # Which incarnation of the worktree this is: git deletes a linked worktree's admin dir
    # with it, so one recreated at the same path has a new one. Read-only (a stat).
    def generation(path)
      admin = Git.admin_dir(path) or return nil
      st = File.stat(admin)
      born = st.respond_to?(:birthtime) ? (st.birthtime.to_i rescue nil) : nil
      "#{st.ino}-#{born || st.ctime.to_i}"
    rescue StandardError
      nil
    end

    def real_file(path)
      path.is_a?(String) && !path.empty? ? Paths.real_or_self(path) : nil
    end

    def hook_cwd(payload, wt)
      cwd = payload["cwd"]
      cwd.is_a?(String) && !cwd.empty? ? cwd : wt.path
    end
  end
end
