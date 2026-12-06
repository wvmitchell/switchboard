# frozen_string_literal: true

require "yaml"
require "fileutils"
require_relative "../support/marker_block"
require_relative "../support/paths"
require_relative "../support/keyed_marker_store"

module Switchboard
  # Switchboard's own project registry — what lets it stand alone, with no
  # emdash (or Conductor) database at runtime. Lives at
  # ~/.config/switchboard/config.yml, created empty by `switchboard install`
  # (or `init`) and grown by the add-project flow.
  class Config
    DEFAULT_PATH = File.expand_path("~/.config/switchboard/config.yml")
    DEFAULT_ROOT = "~/switchboard/worktrees"
    DEFAULT_PROJECTS_ROOT = "~" # where the clone action drops repos

    # Built-in sound name per resting state; the Sound module synthesizes + caches
    # these. Overridable globally or per project via a `sounds:` map.
    DEFAULT_SOUNDS = { "done" => "train", "waiting" => "chime", "alert" => "alert", "failed" => "failed" }.freeze

    # Default tmux key per configurable role (`tmux_keys:` map). The toggle defaults
    # to `s` (switchboard's historical binding); home is unbound by default (nil) —
    # an optional one-key jump the user opts into. nil ⇒ "don't bind this role".
    TMUX_KEY_DEFAULTS = { "toggle" => "s", "home" => nil }.freeze

    # Every top-level key switchboard reads. Anything else at the top level is dead
    # weight — most often a NESTED key (a sidebar action, a sound, a tmux key) that
    # lost its parent/indent when uncommented from the scaffold (e.g. `new_workspace:
    # w` at the margin instead of under `sidebar_keys:`): it parses fine but is never
    # read, so the setting silently does nothing. `doctor` flags these (Doctor.doctor_unknown_keys).
    KNOWN_KEYS = %w[
      worktree_root projects_root base branch_prefix session_command worktree_creation_command
      prune_on_launch auto_rename diff_counts prewarm background_presence resume_on_restart
      remote_link_stale_after update_check sync_session_name count_indicator agent_dispatch
      max_branch_history sidebar_mouse home_tank sounds tmux_keys sidebar_keys projects
    ].freeze

    # Top-level keys switchboard once read and no longer does, with what replaced them. Still
    # unknown (doctor lists them), but with this hint instead of the typo guess.
    RETIRED_KEYS = {
      "agent_state_hooks" => "retired: every new worktree gets switchboard's hooks; " \
                             "`switchboard disable-hooks` opts one worktree out"
    }.freeze

    def self.path
      Paths.set_value("SWITCHBOARD_CONFIG") || DEFAULT_PATH
    end

    def self.exist?
      File.exist?(path)
    end

    # The effective shape of an empty switchboard config — the source of truth that
    # `scaffold`'s template must parse to, and `add_project`'s fresh-file fallback.
    # Fresh hash each call (never a shared mutable constant).
    def self.default_data
      { "worktree_root" => DEFAULT_ROOT, "projects" => [] }
    end

    # The annotated config `scaffold` writes for a fresh install, so the optional
    # knobs are discoverable in the file itself, not just the README. ONLY
    # worktree_root + projects are uncommented, so it parses to exactly default_data
    # (config_test pins this) and the effective config is unchanged; every other knob
    # is a commented example at its default. The comments are stripped the first time
    # add_project rewrites the file via YAML.dump — by then the new user has read them
    # (preserving them would need a comment-aware emitter; out of scope for stdlib).
    SCAFFOLD_TEMPLATE = <<~YAML
      # switchboard config — see the README "Config" section for the full reference.
      # Uncommented keys are active; the commented ones below show every optional knob
      # at its default. Uncomment and edit what you want, then save.
      #
      # NESTED settings (sounds, tmux_keys, sidebar_keys) are a map. Their headers are
      # already active but empty (an empty map changes nothing), so to set one just
      # uncomment the indented line(s) under it — keep the two-space indent so each
      # line stays a child. A child dragged out to the margin becomes a top-level key
      # that switchboard ignores; `switchboard doctor` flags any such stray key.

      worktree_root: "#{DEFAULT_ROOT}"   # where `n` puts new worktrees
      # projects_root: "#{DEFAULT_PROJECTS_ROOT}"        # where `a` / clone drop fetched repos
      # base: origin/main                          # default ref new worktrees branch from
      # branch_prefix: ""                          # new branches become <prefix>/<name>
      # session_command: ""                        # the agent a new workspace runs (e.g. claude --dangerously-skip-permissions); the `n` task is appended for claude/codex, or put {task} where it goes
      # worktree_creation_command: ""              # run ONCE in a NEW worktree, before session_command (e.g. bundle install); sees $SWITCHBOARD_TASK. A list runs its steps in order; `false` on a project turns it off
      # prune_on_launch: true                      # prune orphaned sb/ sessions when landing on home
      # auto_rename: true                          # nudge the agent to rename a placeholder-named workspace once it knows the work
      # background_presence: true                  # nudge the agent to flag background monitors/loops (`switchboard monitoring on`) so the sidebar shows a ∞
      # resume_on_restart: true                    # after quit, a reboot or a crash, opening a workspace resumes its agent's conversation (Claude or Codex) instead of starting a fresh one
      # agent_dispatch: true                       # tell agents `switchboard new` can start another workspace, here or in another project, when you ask
      # diff_counts: true                          # show +adds −dels of each branch vs base on the workspace row
      # count_indicator: true                      # show a half-typed count (the 3 of 3j) in the sidebar footer; false hides it, counts still work
      # max_branch_history: 10                     # how many branch rows a workspace that has held several branches shows; older ones drop off the list, the branches stay
      # prewarm: true                              # keep off-screen sidebars warm so switching sessions doesn't flash a stale tree
      # sidebar_mouse: true                        # with tmux `mouse on`, a click selects a sidebar row and a click on the highlighted one does what ↵ does; false keeps the sidebar out of the mouse
      # home_tank: true                            # home's work pane is an aquarium where each workspace is a creature; false gives a plain shell (then: switchboard reload-sidebars)
      # remote_link_stale_after: 120               # minutes a /remote-control-linked session can sit idle before its ⇅ turns grey; false turns it off
      # update_check: true                        # Homebrew installs: a line under the wordmark when a newer release is out (one git ls-remote every few hours); false never checks
      # sync_session_name: true                    # after a rename, type /rename <name> into the workspace's Claude pane, between turns and while nobody is at it (not focused, untouched for 2 s), so its session (and phone list) shows the workspace name

      # Completion sounds (on by default): a built-in (train / chime / alert / failed,
      # or train_1..3 / chime_1..3), a file path, or a macOS system-sound name. enabled:
      # false mutes all. `alert` is the declared `monitoring notify` cue; `failed` plays
      # when a workspace dispatched with `n` fails to build (✘).
      sounds:
        # enabled: true
        # done: train
        # waiting: chime
        # alert: alert
        # failed: failed

      # Prefix keys switchboard binds. toggle defaults to s; home is unbound unless set.
      # A key is a char, a named key (Space, F1, BSpace), or a C-/M- combo.
      tmux_keys:
        # toggle: s
        # home: S

      # In-sidebar keys, remapped by ACTION -> key (each a single printable character;
      # omit an action to keep its default, shown below). Structural keys are fixed
      # (↵, Esc, Backspace, arrows, ^n/^p) and can't be remapped. `switchboard doctor`
      # flags clashes (two actions on one key -> the later one drops to unbound).
      sidebar_keys:
        # down: j                 # move down
        # up: k                   # move up
        # top: g                  # jump to top
        # bottom: G               # jump to bottom
        # filter: "/"             # search by name
        # add_project: a          # add a project
        # new_workspace: n        # new workspace (task → background build)
        # open_pr: o              # open the row's PR
        # open_repo: O            # open the row's repo
        # rename: r               # rename workspace
        # delete: d               # delete / remove
        # edit_config: e          # edit this config
        # refresh_prs: R          # refresh PR badges
        # toggle_branch_fold: z   # fold / unfold branches
        # toggle_full_header: H   # toggle full header
        # help: "?"               # help overlay
        # quit: q                 # quit all sessions
        # phone_link: p           # show the row's phone link as a QR
        # move_row_down: J        # move the workspace / project down
        # move_row_up: K          # move the workspace / project up
        # go_home: "~"            # go to the home session (quoted: a bare ~ is YAML's null)

      projects: []   # grown by `a` in the sidebar or `switchboard add <name> <path>`
    YAML

    # Write the annotated default config if none exists yet; return the path either
    # way. Never clobbers an existing file (even a malformed/empty one) — callers that
    # want to read or seed it open the real file. Idempotent.
    def self.scaffold
      file = path
      MarkerBlock.atomic_write(file, SCAFFOLD_TEMPLATE) unless File.exist?(file) # atomic, like the other config writes
      file
    end

    # Append a project to the on-disk config, preserving the existing raw
    # structure (unexpanded paths and per-project keys). The single config-write
    # path shared by the CLI `add`/`clone` and the sidebar's add action, so the
    # two never drift. Returns the written entry.
    def self.add_project(name, repo, base = nil, kind: nil)
      file = path
      data = File.exist?(file) ? (YAML.safe_load_file(file) || {}) : default_data
      entry = { "name" => name, "path" => repo }
      entry["base"] = base if base
      entry["kind"] = kind if kind
      (data["projects"] ||= []) << entry
      # Atomic temp+rename (via MarkerBlock, symlink- + mode-aware for a stowed
      # config): a peer sidebar now re-reads config on every rebuild + stats it in
      # warm_fingerprint, so a plain File.write's O_TRUNC window would let a peer
      # read the empty file — valid YAML, so load_error wouldn't catch it — and
      # adopt a zero-project config, blanking its whole tree. Same invariant the
      # marker stores / HookFile / MarkerBlock already hold.
      MarkerBlock.atomic_write(file, YAML.dump(data))
      entry
    end

    # One registry change at a time across every process: a create re-reads the config
    # and re-checks for a clash under it, so two can't both take a name or a folder.
    # Not re-entrant. Nothing shells out to git or the network while holding it.
    def self.with_lock
      dir = KeyedMarkerStore.dir("SWITCHBOARD_CREATION_DIR", "creation")
      FileUtils.mkdir_p(dir)
      File.open(File.join(dir, "registry.lock"), File::RDWR | File::CREAT, 0o644) do |lock|
        lock.flock(File::LOCK_EX)
        yield
      end
    end

    # Drop a project from the on-disk config by name, preserving the rest of the
    # raw structure (other projects' unexpanded paths and per-project keys). The
    # inverse of add_project, and the single config-write path behind the
    # sidebar's `d`-on-a-project and the CLI `remove`, so the two never drift.
    # Reads the file fresh under the registry lock, so a create racing it can't write
    # back a config that still holds the removed project. Returns the removed raw entry,
    # or nil when no project by that name is registered (or there's no config yet).
    def self.remove_project(name)
      with_lock { remove_project_locked(name) }
    end

    def self.remove_project_locked(name)
      file = path
      return nil unless File.exist?(file)

      data = YAML.safe_load_file(file) || {}
      projects = data["projects"]
      return nil unless projects.is_a?(Array)

      # Match by index, not Array#delete(entry): delete removes every element
      # equal to the found hash, so two hand-edited entries with identical
      # content would both vanish on one removal. Drop exactly the first match.
      idx = projects.find_index { |p| p.is_a?(Hash) && p["name"] == name }
      return nil unless idx

      removed = projects.delete_at(idx)
      MarkerBlock.atomic_write(file, YAML.dump(data)) # atomic: peers re-read config mid-write (see add_project)
      removed
    end

    def initialize(file = self.class.path)
      @file = file
      @data = load_data(file)
    end

    # Why this exists rather than the old inline read raising: a malformed
    # config.yml would otherwise crash every consumer (the sidebar, `doctor`, and
    # now the `tmux-bind` keybinding path). Degrade to an empty config and remember
    # the parse error: `doctor` reports it and `install`/`upgrade` exit 1 on it. Valid
    # YAML whose top level isn't a map counts too; a valid file is unaffected.
    attr_reader :load_error, :file

    # The one wording doctor, install and upgrade use for it.
    def load_error_message = load_error && "config failed to parse (#{load_error})"

    def load_data(file)
      return {} unless File.exist?(file)

      data = YAML.safe_load_file(file)
      data = {} if data.nil? # an empty file; `false` (or any other scalar) is not a config
      # Valid YAML can still be no config: a dropped colon reads the file as one string, a
      # leading dash as a list. Either lists no projects (or raises on lookup), so it's broken.
      raise "the top level isn't a map of settings" unless data.is_a?(Hash)

      data
    rescue StandardError => e
      @load_error = e.message
      {}
    end

    # Top-level keys in the loaded config that switchboard doesn't recognize (see
    # KNOWN_KEYS) — for `doctor` to flag. Empty for a clean or default config.
    # Guards a non-Hash top level (a malformed scalar/list) so it degrades to [].
    def unknown_keys
      return [] unless @data.is_a?(Hash)

      @data.keys - KNOWN_KEYS
    end

    # Where `switchboard` puts worktrees it creates: <root>/<project>/<name>.
    def worktree_root
      File.expand_path(@data["worktree_root"] || DEFAULT_ROOT)
    end

    # Where the clone action drops the repos it fetches: <root>/<name>. Kept
    # separate from worktree_root — these are the canonical source checkouts,
    # not the throwaway worktrees.
    def projects_root
      File.expand_path(@data["projects_root"] || DEFAULT_PROJECTS_ROOT)
    end

    # Whether the home sidebar reconciles (prunes orphaned sb/ sessions) on
    # launch, so a deleted/moved/crashed worktree's session doesn't silently
    # survive a relaunch. On by default; set `prune_on_launch: false` to opt out.
    def prune_on_launch?
      @data.fetch("prune_on_launch", true) != false
    end

    # Global agent self-naming switch — ON by default. When on, `AgentHooks.enable` plants a
    # SessionStart instruction (and a Stop backstop) telling a running agent to
    # `switchboard rename` a still-placeholder-named workspace once it understands the
    # work (#92). Now that `n` only ever creates placeholders (#114), the agent naming
    # them is the default that completes deferred naming. Set `auto_rename: false` to
    # opt out — the placeholder then stays until you rename it yourself with `r`.
    def auto_rename?
      @data.fetch("auto_rename", true) != false
    end

    # Resolved auto_rename for a project: an explicit per-project value wins over the
    # global default (mirrors sounds). Boolean by VALUE, not Ruby truthiness — a
    # per-project `false` overrides a global `true`, and vice-versa; absent inherits
    # the global. Reads the already-parsed @data (a malformed config.yml was rescued
    # to {} in load_data, so it inherits default-on — no second parse).
    def auto_rename_for(project_name)
      node = project_auto_rename_node(project_name)
      return node == true unless node.nil?

      auto_rename?
    end

    # Global background-presence switch — ON by default. When on, the agent-state hooks
    # plant a SessionStart instruction telling a running agent to `switchboard monitoring
    # on` if it starts a background monitor / recurring loop, and clear the monitoring
    # marker on session start (a resumed agent re-declares) and session end. Set
    # `background_presence: false` to opt out — the `switchboard monitoring` subcommand
    # still works by hand, but nothing is nudged or auto-cleared on session boundaries.
    def background_presence?
      @data.fetch("background_presence", true) != false
    end

    # Resolved background_presence for a project: an explicit per-project value wins over
    # the global default (mirrors auto_rename). Boolean by VALUE, not truthiness.
    def background_presence_for(project_name)
      node = project_background_presence_node(project_name)
      return node == true unless node.nil?

      background_presence?
    end

    # Global resume switch — ON by default. When on, the agent hooks record each workspace's
    # conversation, and a fresh session for the workspace resumes it. Off records nothing new
    # and resumes nothing; an agent you end is forgotten either way. Anything but `false` is on.
    def resume_on_restart?
      @data.fetch("resume_on_restart", true) != false
    end

    # Resolved resume_on_restart for a project: an explicit per-project value wins over the
    # global default (mirrors background_presence). Boolean by VALUE, not truthiness.
    def resume_on_restart_for(project_name)
      node = project_key(project_name, "resume_on_restart")
      return node != false unless node.nil?

      resume_on_restart?
    end

    # Every `resume_on_restart` value that isn't true or false, as [where, value]: doctor
    # names them (they read as on).
    def resume_on_restart_oddities
      odd = []
      odd << ["resume_on_restart", @data["resume_on_restart"]] if @data.key?("resume_on_restart") && ![true, false].include?(@data["resume_on_restart"])
      projects.each do |p|
        v = project_key(p["name"], "resume_on_restart")
        odd << ["projects: #{p['name']}: resume_on_restart", v] unless v.nil? || [true, false].include?(v)
      end
      odd
    rescue StandardError
      []
    end

    # Global agent-dispatch switch — ON by default. When on, the agent hooks plant a
    # SessionStart instruction saying `switchboard new` can start another workspace (here
    # or in another registered project) when the user asks, separate from the agent's own
    # subagents. `agent_dispatch: false` drops the instruction; the verb still works.
    def agent_dispatch?
      @data.fetch("agent_dispatch", true) != false
    end

    # Resolved agent_dispatch for a project: an explicit per-project value wins over the
    # global default (mirrors auto_rename). Boolean by VALUE, not truthiness.
    def agent_dispatch_for(project_name)
      node = project_key(project_name, "agent_dispatch")
      return node == true unless node.nil?

      agent_dispatch?
    end

    # Whether a rename also renames the workspace's live Claude session (the name its
    # resume picker and the phone's session list show): a detached worker types
    # `/rename <name>` into the agent's pane once it's idle and nobody is at it. On by
    # default; `sync_session_name: false` (global or per project) leaves Claude's own name.
    def sync_session_name?
      @data.fetch("sync_session_name", true) != false
    end

    # Resolved sync_session_name for a project — per-project value wins, by VALUE.
    def sync_session_name_for(project_name)
      node = project_key(project_name, "sync_session_name")
      return node == true unless node.nil?

      sync_session_name?
    end

    # Whether the sidebar shows the +adds −dels diff count on each ws/br row.
    # On by default; `diff_counts: false` hides it AND skips the per-worktree git
    # diff entirely (zero added work, as before #79). Global only — a per-project
    # override is a deliberate non-goal for now (#88).
    def diff_counts?
      @data.fetch("diff_counts", true) != false
    end

    # Whether the sidebar footer shows a pending vim-style count (the 3 of 3j). On by
    # default; `count_indicator: false` hides it, and counts still work. Global only.
    def count_indicator?
      @data.fetch("count_indicator", true) != false
    end

    # Whether a Homebrew install checks for a newer release in the background and
    # shows the "↑ x.y.z available" line under the wordmark (#47). On by default;
    # `update_check: false` stops both the check and the line. Global only.
    def update_check?
      @data.fetch("update_check", true) != false
    end

    # Whether an off-screen sidebar keeps its pane buffer warm (a change-gated,
    # WARM_TTL-bounded background reload+render) so switch-in shows fresh content
    # without the stale-then-snap flash. On by default; `prewarm: false` restores
    # full dormancy (no off-screen work). Global only, like diff_counts.
    def prewarm?
      @data.fetch("prewarm", true) != false
    end

    # Whether the sidebar takes clicks: select a row, open the highlighted one (also needs tmux's `mouse` on).
    # On by default; `sidebar_mouse: false` keeps the sidebar out of mouse reporting, so
    # its text selects natively while tmux's pane clicks keep working. Global only.
    def sidebar_mouse?
      @data.fetch("sidebar_mouse", true) != false
    end

    # Whether home's work pane runs the aquarium (`switchboard tank`) instead of a shell.
    # On by default; `home_tank: false` gives today's shell the next time home's pane is
    # born (reload-sidebars reverts a running tank). Global only.
    def home_tank?
      @data.fetch("home_tank", true) != false
    end

    # The raw value, for doctor's type warning: anything but true/false/absent is
    # treated as true (the `!= false` rule above).
    def home_tank_raw = @data["home_tank"]

    # Seconds a /remote-control-linked session may sit idle before its ⇅ turns grey
    # (a link you likely forgot), or nil when off. Configured in MINUTES (default
    # 120); `false` / 0 turns it off; anything unparseable falls back to the default,
    # like every other knob. Global only.
    REMOTE_LINK_STALE_DEFAULT = 120

    def remote_link_stale_after
      raw = @data.fetch("remote_link_stale_after", REMOTE_LINK_STALE_DEFAULT)
      return nil if raw == false || raw == 0

      # Judged in SECONDS: a finite huge value (1e308) overflows to Infinity at * 60, and
      # the raise from to_i would land in warm_fingerprint and switch prewarm off for good.
      secs = raw * 60 if raw.is_a?(Numeric) && raw.positive?
      secs = REMOTE_LINK_STALE_DEFAULT * 60 unless secs&.finite?
      [secs.to_i, 1].max # a sub-second value would grey every idle link the instant it idles
    end

    # How many branch rows a workspace's history expands to, so a long-lived worktree can't
    # grow a runaway list. Anything but a usable count falls back to the default, and doctor
    # says so: a bad limit would raise on the rebuild path, and `false` would mean no cap.
    # Global only.
    BRANCH_HISTORY_DEFAULT = 10

    def max_branch_history
      raw = raw_max_branch_history
      valid_max_branch_history?(raw) ? raw : BRANCH_HISTORY_DEFAULT
    end

    def raw_max_branch_history = @data["max_branch_history"]

    # Below 2**63: Array#first raises on a count that doesn't fit a C long.
    def valid_max_branch_history?(value)
      value.is_a?(Integer) && value.positive? && value < 2**63
    end

    # Optional prefix for new branches, e.g. "wvmitchell" -> wvmitchell/<name>.
    # Switchboard owns the separator (`[prefix, name].join("/")`), so a trailing
    # slash the user types — "wvmitchell/" — would otherwise build "wvmitchell//<name>",
    # an INVALID git ref that fails every `worktree add` (create) and `branch -m`
    # (rename) silently. Strip surrounding slashes so the prefix is just the prefix.
    def branch_prefix
      prefix = @data["branch_prefix"].to_s.gsub(%r{\A/+|/+\z}, "")
      prefix.empty? ? nil : prefix
    end

    # Default ref new worktrees branch from. Global, overridable per project.
    def base
      b = @data["base"]
      b.to_s.empty? ? "origin/main" : b
    end

    # Command switchboard types into a worktree's window the first time it
    # creates that worktree's tmux session — e.g.
    # "claude --dangerously-skip-permissions". Global default here; each project
    # can override with its own `session_command`. Empty/unset means run nothing
    # (you land in a plain shell, as before). This is the global; per-project
    # resolution happens in `projects` / `session_command_for`.
    def session_command
      cmd = @data["session_command"]
      cmd.to_s.empty? ? nil : cmd
    end

    # The setup script run ONCE in a freshly created worktree, before the agent
    # (#83). Global default here; `worktree_creation_command_for` resolves the
    # per-project override. nil ⇒ run nothing (as before).
    def worktree_creation_command
      setup_script(@data["worktree_creation_command"])
    end

    # Resolved setup script for a project. THREE states, unlike session_command's
    # two — which is why this reads the raw node (like auto_rename_for) instead of
    # riding the `projects` map: that map resolves `value || global`, so it can't
    # tell "no key" from "explicitly off" and a per-project `false` would silently
    # inherit the global and run it anyway.
    #   key absent           ⇒ inherit the global
    #   key set to a value   ⇒ override
    #   key set to false/""  ⇒ OFF (nil), never falling back to the global
    #
    # It deliberately does NOT ride `project_key` (which the other per-project readers
    # do): that helper returns nil for a key set to nil, which here is indistinguishable
    # from the key being absent — so a bare `worktree_creation_command:` (no value, a
    # documented way to say OFF) would silently inherit the global and run it. The
    # `key?` test has to happen HERE, where the absent branch is still reachable.
    def worktree_creation_command_for(name)
      key = "worktree_creation_command"
      node = project_node(name)
      return setup_script(node[key]) if node&.key?(key)

      worktree_creation_command
    end

    # A folder project's setup: its own `worktree_creation_command` only. The global one
    # sets up checkouts, and a folder project's sessions aren't checkouts.
    def folder_setup_for(name)
      key = "worktree_creation_command"
      node = project_node(name)
      node&.key?(key) ? setup_script(node[key]) : nil
    end

    # A setup the user configured but we can't run — a list step YAML read as a map
    # (an unquoted `: `), a number, `true`. Off (absent, `false`, empty) is valid.
    def setup_invalid?(name, folder: false)
      key = "worktree_creation_command"
      node = project_node(name)
      raw = node&.key?(key) ? node[key] : (folder ? nil : @data[key])
      !(raw.nil? || raw == false || raw.is_a?(String) || (raw.is_a?(Array) && raw.all?(String)))
    end

    # Resolved tmux key for a role ("toggle"/"home"): the configured value when it's
    # a usable key token, else the role default (toggle ⇒ "s", home ⇒ nil/unbound).
    # A `home` that resolves equal to the toggle is dropped — one key can't carry two
    # actions, and the toggle wins (doctor surfaces the collision). nil ⇒ leave the
    # role unbound. What `tmux-bind` binds. A `;` written the tmux.conf way (`\;`, `C-\;`)
    # reads as the key itself: tmux records it as `;`, so the escaped spelling would never
    # match what was bound (a drift row that never clears). Installer.run_tmux re-escapes it.
    def tmux_key(role)
      raw = raw_tmux_key(role)
      chosen = valid_tmux_key?(raw) ? raw.strip.sub(/\\;\z/, ";") : TMUX_KEY_DEFAULTS[role]
      return nil if role == "home" && chosen == tmux_key("toggle")

      chosen
    end

    # The raw configured value for a role (unvalidated), or nil. doctor uses this to
    # show "you set X, fell back to Y" when a value doesn't validate.
    def raw_tmux_key(role)
      keys = @data["tmux_keys"]
      keys.is_a?(Hash) ? keys[role] : nil
    end

    # A usable tmux key token: a non-empty String with no whitespace, quotes, or
    # control chars. Non-String YAML scalars (an int/bool/array/hash) are rejected.
    # Deliberately permissive otherwise — the rebind uses an argv array (no shell, so
    # no injection to guard), and tmux itself is the authority on whether a token is a
    # real key. An over-strict allowlist would wrongly reject valid keys (NPage, IC,
    # KP*, Unicode); a token tmux ultimately rejects is caught at bind time instead.
    def valid_tmux_key?(value)
      return false unless value.is_a?(String)

      s = value.strip
      !s.empty? && !s.match?(/['"\s\x00-\x1f]/)
    end

    # The raw configured key for an in-sidebar action (issue #108), or nil when
    # `sidebar_keys:` is absent or doesn't set this action. doctor uses it to show
    # "you set X, fell back to Y". Keyed by the action's string name ("down").
    def raw_sidebar_key(action)
      keys = @data["sidebar_keys"]
      keys.is_a?(Hash) ? keys[action.to_s] : nil
    end

    # A usable in-sidebar key: a single printable ASCII char (0x20-0x7E). Unlike
    # the tmux keys — where tmux is the authority and named keys (NPage, F1) are
    # valid — the sidebar reads raw stdin bytes, so a binding must be exactly one
    # byte it can compare against a keystroke. Requiring printable also RESERVES
    # every structural sequence for free (↵, Esc, arrows, ^N/^P, the pokes are all
    # non-printable), so a remap can never shadow them.
    def valid_sidebar_key?(value)
      value.is_a?(String) && value.bytesize == 1 && value.getbyte(0).between?(0x20, 0x7E)
    end

    def projects
      Array(@data["projects"]).filter_map do |p|
        next unless p["name"] && p["path"]

        {
          "name" => p["name"],
          "path" => File.expand_path(p["path"]),
          "base_ref" => p["base"] || base,
          "kind" => p["kind"] == "folder" ? "folder" : "git",
          # Per-project override, falling back to the global default.
          "session_command" => p["session_command"].to_s.empty? ? session_command : p["session_command"]
        }
      end
    end

    def project(name)
      projects.find { |p| p["name"] == name }
    end

    # Resolved session command for a project (its override, else the global
    # default, else nil) — what Tmux.go runs once on session creation.
    def session_command_for(name)
      p = project(name)
      p ? p["session_command"] : session_command
    end

    # Resolved sound spec for a project reaching `state` (:done/:waiting), or nil
    # when sounds are off for it. Resolution mirrors session_command: a per-project
    # `sounds` override, else the global `sounds` map, else the built-in default.
    # The returned string is a name or path; the Sound module turns it into a file.
    # Per-state keys are override-or-inherit only (absent/empty -> inherit, never
    # mute) — muting is exclusively `enabled: false` (or `sounds: false`), so a
    # falsy YAML value can't silently behave differently from an empty one.
    def sound_for(project_name, state)
      return nil unless sounds_enabled?(project_name)

      key = state.to_s
      present(project_sounds(project_name)[key]) || present(global_sounds[key]) || DEFAULT_SOUNDS[key]
    end

    # Sounds on by default; a per-project setting wins over the global one, and
    # either can mute via `enabled: false` or a bare `sounds: false`.
    def sounds_enabled?(project_name = nil)
      node = project_sounds_node(project_name)
      unless node.nil?
        return false if node == false
        return node["enabled"] != false if node.is_a?(Hash) && node.key?("enabled")
      end

      glob = @data["sounds"]
      return false if glob == false

      glob.is_a?(Hash) && glob.key?("enabled") ? glob["enabled"] != false : true
    end

    private

    # A String (one line or a whole multi-line script) or a list of steps ⇒ one
    # script; anything else ⇒ nil. Deliberately NOT line-split: the caller hands
    # this to `sh -ec` as a single argument, so an if/loop/heredoc has to survive
    # verbatim. Splicing it into a `&&` chain instead would corrupt it —
    # "if [ -f x ]; then\n cp x .\nfi" becomes "if [ -f x ]; then && cp x . && fi",
    # and a trailing "# comment" would swallow whatever we appended after it.
    # A list with a non-String entry is rejected WHOLESALE (nil, no setup): a
    # partial setup is worse than none — and the launcher fails that build
    # (`setup_invalid?`) rather than start the agent with no setup at all. `false` is
    # the config's disable idiom (`sounds: false`), and must not become the shell
    # builtin `false`, which exits 1 and would block the agent forever.
    def setup_script(value)
      steps = Array(value)
      return nil unless steps.all?(String)

      script = steps.join("\n")
      script.strip.empty? ? nil : script
    end

    # nil unless `v` is a non-empty string — so an absent/blank per-state value
    # falls through to the next source rather than muting.
    def present(v)
      s = v.to_s.strip
      s.empty? ? nil : s
    end

    # The raw `projects` entry for `name`, or nil.
    def project_node(name)
      return nil unless name

      Array(@data["projects"]).find { |e| e.is_a?(Hash) && e["name"] == name }
    end

    # A project's raw value for `key`, or nil when the project doesn't set the key
    # at all — so the caller falls back to the global. nil (absent) and false (set
    # to off) stay distinct, which is the whole point.
    def project_key(name, key)
      node = project_node(name)
      node&.key?(key) ? node[key] : nil
    end

    def global_sounds
      @data["sounds"].is_a?(Hash) ? @data["sounds"] : {}
    end

    def project_sounds(name)
      node = project_sounds_node(name)
      node.is_a?(Hash) ? node : {}
    end

    # The raw `sounds` node for a project: a Hash, `false`, or nil when the
    # project has no `sounds` key at all (the three cases sounds_enabled? splits).
    def project_sounds_node(name)
      project_key(name, "sounds")
    end

    # The project's raw `auto_rename` value, or nil when the project doesn't set the
    # key (so auto_rename_for falls back to the global). nil vs false are distinct.
    def project_auto_rename_node(name)
      project_key(name, "auto_rename")
    end

    # The project's raw `background_presence` value, or nil when unset (falls back to the
    # global). nil vs false are distinct, like project_auto_rename_node.
    def project_background_presence_node(name)
      project_key(name, "background_presence")
    end
  end
end
