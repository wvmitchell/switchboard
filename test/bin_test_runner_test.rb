# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/runner"
require "rbconfig"
require "open3"

module Switchboard
  # bin/test -j: the argv grammar, per-file verdicts and totals are pure and tested here
  # directly; the pool is driven end to end on fixture test files written into the sandbox.
  class BinTestRunnerTest < SandboxTest
    R = TestRunner
    BIN = File.expand_path("../bin/test", __dir__)

    # Value: protects=every -j spelling means one thing (workers, bare, or a usage error);
    # fails_when=a bad count falls through to minitest or is read as bare; why_new=new flag;
    # seam=none; no_claim=none beyond protects
    def test_jobs_grammar
      { %w[-j 4] => 4, %w[--jobs 3] => 3, %w[-j6] => 6, %w[--jobs=2] => 2,
        %w[-j] => :bare, %w[--jobs] => :bare, %w[-j -n /x/] => :bare,
        %w[-j test/a_test.rb] => :bare }.each do |argv, jobs|
        assert_equal jobs, R.parse(argv)[:jobs], argv.join(" ")
        assert_equal :parallel, R.parse(argv)[:mode]
      end
      [%w[-j 0], %w[-j -3], %w[-j +2], %w[-j0], %w[-jx], %w[-j-3], %w[--jobs=], %w[--jobs=x], %w[--jobs=0]].each do |argv|
        error = assert_raises(R::Error, argv.join(" ")) { R.parse(argv) }
        assert_match(/positive integer, got .* \(e\.g\. bin\/test -j 4\)/, error.message)
      end
      assert_equal 8, R.worker_count(64, 8), "an explicit N is clamped to the file count"
      assert_equal [Etc.nprocessors, 8, 50].min, R.worker_count(:bare, 50)
    end

    # Value: protects=option values are never mistaken for files and every seed spelling is
    # honoured; fails_when=-n /foo_test.rb/ becomes a file or a given seed is replaced;
    # why_new=the serial split treats any *_test.rb as a file; seam=none; no_claim=none beyond protects
    def test_flags_files_and_seeds
      plan = R.parse(%w[-j 2 -n /foo_test.rb/ test/a_test.rb -v])
      assert_equal %w[test/a_test.rb], plan[:files]
      assert_equal %w[-n /foo_test.rb/ -v], plan[:flags]
      assert plan[:filtered]
      assert plan[:verbose]
      { %w[--seed 7] => "7", %w[--seed=8] => "8", %w[-s 9] => "9", %w[-s10] => "10" }.each do |argv, seed|
        assert_equal seed, R.parse(%w[-j] + argv)[:seed], argv.join(" ")
      end
      assert_equal "11", R.parse(%w[-j], { "SEED" => "11" })[:seed]
      assert R.parse(%w[-j -n/x/])[:filtered], "the attached form is a filter too"
      assert_equal :help, R.parse(%w[-j 4 --help])[:mode]
      assert_raises(R::Error) { R.parse(%w[-j --seed abc]) }
      assert_equal "-n needs a value", assert_raises(R::Error) { R.parse(%w[-j -n]) }.message
    end

    # Value: protects=the child's exit status decides, with no-match the one exception;
    # fails_when=a green summary hides a non-zero exit, or a filter miss reads as a failure;
    # why_new=new verdict rules; seam=none; no_claim=minitest's own exit codes (checked live on 5 and 6)
    def test_verdict_truth_table
      ok = [3, 3, 0, 0, 0]
      none = [0, 0, 0, 0, 0]
      failed = [3, 3, 1, 0, 0]
      assert_equal :ok, R.verdict(status(0), ok, filtered: false)
      assert_equal :error, R.verdict(status(0), nil, filtered: false), "exit 0 with no summary"
      assert_equal :error, R.verdict(status(0), failed, filtered: false), "exit 0 contradicting its summary"
      assert_equal :no_match, R.verdict(status(1), none, filtered: true)
      assert_equal :error, R.verdict(status(1), none, filtered: true, quiet: false), "a crash after the summary"
      assert_equal :error, R.verdict(status(1), none, filtered: false), "0 runs without a filter is not a miss"
      assert_equal :error, R.verdict(status(1), failed, filtered: true)
      assert_equal :error, R.verdict(status(3), ok, filtered: false), "a green summary then exit 3"
      assert_equal :error, R.verdict(killed_status, ok, filtered: false)
    end

    def test_summary_reads_the_last_line_and_totals_count_a_crash
      text = "10 runs, 1 assertions, 0 failures, 0 errors, 0 skips\nnoise\n3 runs, 5 assertions, 1 failures, 0 errors, 1 skips\n"
      assert_equal [3, 5, 1, 0, 1], R.summary(text)
      assert_nil R.summary("Finished in 0.1s\n")
      miss = "Nothing ran for filter: t\n\nDid you mean?  test_a\n               test_b\nRun options: -n t --seed 1\n\n" \
             "# Running:\n\n\n\nFinished in 0.0s, 0.0 runs/s, 0.0 assertions/s.\n\n0 runs, 0 assertions, 0 failures, 0 errors, 0 skips\n"
      assert R.quiet_miss?(miss)
      refute R.quiet_miss?("#{miss}x_test.rb:5:in 'block': cleanup failed (RuntimeError)\n"), "a crash's own lines"
      refute R.quiet_miss?(miss.sub("Nothing ran for filter: t\n", "")), "no miss line at all"
      assert_equal [1, 1, 0, 0, 0], R.summary("1 runs, 1 assertions, 0 failures, 0 errors, 0 skips, 2 warnings\n"), "-W"
      results = [{ verdict: :ok, counts: [2, 2, 0, 0, 0] }, { verdict: :error, counts: nil },
                 { verdict: :error, counts: [1, 1, 1, 0, 0] }, { verdict: :no_match, counts: [0, 0, 0, 0, 0] }]
      assert_equal [3, 3, 1, 1, 0], R.totals(results)
      assert_equal "3 runs, 3 assertions, 1 failures, 1 errors, 0 skips", R.summary_line([3, 3, 1, 1, 0])
    end

    def test_resolve_validates_dedupes_and_falls_back_only_for_bare_names
      a = fixture("a_test.rb", passing("A", 1))
      assert_equal [File.realpath(a)], R.resolve([a, "#{File.dirname(a)}/./a_test.rb"])
      assert_equal [File.realpath(File.join(R::TEST_DIR, "config_test.rb"))], R.resolve(%w[config_test.rb], cwd: @dir)
      error = assert_raises(R::Error) { R.resolve(%w[nope/config_test.rb], cwd: @dir) }
      assert_equal "no such test file: nope/config_test.rb", error.message
      assert R.run_alone?(File.join(R::TEST_DIR, "processes_test.rb")), "the real-scan test runs alone"
      refute R.run_alone?(a)
    end

    def test_rerun_line_keeps_the_interpreter_seed_and_flags
      plan = R.parse(["-j", "-n", "/a b/", "x_test.rb"])
      line = R.rerun_line(File.join(@dir, "x_test.rb"), plan, 42, cwd: @dir)
      assert_equal Shellwords.join([RbConfig.ruby, R::BIN, "--seed", "42", "-n", "/a b/", "x_test.rb"]), line
    end

    # Value: protects=a parallel run reports exactly what ran and fails on a failure or a
    # crash; fails_when=a file is dropped, a missing summary is ignored, or reruns are absent;
    # why_new=new pool; seam=none; no_claim=the real suite's parity (verified by full runs)
    def test_a_mixed_run_reports_failures_crashes_and_reruns
      files = [fixture("a_test.rb", passing("A", 2)), fixture("b_test.rb", passing("B", 1)),
               fixture("c_test.rb", failing("C")), fixture("d_test.rb", "exit!(0)\n")]
      out, err, st = run_bin("-j", "2", *files)
      assert_equal 1, st.exitstatus, out + err
      assert_includes out, "4 runs, 4 assertions, 1 failures, 1 errors, 0 skips"
      assert_match(/^Rerun: .*c_test\.rb$/, out)
      assert_match(/^Rerun: .*d_test\.rb$/, out)
      assert_includes out, "d_test.rb (exit 0, no summary"
      assert_match(/^Slowest: /, out)
      assert_equal 4, err.lines.grep(%r{\A\[\d/4\] }).size, err
      assert_match(/files, 2 workers, seed \d+/, err)
    end

    def test_an_all_green_run_has_exact_counts
      files = [fixture("a_test.rb", passing("A", 2)), fixture("b_test.rb", passing("B", 1))]
      out, err, st = run_bin("-j", "2", *files)
      assert st.success?, out + err
      assert_includes out, "3 runs, 3 assertions, 0 failures, 0 errors, 0 skips"
      refute_includes out, "Rerun:"
    end

    def test_a_filter_that_hits_one_file_is_green
      files = [fixture("a_test.rb", passing("A", 2)), fixture("b_test.rb", passing("B", 1))]
      out, err, st = run_bin("-j", "2", "-n", "test_b0", *files)
      assert st.success?, out + err
      assert_includes out, "1 runs, 1 assertions, 0 failures, 0 errors, 0 skips"
      # minitest 6 (and late 5.x) exits 1 on a filter miss; 5.20 (Ruby 3.3's bundled one) exits 0.
      assert_match(%r{^\[\d/2\] a_test\.rb .* (no match|ok)$}, err)
      _, _, none = run_bin("-j", "2", "-n", "test_zz", *files)
      assert_equal 1, none.exitstatus, "nothing ran anywhere"
      { "c_test.rb" => "Minitest.after_run { raise 'cleanup failed' }",
        "d_test.rb" => "Minitest.after_run { at_exit { raise 'cleanup failed' } }",
        "r_test.rb" => "class Minitest::SummaryReporter; def report = raise('cleanup failed'); end" }
        .each do |name, crash|
          file = fixture(name, "#{passing(name[0].upcase, 1)}#{crash}\n")
          out, err, st = run_bin("-j", "2", "-n", "test_b0", file, files[1])
          assert_equal 1, st.exitstatus, "#{name}: a crash in a file the filter missed is not a miss: #{out}#{err}"
          assert_includes out, "cleanup failed", name
        end
    end

    def test_a_green_summary_then_a_bad_exit_is_an_error
      file = fixture("e_test.rb", "#{passing('E', 1)}Minitest.after_run { exit!(3) }\n")
      out, err, st = run_bin("-j", "1", file)
      assert_equal 1, st.exitstatus, out + err
      assert_includes err, "ERROR"
      assert_includes out, "e_test.rb (exit 3"
    end

    def test_usage_errors_and_help
      out, err, st = run_bin("-j", "0")
      assert_equal 2, st.exitstatus
      assert_includes err, "bin/test: -j needs a positive integer"
      assert_empty out
      out, _, st = run_bin("--help")
      assert st.success?
      assert_includes out, "bin/test -j 4"
      _, err, st = run_bin("-j", "2", "missing_dir/x_test.rb")
      assert_equal 2, st.exitstatus
      assert_includes err, "no such test file: missing_dir/x_test.rb"
    end

    # Value: protects=Ctrl-C reaches every child's group, grandchildren included, and the
    # runner dies by the same signal; fails_when=the signal goes to a pid not its group, or
    # the trap does the work; why_new=signals had no test; seam=none; no_claim=a test that setsid's away
    def test_interrupt_stops_children_and_grandchildren
      file = fixture("f_test.rb", sleeper("F"))
      pid, out_path, err_path = spawn_bin("-j", "1", file)
      child, grandchild = wait_for_pids
      Process.kill("INT", pid)
      status = wait_or_kill(pid, 10)
      assert status.signaled?, "the runner died by a signal"
      assert_equal Signal.list.fetch("INT"), status.termsig
      assert_includes File.read(err_path), "interrupted; in flight: f_test.rb"
      assert_gone(child)
      assert_gone(grandchild)
      assert_includes File.read(out_path), "(interrupted)", "flushed to a piped stdout before dying"
    end

    # Value: protects=after Ctrl-C no member of a child's group survives, even once its leader
    # exited; fails_when=shutdown forgets a group when its leader is reaped; why_new=the other
    # signal tests have grandchildren that die on INT; seam=none; no_claim=a test that setsid's away
    def test_interrupt_kills_a_grandchild_that_outlives_its_leader
      file = fixture("k_test.rb", sleeper("K", grandchild: %w[sh -c trap\ ''\ INT;\ sleep\ 30]))
      pid, = spawn_bin("-j", "1", file)
      child, grandchild = wait_for_pids
      Process.kill("INT", pid)
      assert_equal Signal.list.fetch("INT"), wait_or_kill(pid, 10).termsig
      assert_gone(child)
      assert_gone(grandchild)
    end

    # Value: protects=a child whose exit status can't be read is an error, never dropped;
    # fails_when=ECHILD deletes the file from the run and it reads as "nothing ran";
    # why_new=ECHILD had no path to a result; seam=none; no_claim=other ways a status is lost
    def test_a_lost_exit_status_is_an_error
      file = fixture("l_test.rb", passing("L", 1))
      script = "trap('CHLD', 'IGNORE'); exec(#{RbConfig.ruby.inspect}, #{BIN.inspect}, '-j', '1', #{file.inspect})"
      out, err, st = Open3.capture3(RbConfig.ruby, "-e", script, chdir: @dir)
      assert_equal 1, st.exitstatus, out + err
      assert_includes out, "exit status lost"
      refute_includes out, "nothing ran"
    end

    def test_term_kills_a_child_that_ignores_int
      file = fixture("g_test.rb", "trap('INT') {}\n#{sleeper('G')}")
      pid, = spawn_bin("-j", "1", file, env: { "BIN_TEST_KILL_AFTER" => "0.5" })
      child, = wait_for_pids
      Process.kill("TERM", pid)
      status = wait_or_kill(pid, 10)
      assert_equal Signal.list.fetch("TERM"), status.termsig
      assert_gone(child)
    end

    # Value: protects=a `# bin/test: run alone` file starts only once every pooled file has
    # exited; fails_when=capacity treats it like a pooled file and it overlaps a slow one;
    # why_new=only run_alone? detection was tested, not the pool's wait; seam=none;
    # no_claim=processes_test's own churn sensitivity (fixtures stand in for it)
    def test_a_run_alone_file_waits_for_the_pool_to_drain
      slow_end = path("fx", "slow.end")
      slow = fixture("slow_test.rb", <<~RB)
        class SlowFixtureTest < Minitest::Test
          def test_slow = (sleep 1.5; File.write(#{slow_end.inspect}, "1"); assert(true))
        end
      RB
      fast = fixture("fast_test.rb", passing("Fast", 1))
      alone = fixture("alone_test.rb", <<~RB)
        #{R::RUN_ALONE}
        class AloneFixtureTest < Minitest::Test
          def test_alone = assert(File.exist?(#{slow_end.inspect}), "started while a pooled file ran")
        end
      RB
      out, err, st = run_bin("-j", "3", alone, slow, fast)
      assert st.success?, out + err
      assert_match(%r{^\[3/3\] alone_test\.rb .* ok$}, err, "the run-alone file goes last")
    end

    # Value: protects=a second Ctrl-C KILLs children that ignore INT (nobody waits 10 s);
    # fails_when=the repeat signal is dropped and the runner hangs on a stuck child;
    # why_new=only one INT and TERM's timed KILL were driven; seam=none; no_claim=a child that setsid's away
    def test_a_second_interrupt_kills_a_child_that_ignores_int
      file = fixture("h_test.rb", "trap('INT') {}\n#{sleeper('H')}")
      pid, = spawn_bin("-j", "1", file)
      child, grandchild = wait_for_pids
      Process.kill("INT", pid)
      sleep 0.3
      assert ProcessIdentity.alive?(child), "the first INT is ignored by this child"
      Process.kill("INT", pid)
      status = wait_or_kill(pid, 5)
      assert_equal Signal.list.fetch("INT"), status.termsig
      assert_gone(child)
      assert_gone(grandchild)
    end

    private

    def fixture(name, body)
      FileUtils.mkdir_p(path("fx"))
      File.write(path("fx", name), "# frozen_string_literal: true\n\nrequire \"minitest/autorun\"\n\n#{body}")
      path("fx", name)
    end

    def passing(tag, count)
      tests = Array.new(count) { |i| "  def test_#{tag.downcase}#{i} = assert(true)\n" }.join
      "class #{tag}FixtureTest < Minitest::Test\n#{tests}end\n"
    end

    def failing(tag) = "class #{tag}FixtureTest < Minitest::Test\n  def test_fails = assert(false)\nend\n"

    def sleeper(tag, grandchild: %w[sleep 30])
      <<~RB
        class #{tag}FixtureTest < Minitest::Test
          def test_waits
            File.write(File.join(ENV.fetch("FX_DIR"), "child.pid"), Process.pid.to_s)
            g = Process.spawn(*#{grandchild.inspect})
            File.write(File.join(ENV.fetch("FX_DIR"), "grandchild.pid"), g.to_s)
            sleep 30
          end
        end
      RB
    end

    def run_bin(*args)
      Open3.capture3(RbConfig.ruby, BIN, *args, chdir: @dir)
    end

    def spawn_bin(*args, env: {})
      out, err = path("runner.out"), path("runner.err")
      pid = Process.spawn({ "FX_DIR" => path("fx") }.merge(env), RbConfig.ruby, BIN, *args,
                          chdir: @dir, in: File::NULL, out: out, err: err)
      [pid, out, err]
    end

    def wait_for_pids
      files = [path("fx", "child.pid"), path("fx", "grandchild.pid")]
      deadline = Time.now + 10
      sleep 0.05 until files.all? { |f| File.size?(f) } || Time.now > deadline
      files.map { |f| File.read(f).to_i }
    end

    def wait_or_kill(pid, secs)
      ProcessIdentity.wait_within(pid, secs) || (Process.kill("KILL", pid) && Process.wait2(pid).last && flunk("runner hung"))
    end

    def assert_gone(pid)
      deadline = Time.now + 3
      sleep 0.05 while ProcessIdentity.alive?(pid) && Time.now < deadline
      refute ProcessIdentity.alive?(pid), "pid #{pid} still running"
    end

    def status(code)
      Process.wait2(Process.spawn(RbConfig.ruby, "-e", "exit #{code}")).last
    end

    def killed_status
      pid = Process.spawn("sleep", "5")
      Process.kill("KILL", pid)
      Process.wait2(pid).last
    end
  end
end
