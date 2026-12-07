# frozen_string_literal: true

require "rbconfig"
require "shellwords"
require "tmpdir"
require "etc"
require_relative "../../lib/switchboard/support/process_identity"

module Switchboard
  # bin/test's parallel mode (`-j N`): one child `bin/test <file>` per test file, from a
  # largest-first queue over N workers, so a slow file never strands a worker. Separate
  # processes, never threads: SandboxTest rewrites the process-wide ENV and stub_method
  # patches shared modules, so two tests in one process can't run at once.
  #
  # The pure pieces (argv grammar, verdicts, summary sums, rerun lines) are module
  # functions tested directly; `run` owns the process pool. Loaded before any test file,
  # so it must never require test_helper (its minitest/autorun would run an empty suite).
  module TestRunner
    module_function

    TEST_DIR = File.expand_path("..", __dir__)
    BIN = File.expand_path("../../bin/test", __dir__)
    MAX_BARE_JOBS = 8
    RUN_ALONE = "# bin/test: run alone"
    # minitest options whose next argument is a value, never a test file.
    VALUE_OPTS = %w[-n --name -i --include -e --exclude -s --seed -S --skip].freeze
    FILTER_OPTS = %w[-n --name -i --include -e --exclude].freeze
    SUMMARY = /\A(\d+) runs, (\d+) assertions, (\d+) failures, (\d+) errors, (\d+) skips(?:, \d+ warnings)?\z/
    # Every line minitest prints for a filter that matches nothing (5.x and 6.x alike).
    MISS_LINE = Regexp.union(/\ANothing ran for filter: /, /\ADid you mean\?/, /\A\s+[\w?!=]+\z/, /\ARun options: /,
                             /\A# Running:\z/, /\AFinished in /, SUMMARY, /\A\s*\z/)
    # A TERM or HUP has nobody at the keyboard to press Ctrl-C again; KILL after this.
    KILL_AFTER = Float(ENV.fetch("BIN_TEST_KILL_AFTER", "10"))

    USAGE = <<~TXT
      usage: bin/test [files...] [minitest flags]
             bin/test -j [N] [files...] [minitest flags]

        bin/test                        the whole suite, serially, in one process
        bin/test test/config_test.rb    one file (or several)
        bin/test --seed 123 -n /x/      minitest flags pass straight through
        bin/test -j 4                   the suite split across 4 processes, one per file
                                        (bare -j: one per core, at most #{MAX_BARE_JOBS})
    TXT

    Error = Class.new(StandardError)

    # The argv grammar. Returns { mode: :serial | :parallel | :help, jobs:, files:, flags:,
    # seed:, filtered:, verbose: } or raises Error with a one-line message (a usage error).
    def parse(argv, env = ENV)
      out = { mode: :serial, jobs: nil, files: [], flags: [], seed: nil, filtered: false, verbose: false }
      args = argv.dup
      until args.empty?
        a = args.shift
        case a
        when "-h", "--help" then out[:mode] = :help
        when "-j", "--jobs"
          out[:jobs] = args.first&.match?(/\A[+-]?\d+\z/) ? positive(args.shift, a) : :bare
        when /\A-j(.+)\z/ then out[:jobs] = positive(Regexp.last_match(1), "-j", attached: true)
        when /\A--jobs=(.*)\z/ then out[:jobs] = positive(Regexp.last_match(1), "--jobs", attached: true)
        when *VALUE_OPTS
          value = args.shift
          raise Error, "#{a} needs a value" if value.nil?
          seed_or_flag(out, a, value)
        when /\A(--seed|--name|--include|--exclude|--skip)=(.*)\z/m then seed_or_flag(out, Regexp.last_match(1), Regexp.last_match(2))
        when /\A-s(\d+)\z/ then out[:seed] = Regexp.last_match(1)
        when /\A-[nie]./ # attached form, -n/x/
          out[:flags] << a
          out[:filtered] = true
        when /_test\.rb\z/ then out[:files] << a
        else
          out[:verbose] = true if %w[-v --verbose].include?(a)
          out[:flags] << a
        end
      end
      out[:seed] ||= env["SEED"] if env["SEED"].to_s.match?(/\A\d+\z/)
      out[:mode] = :parallel if out[:mode] == :serial && out[:jobs]
      out
    end

    def positive(text, flag, attached: false)
      return Integer(text, 10) if text.match?(/\A\d+\z/) && Integer(text, 10).positive?

      shown = attached ? "#{flag}#{flag.start_with?('--') ? '=' : ''}#{text}" : "#{flag} #{text}"
      raise Error, "#{flag} needs a positive integer, got #{shown.inspect} (e.g. bin/test -j 4)"
    end

    def seed_or_flag(out, opt, value)
      if %w[-s --seed].include?(opt)
        raise Error, "#{opt} needs a number, got #{value.inspect}" unless value.match?(/\A\d+\z/)

        out[:seed] = value
      else
        out[:flags].push(opt, value)
        out[:filtered] = true if FILTER_OPTS.include?(opt)
      end
    end

    def worker_count(jobs, files)
      n = jobs == :bare ? [Etc.nprocessors, MAX_BARE_JOBS].min : jobs
      [n, files].min
    end

    # Explicit files must exist; the test/ fallback is for a bare name only; aliases of one
    # file run once. No explicit files means the whole suite.
    def resolve(files, cwd: Dir.pwd)
      return Dir[File.join(TEST_DIR, "*_test.rb")].sort if files.empty?

      files.map do |f|
        path = File.expand_path(f, cwd)
        path = File.join(TEST_DIR, f) if !File.exist?(path) && !f.include?("/")
        raise Error, "no such test file: #{f}" unless File.file?(path)

        File.realpath(path)
      end.uniq
    end

    def run_alone?(path)
      File.foreach(path).first(10).any? { |l| l.include?(RUN_ALONE) }
    rescue SystemCallError
      false
    end

    # The LAST summary line in a child's output, as integers, or nil.
    def summary(text)
      line = text.to_s.scrub.lines.map(&:chomp).reverse.find { |l| l.match?(SUMMARY) }
      line && line.match(SUMMARY).captures.map(&:to_i)
    end

    # One file's verdict from its exit status and summary; the exit status is authoritative.
    # Did the child print only what minitest prints for a filter miss? A crash anywhere in its
    # exit (a hook, a reporter, an at_exit) adds its own lines, so it reads as an error.
    def quiet_miss?(text)
      lines = text.to_s.scrub.lines.map(&:chomp)
      lines.any? { |l| l.start_with?("Nothing ran for filter: ") } && lines.all? { |l| l.match?(MISS_LINE) }
    end

    # Minitest exits 1 with a 0-run summary when a filter matches nothing in a file; that is a
    # miss only if the child printed nothing else, or the 1 came from a crash.
    def verdict(status, counts, filtered:, quiet: true)
      return :error if status.nil? || status.signaled?

      runs, _asserts, failures, errors, = counts
      if status.exitstatus.zero?
        counts && failures.zero? && errors.zero? ? :ok : :error
      elsif status.exitstatus == 1 && counts && filtered && quiet && runs.zero? && failures.zero? && errors.zero?
        :no_match
      else
        :error
      end
    end

    # Summed [runs, assertions, failures, errors, skips]; an error file with no failure or
    # error in its counts (a crash, a missing summary) adds one error.
    def totals(results)
      results.each_with_object([0, 0, 0, 0, 0]) do |r, sum|
        c = r[:counts] || [0, 0, 0, 0, 0]
        c = c.dup.tap { |x| x[3] += 1 } if r[:verdict] == :error && (c[2] + c[3]).zero?
        5.times { |i| sum[i] += c[i] }
      end
    end

    def child_args(plan, seed)
      ["--seed", seed.to_s, *plan[:flags]]
    end

    def rerun_line(file, plan, seed, cwd: Dir.pwd)
      rel = file.start_with?("#{cwd}/") ? file.delete_prefix("#{cwd}/") : file
      Shellwords.join([RbConfig.ruby, relative_bin(cwd), *child_args(plan, seed), rel])
    end

    def relative_bin(cwd)
      BIN.start_with?("#{cwd}/") ? BIN.delete_prefix("#{cwd}/") : BIN
    end

    def summary_line(t) = "#{t[0]} runs, #{t[1]} assertions, #{t[2]} failures, #{t[3]} errors, #{t[4]} skips"

    def label(r)
      case r[:verdict]
      when :ok then "ok"
      when :no_match then "no match"
      else r[:counts] && r[:counts][2].positive? ? "FAIL" : "ERROR"
      end
    end

    # bin/test -j: run the plan, print progress and the report, return the exit status.
    def run(plan, out: $stdout, err: $stderr)
      files = resolve(plan[:files])
      raise Error, "no test files matched #{plan[:files].join(' ')}" if files.empty?

      seed = (plan[:seed] || rand(1..0xFFFF)).to_i
      alone, pooled = files.partition { |f| run_alone?(f) }
      queue = pooled.sort_by { |f| [-File.size(f), f] } + alone
      workers = worker_count(plan[:jobs], pooled.size.positive? ? pooled.size : 1)
      Pool.new(queue, alone, workers, plan, seed, out, err).run
    end

    # The process pool: the one stateful part. Signals only enqueue (a trap can't safely do
    # more); the main loop forwards them, reaps, prints.
    class Pool
      def initialize(queue, alone, workers, plan, seed, out, err)
        @queue, @alone, @workers, @plan, @seed, @out, @err = queue, alone, workers, plan, seed, out, err
        @total = queue.size
        @running = {} # pid => record
        @results = []
        @signals = Queue.new
      end

      def run
        started = now
        say_err "bin/test: #{@total} files, #{@workers} workers, seed #{@seed}"
        Dir.mktmpdir("bin-test") do |dir|
          @dir = dir
          traps = trap_signals
          begin
            loop_until_done
          rescue Exception # even SystemExit: never leave children running
            interrupt_all("KILL")
            raise
          ensure
            restore(traps)
          end
          handle_signals # one that landed during the last pass (traps are restored: no more come)
          report(now - started) unless @signal
        end.then { |code| @signal ? finish_interrupted : code } # tmpdir is gone before we re-raise
      end

      private

      def loop_until_done
        until @queue.empty? && @running.empty?
          handle_signals
          launch unless @signal || @failed_spawn
          @queue.clear if @failed_spawn || @signal
          reap
          kill_overdue
          sleep 0.02
        end
      end

      def launch
        while @queue.any? && @running.size < capacity
          file = @queue.shift
          @n = @n.to_i + 1
          rec = { file: file, out_path: File.join(@dir, "#{@n}.log"), t0: now }
          begin
            rec[:pid] = Process.spawn(RbConfig.ruby, TestRunner::BIN, file, *TestRunner.child_args(@plan, @seed),
                                      in: File::NULL, out: rec[:out_path], err: %i[child out], pgroup: true)
          rescue SystemCallError => e
            @failed_spawn = "bin/test: couldn't start #{RbConfig.ruby}: #{e.message}"
            say_err @failed_spawn
            shut_down
            return
          end
          @running[rec[:pid]] = rec
        end
      end

      # Run-alone files wait for the pool to drain, then go one at a time.
      def capacity
        @alone.include?(@queue.first) ? (@running.empty? ? 1 : 0) : @workers
      end

      def reap
        @running.keys.each do |pid|
          _, status = Process.waitpid2(pid, Process::WNOHANG)
          next unless status

          finished(pid, status)
        rescue Errno::ECHILD # its status is lost (SIGCHLD ignored): an error, never a silent drop
          finished(pid, nil)
        end
      end

      def finished(pid, status)
        finish_file(@running.delete(pid), status)
        # Members that outlived a doomed leader: KILL now, while they still hold the pgid.
        ProcessIdentity.signal_group("KILL", pid) if @doomed&.include?(pid)
      end

      def finish_file(rec, status)
        rec[:secs] = now - rec[:t0]
        rec[:status] = status
        rec[:output] = File.read(rec[:out_path]).scrub
        rec[:counts] = TestRunner.summary(rec[:output])
        rec[:verdict] = TestRunner.verdict(status, rec[:counts], filtered: @plan[:filtered],
                                                    quiet: TestRunner.quiet_miss?(rec[:output]))
        @results << rec
        say_err format("[%d/%d] %s %.1fs %s", @results.size, @total, File.basename(rec[:file]), rec[:secs],
                       TestRunner.label(rec))
      end

      def trap_signals
        %w[INT TERM HUP].to_h { |sig| [sig, Signal.trap(sig) { @signals << sig }] }
      end

      def restore(traps)
        traps.each { |sig, old| Signal.trap(sig, old || "DEFAULT") }
      end

      def handle_signals
        until @signals.empty?
          sig = @signals.pop
          if @signal
            interrupt_all("KILL")
          else
            @signal = sig
            shut_down(kill_later: sig != "INT")
            in_flight = @running.values.map { |r| File.basename(r[:file]) }
            say_err "bin/test: interrupted; in flight: #{in_flight.empty? ? 'none' : in_flight.join(', ')}"
          end
        end
      end

      def kill_overdue
        return unless @kill_at && now >= @kill_at

        interrupt_all("KILL")
        @kill_at = nil
      end

      # Stopping: INT every group and doom them all, since a leader can exit on INT while a
      # member ignoring it lives on (reap KILLs it). A TERM, HUP or failed spawn KILLs later.
      def shut_down(kill_later: true)
        @doomed = @doomed.to_a | @running.keys
        @kill_at = now + TestRunner::KILL_AFTER if kill_later
        interrupt_all("INT")
      end

      # Signal each still-unreaped child's whole group (a reaped pgid can be reused).
      def interrupt_all(sig)
        @running.each_key { |pid| ProcessIdentity.signal_group(sig, pid) }
      end

      def report(secs)
        say_out @results.select { |r| show?(r) }.map { |r| section(r) }.join
        t = TestRunner.totals(@results)
        say_out TestRunner.summary_line(t)
        say_out format("Finished in %.1fs", secs)
        slow = @results.max_by(5) { |r| r[:secs] }.map { |r| format("%s %.1fs", File.basename(r[:file]), r[:secs]) }
        say_out "Slowest: #{slow.join(', ')}" if slow.any?
        bad = @results.reject { |r| %i[ok no_match].include?(r[:verdict]) }
        bad.each { |r| say_out "Rerun: #{TestRunner.rerun_line(r[:file], @plan, @seed)}" }
        return 1 if @failed_spawn
        return 1 if t[0].zero? && bad.empty? && say_out("bin/test: nothing ran (no file matched the filter)")

        bad.empty? && t[0].positive? ? 0 : 1
      end

      def show?(r) = @plan[:verbose] || !%i[ok no_match].include?(r[:verdict])

      def section(r)
        st = r[:status]
        why = if st.nil? then "exit status lost"
              elsif st.signaled? then "signal #{st.termsig}"
              else "exit #{st.exitstatus}"
              end
        why += ", no summary" unless r[:counts]
        "==> #{r[:file]} (#{why}, seed #{@seed})\n#{r[:output]}#{"\n" unless r[:output].end_with?("\n")}"
      end

      # After cleanup, die by the same signal so a calling shell sees a real signal death.
      def finish_interrupted
        say_out TestRunner.summary_line(TestRunner.totals(@results)) + " (interrupted)"
        [@out, @err].each { |io| io.flush rescue nil } # the default action won't flush Ruby's buffers
        Signal.trap(@signal, "SYSTEM_DEFAULT")
        Process.kill(@signal, Process.pid)
        sleep 1
        128 + Signal.list.fetch(@signal)
      end

      def say_out(text)
        @out.puts(text) unless text.empty?
        true
      rescue Errno::EIO, Errno::EPIPE
        true
      end

      def say_err(text)
        @err.puts(text)
      rescue Errno::EIO, Errno::EPIPE
        nil
      end

      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
