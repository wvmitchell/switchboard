# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/smoke_shard"
require "yaml"
require "open3"
require "rbconfig"
require "tmpdir"
require "fileutils"

module Switchboard
  # SMOKE_SHARD: every CI job computes the split on its own, so it must be the same split
  # everywhere and cover every smoke file exactly once.
  class SmokeShardTest < Minitest::Test
    S = SmokeShard
    SMOKE = Dir[File.expand_path("smoke/*_test.rb", __dir__)].sort
    WORKFLOW = File.expand_path("../.github/workflows/test.yml", __dir__)

    # Value: protects=a bad SMOKE_SHARD fails loudly with the form to use; fails_when=a typo
    # runs some other subset green; why_new=new env; seam=none; no_claim=none beyond protects
    def test_parse
      assert_equal [2, 4], S.parse("2/4")
      ["", "5/4", "0/4", "x", "2/0", "2/4/1", " 2/4"].each do |bad|
        e = assert_raises(S::UsageError, bad) { S.parse(bad) }
        assert_includes e.message, "must be i/N with 1 <= i <= N (e.g. SMOKE_SHARD=2/4)"
      end
    end

    # Value: protects=each smoke file runs exactly once across the CI jobs; fails_when=a
    # tie-break or a new file drops or doubles one; why_new=new picker; seam=none;
    # no_claim=balance on CI (weights are Mac timings)
    def test_every_smoke_file_lands_in_exactly_one_shard
      (1..6).each do |n|
        shards = S.assign(SMOKE, n)
        assert_equal SMOKE.sort, shards.flatten.sort, "N=#{n}"
        assert_equal shards, S.assign(SMOKE.reverse, n), "N=#{n} doesn't depend on input order"
      end
    end

    def test_the_weight_table_names_real_files
      names = SMOKE.map { |f| File.basename(f) }
      assert_empty S::WEIGHTS.keys - names, "a renamed or deleted smoke file still has a weight"
    end

    def test_the_four_way_split_is_pinned
      shards = S.assign(S::WEIGHTS.keys.sort, 4)
      assert_equal PINNED, shards, "the N=4 split moved: update PINNED only on purpose"
    end

    def test_unlisted_files_get_the_median_and_an_empty_shard_fails
      assert_equal S.median, S.weight("brand_new_smoke_test.rb")
      e = assert_raises(S::EmptyShard) { S.pick("4/4", %w[a_test.rb b_test.rb c_test.rb]) }
      assert_equal "SMOKE_SHARD=4/4 selected 0 of 3 smoke files; use N <= 3", e.message
    end

    def test_seed_and_repro_lines
      assert_equal "12", S.seed_from(%w[-n /x/ --seed 12])
      assert_equal "13", S.seed_from(%w[--seed=13])
      assert_equal "14", S.seed_from(%w[-s14])
      assert_nil S.seed_from(%w[-n /x/])
      assert_equal "34", S.seed_from(%w[--seed 12 --seed 34]), "minitest uses the last seed"
      assert_equal "55", S.seed_from(%w[-n /x/], { "SEED" => "55" }), "SEED stands in for a missing flag"
      assert_equal "12", S.seed_from(%w[--seed 12], { "SEED" => "55" }), "a flag beats SEED"
      assert_nil S.seed_from([], { "SEED" => "abc" })
      assert_equal ["-n", "/a b/"], S.without_seed(["--seed", "1", "-n", "/a b/", "-s2"])
      lines = S.repro_lines("3/4", 99, ["-n", "/a b/"], ["test/smoke/x_test.rb"])
      assert_equal "bin/test-smoke: to rerun this shard: SMOKE_REQUIRE_TMUX=1 SMOKE_SHARD=3/4 bin/test-smoke --seed 99 -n /a\\ b/",
                   lines[0]
      assert_equal "bin/test-smoke: to rerun a failing file: SMOKE_REQUIRE_TMUX=1 env -u SMOKE_SHARD bin/test-smoke --seed 99 -n /a\\ b/ " \
                   "test/smoke/x_test.rb", lines[1]
    end

    # Value: protects=CI runs every shard; fails_when=the matrix list and SMOKE_SHARD's N
    # drift (a second matrix axis, an edited list); why_new=new matrix; seam=none;
    # no_claim=GitHub's own expression evaluation
    def test_the_ci_matrix_runs_every_shard
      job = YAML.safe_load_file(WORKFLOW, aliases: true).dig("jobs", "smoke")
      shards = job.dig("strategy", "matrix", "shard")
      env = job.dig("env", "SMOKE_SHARD") || job.dig("steps").filter_map { |s| s.dig("env", "SMOKE_SHARD") }.first
      n = env.to_s[%r{\A\$\{\{ matrix\.shard \}\}/(\d+)\z}, 1]
      refute_nil n, "SMOKE_SHARD is ${{ matrix.shard }}/<literal N>, got #{env.inspect}"
      assert_equal (1..n.to_i).to_a, shards
    end

    BIN = File.expand_path("../bin/test-smoke", __dir__)

    # Value: protects=bin/test-smoke refuses a bad SMOKE_SHARD, file args, or an empty shard
    # before the tmux gate; fails_when=the guard is skipped and a typo runs a green subset;
    # why_new=only the pure pick was tested, not the script's exits; seam=none;
    # no_claim=the tmux path (PATH is emptied, so a fall-through skips with exit 0)
    def test_bin_refuses_bad_shards_before_any_tmux
      n = SMOKE.size + 1
      { ["x", []] => [2, 'SMOKE_SHARD="x" must be i/N'],
        ["1/2", %w[lifecycle_test.rb]] => [2, "SMOKE_SHARD picks the files itself; drop SMOKE_SHARD or the file arguments"],
        ["#{n}/#{n}", []] => [1, "selected 0 of #{SMOKE.size} smoke files"] }.each do |(value, args), (code, msg)|
        Dir.mktmpdir("smoke-shard-path") do |empty|
          _, err, st = Open3.capture3({ "SMOKE_SHARD" => value, "SMOKE_REQUIRE_TMUX" => nil, "PATH" => empty },
                                      RbConfig.ruby, BIN, *args)
          assert_equal code, st.exitstatus, "#{value} #{args}: #{err}"
          assert err.start_with?("bin/test-smoke: "), err
          assert_includes err, msg
        end
      end
    end

    # Value: protects=a failing shard prints its rerun lines once per failing file, a green
    # one prints none, and the exit status still fails; fails_when=the reporter masks failure,
    # repeats a file, or never fires; why_new=install_repro_reporter had no test; seam=none;
    # no_claim=real smoke failures (a fixture minitest file stands in)
    def test_the_repro_reporter_names_each_failing_file_once
      Dir.mktmpdir("smoke-shard-repro") do |tmp|
        dir = File.realpath(tmp)
        FileUtils.mkdir_p(File.join(dir, "fx"))
        file = File.join(dir, "fx", "x_test.rb")
        File.write(file, <<~RB)
          # frozen_string_literal: true

          require "minitest/autorun"
          require #{File.expand_path("support/smoke_shard", __dir__).inspect}
          Switchboard::SmokeShard.install_repro_reporter("2/4", 77, ["-n", "/x/"])
          class XFixtureTest < Minitest::Test
            def test_one = assert(ENV["GREEN"])
            def test_two = assert(ENV["GREEN"])
          end
        RB
        _, err, st = Open3.capture3(RbConfig.ruby, file, chdir: dir)
        assert_equal 1, st.exitstatus, err
        assert_includes err, "bin/test-smoke: to rerun this shard: SMOKE_REQUIRE_TMUX=1 SMOKE_SHARD=2/4 " \
                             "bin/test-smoke --seed 77 -n /x/"
        assert_equal ["bin/test-smoke: to rerun a failing file: SMOKE_REQUIRE_TMUX=1 env -u SMOKE_SHARD bin/test-smoke --seed 77 " \
                      "-n /x/ fx/x_test.rb"], err.lines.map(&:chomp).grep(/rerun a failing file/)
        _, err, st = Open3.capture3({ "GREEN" => "1" }, RbConfig.ruby, file, chdir: dir)
        assert st.success?, err
        refute_includes err, "to rerun"
      end
    end

    PINNED = [
      %w[boot_smoke_test.rb codex_hook_smoke_test.rb isolated_server_smoke_test.rb keybinding_smoke_test.rb
         lifecycle_test.rb offstage_smoke_test.rb],
      %w[answered_dialog_smoke_test.rb order_smoke_test.rb paste_smoke_test.rb session_name_smoke_test.rb
         sync_output_smoke_test.rb],
      %w[dispatch_smoke_test.rb prewarm_test.rb remote_link_smoke_test.rb sandbox_smoke_test.rb
         upgrade_reload_smoke_test.rb worktree_creation_command_smoke_test.rb],
      %w[delete_smoke_test.rb folder_project_smoke_test.rb home_tank_smoke_test.rb mouse_smoke_test.rb
         resume_smoke_test.rb sidebar_reload_smoke_test.rb]
    ].freeze
  end
end
