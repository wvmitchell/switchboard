# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/smoke_shard"
require "yaml"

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
      assert_equal ["-n", "/a b/"], S.without_seed(["--seed", "1", "-n", "/a b/", "-s2"])
      lines = S.repro_lines("3/4", 99, ["-n", "/a b/"], ["test/smoke/x_test.rb"])
      assert_equal "bin/test-smoke: to rerun this shard: SMOKE_REQUIRE_TMUX=1 SMOKE_SHARD=3/4 bin/test-smoke --seed 99 -n /a\\ b/",
                   lines[0]
      assert_equal "bin/test-smoke: to rerun a failing file: env -u SMOKE_SHARD bin/test-smoke --seed 99 -n /a\\ b/ " \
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

    PINNED = [
      %w[lifecycle_test.rb mouse_smoke_test.rb resume_smoke_test.rb worktree_creation_command_smoke_test.rb],
      %w[isolated_server_smoke_test.rb offstage_smoke_test.rb prewarm_test.rb session_name_smoke_test.rb
         upgrade_reload_smoke_test.rb],
      %w[boot_smoke_test.rb dispatch_smoke_test.rb home_tank_smoke_test.rb order_smoke_test.rb paste_smoke_test.rb
         remote_link_smoke_test.rb],
      %w[codex_hook_smoke_test.rb delete_smoke_test.rb folder_project_smoke_test.rb keybinding_smoke_test.rb
         sandbox_smoke_test.rb sidebar_reload_smoke_test.rb]
    ].freeze
  end
end
