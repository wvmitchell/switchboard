# frozen_string_literal: true

require "socket"
require "tempfile"

module Switchboard
  # `o` and `O` pressed over SSH: open the page on the machine you're sitting at, not this one.
  # The sidebar picks the client at the keypress and spawns a worker, which asks gh for the link
  # and hands it to that client: iTerm2 opens it, other terminals get it on the clipboard or on
  # screen. Anyone local, or anyone we can't place, gets plain gh in the sidebar's Actions.
  module OpenLink
    COMMAND = "open-link-worker"
    KINDS = %w[pr repo project].freeze # project: the repo, from a project header
    LOOKUP_SECS = 15
    HOLD_MS = 10_000 # long enough to read a link and click it
    PENDING_MS = (LOOKUP_SECS + 5) * 1000 # past the lookup and killing it, so the wait never looks idle
    PENDING = "getting the link…"
    TOO_NARROW = "window too narrow for the link: widen it, then try again"
    SPAWN_FAILED = "couldn't start the link worker: run `switchboard doctor`"
    URL = %r{\Ahttps?://[[:graph:]]+\z}
    USERINFO = %r{\Ahttps?://[^/?#]*@} # only the host part: a branch in the path may hold an @

    Request = Struct.new(:tty, :pid, :dir, :kind, :branch)

    module_function

    # The client that pressed the key, when it's surely on SSH; nil = gh can open the page here.
    def remote_client(pane)
      client = Tmux.acting_client(pane)
      client if client && Processes.under_sshd?(client.pid, Processes.table)
    end

    # True when the worker started.
    def spawn_worker(client, dir, kind, branch = nil)
      bin = ENV["SWITCHBOARD_BIN"] or return false
      Process.detach(Process.spawn(bin, COMMAND, *to_args(client, dir, kind, branch),
                                   pgroup: true, in: File::NULL, out: File::NULL, err: File::NULL))
      true
    rescue SystemCallError
      false
    end

    # to_args and parse are the worker's whole interface: change them together.
    def to_args(client, dir, kind, branch = nil) = [client.tty, client.pid.to_s, dir, kind, branch].compact

    def parse(args)
      args = args.map { |a| a.dup.force_encoding(Encoding::UTF_8) } # a C-locale ARGV won't join gh's text
      tty, pid, dir, kind, branch = args
      return nil unless args.size.between?(4, 5) && tty.start_with?("/dev/") && pid.match?(/\A\d+\z/) && KINDS.include?(kind)
      return nil if branch ? branch.empty? || branch.start_with?("-") : kind == "pr" # a dash-led name would be a gh flag

      Request.new(tty, pid.to_i, dir, kind, branch)
    end

    # The worker: 0 when the link reached the client, 1 when it didn't (the same text on stderr),
    # 2 for arguments it can't read.
    def run(args)
      req = parse(args)
      unless req
        warn "usage: switchboard #{COMMAND} <tty> <pid> <folder> pr <branch> | repo [<branch>] | project"
        return 2
      end
      show(req, PENDING, PENDING_MS)
      url, problem = find_url(req)
      return fail_with(req, problem) unless url

      text = deliver(req.tty, req.pid, url) or return fail_with(req, "that terminal has left")
      show(req, text)
      0
    rescue StandardError => e
      fail_with(req, "couldn't get the link: #{e.class}: #{first_line(e.message)}")
    end

    def fail_with(req, text)
      show(req, text)
      warn text
      1
    end

    def show(req, text, hold = HOLD_MS)
      client = Tmux.client_at(req.tty, req.pid)
      Tmux.notify_live(text, client: client.name, hold: hold) if client
    end

    # --- finding the link ------------------------------------------------------

    # [url, nil] or [nil, what to tell the person].
    def find_url(req)
      return [nil, gone(req)] unless File.directory?(req.dir)

      args = gh_args(req)
      out, err, status = gh(args, req.dir)
      return [nil, "gh timed out after #{LOOKUP_SECS}s: try again"] unless status
      return [nil, gh_problem(req, args, err, status)] unless status.success?

      url = out.strip
      return [url, nil] if url.match?(URL) && !url.match?(USERINFO)

      [nil, "gh returned no usable link: #{first_line(out)}"]
    rescue Errno::ENOENT
      [nil, "gh isn't installed on #{host}: install it, then try again"]
    end

    def gh_args(req)
      return ["pr", "view", req.branch, "--json", "url", "-q", ".url"] if req.kind == "pr"

      ["browse", "--no-browser", *(["--branch", req.branch] if req.branch)]
    end

    # gh's stdout, stderr and status; no status when it ran past LOOKUP_SECS. To files, not
    # pipes: one could fill and stall gh before it's read.
    def gh(args, dir)
      Tempfile.create("sb-gh-out") do |out|
        Tempfile.create("sb-gh-err") do |err|
          pid = Process.spawn({ "GH_PROMPT_DISABLED" => "1" }, "gh", *args, chdir: dir, in: File::NULL, out: out, err: err, pgroup: true)
          status = ProcessIdentity.wait_within(pid, LOOKUP_SECS)
          ProcessIdentity.terminate_group(pid) unless status
          return [utf8(File.read(out.path)), utf8(File.read(err.path)), status]
        end
      end
    end

    def gh_problem(req, args, err, status)
      return "no PR for #{req.branch}" if req.kind == "pr" && err.start_with?("no pull requests found")
      return "gh isn't logged in on #{host}: run `gh auth login` there" if err.include?("gh auth login")

      ran = "`gh #{args.first(req.kind == 'pr' ? 3 : 1).join(' ')}` failed"
      why = first_line(err)
      return "#{ran}: #{why}" unless why.empty?

      "#{ran} (#{status.signaled? ? 'killed' : "exit #{status.exitstatus}"})"
    end

    # Git lists a worktree whose folder is gone until it's pruned, so its row stays.
    def gone(req)
      req.kind == "project" ? "#{req.dir} is gone: remove the project" : "#{req.dir} is gone: `git worktree prune` clears its row"
    end

    # --- delivering it ---------------------------------------------------------

    # Hand a URL to one attached terminal; knows nothing of gh or PRs. Returns the text to show
    # there, or nil when the terminal has left.
    def deliver(tty, pid, url)
      client = Tmux.client_at(tty, pid) or return nil
      result = Iterm.terminal?(client.termtype) ? Iterm.send_url(client.tty, url) : :unsent
      Tmux.redraw(client) if result == :short
      # Not after a sent code: copying would replace what you had copied for nothing.
      copied = result != :sent && Tmux.copy_to(client, url)
      message(url, client.width, sent: result == :sent, copied: copied)
    end

    # "sent", never "opened" or "copied": no terminal says. tmux cuts a message at the client's
    # width, and a cut link can be a real link to another PR, so it's shown whole or not at all.
    def message(url, width, sent:, copied:)
      lead = if sent then "sent to your browser"
             elsif copied then "sent to your clipboard"
             end
      ["#{lead || 'open this'}: #{url}", url].find { |text| text.length <= width } || lead || TOO_NARROW
    end

    # --- text ------------------------------------------------------------------

    def host = Socket.gethostname.sub(/\.local\z/, "")

    def utf8(text) = text.to_s.dup.force_encoding(Encoding::UTF_8).scrub("?")

    # What gh said, as safe to show: one line, no credentials, no control characters. The line
    # is picked first, because redact drops the breaks between them.
    def first_line(text) = Registrar.redact(utf8(text).lines.map(&:strip).find { |l| !l.empty? })
  end
end
