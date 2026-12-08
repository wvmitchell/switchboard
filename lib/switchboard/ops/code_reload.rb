# frozen_string_literal: true

require "json"
require "shellwords"
require "tempfile"
require_relative "../adapters/latest_release"
require_relative "../root"
require_relative "../support/stable_path"

module Switchboard
  # A running sidebar swapping in new code without a restart (#48). The sidebar execs
  # its own SWITCHBOARD_BIN in place — same pid, pty and pane — and hands the few
  # per-process things worth keeping (cursor, the agent-edge baseline) to the new image
  # in one env var. Everything else is already on disk by design.
  #
  # Cross-version contract: newer code must accept every older payload. An absent one is a
  # cold start (a launch); one that won't decode is a blank resume, still a reload.
  module CodeReload
    module_function

    RESUME_ENV = "SWITCHBOARD_SIDEBAR_RESUME"
    SPREAD_ENV = "SWITCHBOARD_RELOAD_SPREAD" # tests and smoke runs set 0
    TAG = "@sb_reload"   # pane option: this pane's sidebar pid, so a sender knows it can take the signal
    FAILED_TAG = "@sb_reload_failed" # pane option: the root a reload couldn't switch to, or the bin when it wouldn't resolve (doctor, the next reload)
    CAPS_TAG = "@sb_caps" # pane option: "<sidebar pid>:names" while this pane runs code that reads stored names (Rename.stale_peers)
    CAPS = "names"
    # pane option: this sidebar's pid while it runs code that leaves folder projects alone. Its
    # own option, not a CAPS token: older readers compare @sb_caps exactly.
    FOLDERS_TAG = "@sb_folders"
    SIGNAL = "USR1"
    SPREAD = 30          # seconds an off-screen sidebar may wait, so a fleet doesn't boot + rescan at once
    PREFLIGHT_SECS = 3
    CURSOR_FIELDS = %w[kind project path branch].freeze # a row's identity across the exec
    PAYLOAD_MAX = 64 * 1024
    VERSION = 1
    STATES = %w[thinking done waiting].freeze
    CHECK_SINCE = "0.59.0" # the first release with `sidebar --check`
    VERSION_LINE = /\Aswitchboard (\d+\.\d+\.\d+)\s*\z/

    # The install this process loaded (see Switchboard::ROOT): a keg's realpath under Homebrew,
    # the checkout otherwise, captured at require time before any upgrade moves opt/.
    LOADED_ROOT = ROOT

    # Does SWITCHBOARD_BIN now resolve to different code than we loaded? Only a Homebrew
    # upgrade moves it (opt/ points at a new keg); a clone's root never changes, so this
    # is inert there. A stat or two, no subprocess. Unknown ⇒ false.
    def stale?(bin = ENV["SWITCHBOARD_BIN"])
      root = current_root(bin) or return false
      root != LOADED_ROOT
    end

    def current_root(bin = ENV["SWITCHBOARD_BIN"])
      real = real_bin(bin) or return nil
      root_of(real)
    end

    def root_of(real) = File.expand_path("../..", real)

    # The file SWITCHBOARD_BIN resolves to right now (a keg's bin under Homebrew), or nil. A
    # keg path goes through its opt/ twin first: an image that booted while opt/ was missing
    # kept the keg path, and would otherwise never follow another upgrade.
    def real_bin(bin = ENV["SWITCHBOARD_BIN"])
      return nil if bin.nil? || bin.empty?

      File.realpath(StablePath.resolve(bin))
    rescue SystemCallError
      nil
    end

    # :ok, :failed or :timeout: does `<bin> <args>` (default `version`) exit 0 within the
    # bound? exec only fails safe when the exec call itself fails; new code that raises while
    # loading would kill the pane. A sidebar's own reload checks `sidebar --check` with its
    # payload, which proves the new code can construct a sidebar and apply that payload. Run
    # in the env the exec will
    # use (SB_REEXEC cleared, else a system-Ruby re-exec is skipped and a working binary reads
    # as broken), with stdio off the pane (stdout only to `out`): it keeps the pane as its
    # controlling tty, so nothing it does may read keys or paint.
    def preflight(bin, *args, env: {}, secs: PREFLIGHT_SECS, out: File::NULL)
      args = ["version"] if args.empty?
      pid = Process.spawn({ "SB_REEXEC" => nil }.merge(env), bin, *args,
                          in: File::NULL, out: out, err: File::NULL, pgroup: true)
      status = ProcessIdentity.wait_within(pid, secs)
      return status.success? ? :ok : :failed if status

      ProcessIdentity.terminate_group(pid)
      :timeout
    rescue SystemCallError
      :failed
    end

    # Reload every sidebar on this tmux server (`upgrade` / `reload-sidebars`). A tagged
    # one gets the signal and swaps code itself, keeping its state — tagged meaning the pane
    # tag is the pane's pid, or a child of it (a shell like fish that doesn't exec its
    # command). An untagged one (older than 0.59, or tmux < 3.0) is respawned by its own
    # start command — but only when that binary passes `restartable` (once per distinct
    # binary): a respawn kills the old process first, so a broken or deleted checkout would
    # leave the window without a sidebar. Those stay running and are counted, and so are a
    # signal that failed (the sidebar closed after the listing) and, among the sidebars asked
    # again, those a previous reload couldn't switch. nil off a server.
    def reload_all
      targets = sidebar_reload_targets or return nil
      counts = { signaled: 0, respawned: 0, left: 0, unreached: 0, failed: 0 }
      marker = encode
      checked = Hash.new { |memo, bin| memo[bin] = restartable(bin, marker) }
      parents = parent_pids(targets.filter_map(&:tag_pid))
      # Signal first: a pid read from the listing must be signaled before the seconds of
      # restart checks below, or a sidebar that exits meanwhile could have its pid reused by
      # another process of yours, which SIGUSR1 would quit.
      restarts = []
      targets.each do |t|
        signal_pid = t.tagged ? t.pid : (t.tag_pid if t.tag_pid && parents[t.tag_pid] == t.pid)
        if t.between
          counts[:signaled] += 1 # mid-exec from another reload: already on its way
          counts[:failed] += 1 if t.failed
        elsif signal_pid
          asked = signal_sidebar(signal_pid) # false: it closed after the listing (EPERM means its pid is someone else's now)
          counts[asked ? :signaled : :unreached] += 1
          counts[:failed] += 1 if asked && t.failed # "asked again" only when it was
        else
          restarts << t
        end
      end
      restarts.each do |t|
        if t.bin && (real = checked[t.bin]) && same_reload_target?(t) &&
              start_file(t.bin) == real && # a link that moved since the check: leave it
              respawn_sidebar(t, marker)
          counts[:respawned] += 1
        else
          counts[:left] += 1
        end
      end
      counts
    end

    # The file a restart of `bin` would run, if it's safe to: nil unless it resolves, prints
    # its version, and — 0.59+, the releases with `sidebar --check` — builds a sidebar from
    # `marker`. Older ones get `version` only: they'd run `sidebar --check` as a full hidden
    # sidebar (a home one prunes). Both runs use the one resolved file, so a brew relink
    # between them can't hand the check to an older keg. The check runs in this process's
    # env, which can resolve a different config, or (a clone's `env ruby`) a different Ruby,
    # than the tmux server the pane restarts in.
    def restartable(bin, marker)
      real = start_file(bin) or return nil
      return nil unless File.file?(real) && File.executable?(real)

      version = version_of(real) or return nil # an exit 0 that isn't ours: don't kill-first on it
      return real if LatestRelease.compare(version, CHECK_SINCE).negative?

      preflight(real, "sidebar", "--check", env: { RESUME_ENV => marker }) == :ok ? real : nil
    end

    # The file a respawn of `bin` execs, or nil. Unlike real_bin, no opt/ rewrite: tmux reruns
    # the pane's own command, so a keg path runs that keg even after an upgrade. Absolute only:
    # a relative one resolves against the pane's cwd and PATH, not ours.
    def start_file(bin)
      return nil unless bin.to_s.start_with?("/")

      File.realpath(bin)
    rescue SystemCallError
      nil
    end

    # "0.60.5" from `<bin> version`, or nil when it fails or prints anything else.
    def version_of(bin)
      Tempfile.create("sb-version") do |out|
        next nil unless preflight(bin, out: out) == :ok

        out.rewind
        out.read.to_s.scrub[VERSION_LINE, 1]
      end
    rescue SystemCallError
      nil
    end

    # [[:ok | :note, line], ...] for reload_all's counts; empty with no sidebars. A signaled
    # sidebar is only asked: it tests the new code itself, and records a failure for next time.
    def describe(counts)
      done = []
      done << "#{counts[:signaled]} asked to reload in place" if counts[:signaled].positive?
      done << "#{counts[:respawned]} restarted" if counts[:respawned].positive?
      lines = done.empty? ? [] : [[:ok, "sidebars: #{done.join(', ')}"]]
      if (left = counts[:left]).positive?
        lines << [:note, "#{left} sidebar#{'s' unless left == 1} left running old code: couldn't restart " \
                         "#{left == 1 ? 'it' : 'them'} safely (switchboard missing, won't start or just moved, or not a plain `switchboard sidebar`)"]
      end
      if (unreached = counts.fetch(:unreached, 0)).positive?
        lines << [:note, "#{unreached} sidebar#{'s' unless unreached == 1} closed before the reload reached #{unreached == 1 ? 'it' : 'them'}"]
      end
      if (failed = counts.fetch(:failed, 0)).positive?
        lines << [:note, "#{failed} sidebar#{'s' unless failed == 1} failed to reload last time (asked again now) — " \
                         "`switchboard doctor` lists any still on old code"]
      end
      lines
    end

    # 0..SPREAD seconds (SWITCHBOARD_RELOAD_SPREAD overrides the bound).
    def spread_delay(rng = Random)
      bound = Float(ENV.fetch(SPREAD_ENV, SPREAD), exception: false) || SPREAD
      bound.positive? ? rng.rand * bound : 0.0
    end

    # Never raises and never exceeds what decode accepts: a name that isn't valid UTF-8 (git
    # branch names can be any bytes) is scrubbed, since JSON.generate would raise on it and the
    # whole fleet reloads at once; past PAYLOAD_MAX the baseline is dropped, keeping the cursor,
    # and so is announce: an empty notify cursor on an announcing first scan would re-ring
    # every alert.
    def encode(cursor: nil, offset: 0, hook_states: {}, notify: {}, announce: false, answered: {})
      data = { "v" => VERSION, "cursor" => cursor&.transform_values { |v| v && utf8(v) }, "offset" => offset,
               "hook_states" => hook_states.to_h { |k, v| [utf8(k), v.to_s] },
               "notify" => notify.to_h { |k, t| [utf8(k), [t.to_i, t.nsec]] }, "announce" => announce,
               "answered" => answered.to_h { |k, (ino, t)| [utf8(k), [ino, [t.to_i, t.nsec]]] } }
      raw = JSON.generate(data)
      return raw if raw.bytesize <= PAYLOAD_MAX

      JSON.generate(data.merge("hook_states" => {}, "notify" => {}, "answered" => {}, "announce" => false))
    end

    def utf8(value)
      value.to_s.dup.force_encoding(Encoding::UTF_8).scrub
    end

    # A payload that was handed over but couldn't be read is still a reload, not a launch.
    BLANK = { cursor: nil, offset: 0, hook_states: {}, notify: {}, announce: false, answered: {} }.freeze

    # The payload as a symbol-keyed hash, or nil for anything not worth trusting (absent,
    # oversized, unparseable, an unknown version). Fields are filtered one by one, so a
    # bad entry drops only itself.
    def decode(raw)
      return nil if raw.nil? || raw.empty? || raw.bytesize > PAYLOAD_MAX

      data = JSON.parse(raw)
      return nil unless data.is_a?(Hash) && data["v"] == VERSION

      { cursor: cursor_from(data["cursor"]),
        offset: data["offset"].is_a?(Integer) && data["offset"] >= 0 ? data["offset"] : 0,
        hook_states: (data["hook_states"].is_a?(Hash) ? data["hook_states"] : {})
          .select { |k, v| k.is_a?(String) && STATES.include?(v) }.transform_values(&:to_sym),
        notify: (data["notify"].is_a?(Hash) ? data["notify"] : {})
          .filter_map { |k, v| [k, mtime_from(v)] if k.is_a?(String) && mtime_from(v) }.to_h,
        announce: data["announce"] == true,
        answered: (data["answered"].is_a?(Hash) ? data["answered"] : {})
          .filter_map { |k, v| [k, report_from(v)] if k.is_a?(String) && report_from(v) }.to_h }
    rescue JSON::ParserError, EncodingError
      nil
    end

    # Read and REMOVE the payload, so nothing this process spawns inherits it. nil only when
    # none was handed over (a launch); an unreadable one is BLANK, so a reload still skips the
    # clear and the launch-time prune.
    def take_resume(env = ENV)
      return nil unless env.key?(RESUME_ENV)

      decode(env.delete(RESUME_ENV)) || BLANK
    end

    def cursor_from(value)
      return nil unless value.is_a?(Hash)

      cursor = value.slice(*CURSOR_FIELDS)
      cursor.values.all? { |v| v.nil? || v.is_a?(String) } && cursor["kind"].is_a?(String) ? cursor : nil
    end

    # An answered hook report, [inode, [seconds, nanoseconds]] (AgentState#last_hook_reports).
    def report_from(value)
      ino, time = value
      return nil unless value.is_a?(Array) && value.size == 2 && ino.is_a?(Integer)

      (mtime = mtime_from(time)) && [ino, mtime]
    end

    # A notify cursor is a marker mtime, carried as exact [seconds, nanoseconds]: a float
    # can come back a hair early, and then the alert it already rang would ring again.
    def mtime_from(value)
      sec, nsec = value
      return nil unless value.is_a?(Array) && value.size == 2 && sec.is_a?(Integer) && nsec.is_a?(Integer)

      Time.at(sec, nsec, :nsec)
    rescue ArgumentError, RangeError
      nil
    end

    # --- the panes a reload reaches ---

    # Our pid on our own pane (TAG): a sender signals only a pane whose tag is
    # its pane_pid (or a child of it), so a pane respawned or recycled since, or a sidebar
    # older than 0.59 (no tag; the signal's default action would kill it), is never
    # signaled. A new image's real pid also clears an earlier failed reload's flag: this is
    # new code. The old code's re-tag after a failed exec (and any retry of it) passes
    # clear_failed: false; a retry keeps the clear_failed of the tag it retries.
    # Whether the tag landed, so the sidebar can retry one that didn't.
    def tag_sidebar_pane(pane, value, clear_failed: true)
      return false unless pane

      args = ["set-option", "-p", "-t", pane, TAG, value.to_s]
      args += [";", "set-option", "-p", "-u", "-t", pane, FAILED_TAG] if clear_failed && value.to_s != "0"
      # Advertise what this code reads, and clear it before an exec (value 0): only code that
      # understands stored names sets it again, so a reload into an older binary leaves it off.
      args += if value.to_s == "0"
                [";", "set-option", "-p", "-u", "-t", pane, CAPS_TAG, ";", "set-option", "-p", "-u", "-t", pane, FOLDERS_TAG]
              else
                [";", "set-option", "-p", "-t", pane, CAPS_TAG, "#{value}:#{CAPS}",
                 ";", "set-option", "-p", "-t", pane, FOLDERS_TAG, value.to_s]
              end
      Tmux.run(*args) == true
    end

    # A reload this pane's sidebar couldn't make (doctor and the next reload report it).
    def flag_failed_reload(pane, root)
      return unless pane

      Tmux.run("set-option", "-p", "-t", pane, FAILED_TAG, root.to_s)
    end

    ReloadTarget = Struct.new(:pane, :pid, :tag, :tagged, :between, :tag_pid, :failed, :bin, :caps, :folders, keyword_init: true) do
      # Runs code that reads stored names: the advertised pid is this sidebar's own tag.
      def names? = !between && tag.match?(/\A[1-9]\d*\z/) && caps == "#{tag}:#{CAPS}"

      # Runs code that knows folder projects (0.86.1 and later), the same way.
      def folders? = !between && tag.match?(/\A[1-9]\d*\z/) && folders == tag
    end

    # The sidebar panes still running code that would misread a folder project (asking git
    # about its folder): [] when none, nil when tmux couldn't say.
    def folder_blind_panes
      targets = sidebar_reload_targets
      # Only "no server at all" means no sidebar runs; a server whose panes couldn't be
      # listed, or tmux that couldn't be asked, could be running any (nil refuses).
      return (Tmux.sessions_strict == [] ? [] : nil) if targets.nil?

      targets.reject(&:folders?).map(&:pane)
    end

    # Every sidebar pane, split by whether it can reload itself. nil off a server.
    def sidebar_reload_targets
      out = Tmux.query("list-panes", "-a", "-F",
                       "\#{pane_id}\t\#{pane_pid}\t\#{#{TAG}}\t\#{#{FAILED_TAG}}\t" \
                       "\#{pane_dead}\t\#{pane_title}\t\#{#{CAPS_TAG}}\t\#{#{FOLDERS_TAG}}\t\#{pane_start_command}")
      out && parse_reload_targets(out)
    end

    # Pure: the rows of that list-panes. `between` is a sidebar mid-exec (its tag reads 0
    # until the new image is up): it's reloading already, and a respawn would kill the boot.
    # `tag_pid` is a tag that isn't the pane's pid: a sidebar under a shell that didn't exec
    # it, if that pid's parent turns out to be the pane (the caller checks, in one ps). A dead
    # pane (remain-on-exit) is skipped: its pid may already belong to something else.
    def parse_reload_targets(raw)
      raw.to_s.lines.filter_map do |line|
        id, pid, tag, failed, dead, title, caps, folders, command = line.chomp.split("\t", 9)
        next unless id && dead != "1" && title.to_s.strip == Tmux::SIDEBAR_TITLE && pid.to_s.match?(/\A\d+\z/)

        other = tag.to_s.match?(/\A[1-9]\d*\z/) && tag != pid ? tag.to_i : nil
        ReloadTarget.new(pane: id, pid: pid.to_i, tag: tag.to_s, tagged: tag == pid, between: tag == "0", tag_pid: other,
                         failed: !failed.to_s.empty?, bin: start_bin(command), caps: caps.to_s, folders: folders.to_s)
      end
    end

    # The binary a sidebar pane was started with, or nil unless the command has exactly the
    # shape spawn_sidebar writes (`<…/switchboard> sidebar`): any program can title its pane
    # sb-sidebar, and a respawn kills whatever runs there.
    def start_bin(command)
      bin, verb, *rest = Shellwords.split(command.to_s)
      bin if verb == "sidebar" && rest.empty? && File.basename(bin.to_s) == "switchboard"
    rescue ArgumentError
      nil
    end

    # { pid => parent pid } for the live ones among `pids`, in one ps.
    def parent_pids(pids)
      return {} if pids.empty?

      out = IO.popen(["ps", "-o", "pid=,ppid=", "-p", pids.join(",")], err: File::NULL, &:read)
      out.to_s.lines.filter_map do |line|
        pid, ppid = line.split
        [pid.to_i, ppid.to_i] if pid.to_s.match?(/\A\d+\z/) && ppid.to_s.match?(/\A\d+\z/)
      end.to_h
    rescue SystemCallError
      {}
    end

    def signal_sidebar(pid)
      Process.kill(SIGNAL, pid)
      true
    rescue SystemCallError
      false
    end

    # Is the pane still what the listing saw? The preflights between the listing and a respawn
    # take time, and `respawn-pane -k` kills whatever runs there now (an editor, or a sidebar
    # that tagged itself meanwhile and should be signaled instead).
    def same_reload_target?(target)
      out = Tmux.query("display-message", "-p", "-t", target.pane,
                       "\#{pane_pid}\t\#{#{TAG}}\t\#{pane_dead}\t\#{pane_title}\t\#{pane_start_command}")
      return false unless out

      pid, tag, dead, title, command = out.chomp.split("\t", 5)
      dead != "1" && title.to_s.strip == Tmux::SIDEBAR_TITLE && pid.to_i == target.pid &&
        tag.to_s == target.tag.to_s && start_bin(command) == target.bin # any tag change (a sidebar tagging itself) aborts
    end

    # Restart a pane by rerunning ITS OWN start command (no command given), so a
    # checkout's sidebar stays on its checkout. The resume marker makes the new process
    # skip its clear and pace its first warm paint. tmux < 3.0 has no -e: retry without.
    def respawn_sidebar(target, marker)
      ok = Tmux.run("respawn-pane", "-k", "-e", "#{RESUME_ENV}=#{marker}", "-t", target.pane)
      ok || Tmux.run("respawn-pane", "-k", "-t", target.pane)
    end
  end
end
