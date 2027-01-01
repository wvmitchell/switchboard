# frozen_string_literal: true

require "shellwords"

module Switchboard
  # `SMOKE_SHARD=i/N bin/test-smoke` runs one of N shards of the smoke layer, so CI can
  # split it across N jobs. Every job computes the split on its own, so the split must be
  # the same everywhere: a fixed weight table, sorted by (weight desc, name), each file to
  # the lightest shard, ties to the lowest index. A file missing from the table gets the
  # median weight: mis-weighted, never dropped. Pure; loaded before tmux or any test file.
  module SmokeShard
    module_function

    # Seconds per file from a serial run on a Mac: relative weights, not CI timings.
    WEIGHTS = {
      "answered_dialog_smoke_test.rb" => 12,
      "boot_smoke_test.rb" => 4,
      "codex_hook_smoke_test.rb" => 1,
      "delete_smoke_test.rb" => 19,
      "dispatch_smoke_test.rb" => 23,
      "folder_project_smoke_test.rb" => 4,
      "home_tank_smoke_test.rb" => 10,
      "isolated_server_smoke_test.rb" => 1,
      "keybinding_smoke_test.rb" => 10,
      "lifecycle_test.rb" => 44,
      "mouse_smoke_test.rb" => 9,
      "offstage_smoke_test.rb" => 7,
      "order_smoke_test.rb" => 9,
      "paste_smoke_test.rb" => 2,
      "prewarm_test.rb" => 5,
      "remote_link_smoke_test.rb" => 14,
      "resume_smoke_test.rb" => 6,
      "sandbox_smoke_test.rb" => 9,
      "session_name_smoke_test.rb" => 37,
      "sidebar_reload_smoke_test.rb" => 18,
      "sync_output_smoke_test.rb" => 6,
      "upgrade_reload_smoke_test.rb" => 12,
      "worktree_creation_command_smoke_test.rb" => 3,
    }.freeze

    UsageError = Class.new(StandardError) # exit 2
    EmptyShard = Class.new(StandardError) # exit 1

    def parse(value)
      m = value.to_s.match(/\A(\d+)\/(\d+)\z/)
      i, n = m && [m[1].to_i, m[2].to_i]
      return [i, n] if i && n.positive? && i.between?(1, n)

      raise UsageError, "SMOKE_SHARD=#{value.to_s.inspect} must be i/N with 1 <= i <= N (e.g. SMOKE_SHARD=2/4)"
    end

    def weight(file)
      WEIGHTS.fetch(File.basename(file)) { median }
    end

    def median
      w = WEIGHTS.values.sort
      w.empty? ? 1 : w[w.size / 2]
    end

    # All N shards, as arrays of files.
    def assign(files, n)
      shards = Array.new(n) { [] }
      load = Array.new(n, 0)
      files.sort_by { |f| [-weight(f), File.basename(f)] }.each do |f|
        k = load.each_with_index.min_by { |l, idx| [l, idx] }.last
        shards[k] << f
        load[k] += weight(f)
      end
      shards.map { |s| s.sort_by { |f| File.basename(f) } }
    end

    # Shard i's files for SMOKE_SHARD=value, or an error with its exit code.
    def pick(value, files)
      i, n = parse(value)
      mine = assign(files, n)[i - 1]
      if mine.empty?
        raise EmptyShard,
              "SMOKE_SHARD=#{value} selected 0 of #{files.size} smoke files; use N <= #{files.size}"
      end

      mine
    end

    def start_line(value, mine, total, seed)
      names = mine.map { |f| File.basename(f) }.join(", ")
      "bin/test-smoke: SMOKE_SHARD=#{value} seed #{seed} runs #{mine.size} of #{total} files " \
        "(weight #{mine.sum { |f| weight(f) }}): #{names}"
    end

    def repro_lines(value, seed, flags, failing)
      # The env assignments stay unescaped (an escaped `=` is a command name); value is i/N digits.
      shard = "SMOKE_REQUIRE_TMUX=1 SMOKE_SHARD=#{value} #{Shellwords.join(['bin/test-smoke', '--seed', seed.to_s, *flags])}"
      ["bin/test-smoke: to rerun this shard: #{shard}"] +
        failing.map do |f|
          "bin/test-smoke: to rerun a failing file: SMOKE_REQUIRE_TMUX=1 " \
            "#{Shellwords.join(['env', '-u', 'SMOKE_SHARD', 'bin/test-smoke', '--seed', seed.to_s, *flags, f])}"
        end
    end

    # The seed minitest will use: the LAST one in argv (--seed N, --seed=N, -s N, -sN), else
    # a numeric SEED from env, else nil.
    def seed_from(argv, env = {})
      seeds = argv.each_with_index.filter_map do |a, i|
        next argv[i + 1] if %w[--seed -s].include?(a)

        Regexp.last_match(1) if a =~ /\A(?:--seed=|-s)(\d+)\z/
      end
      seeds.last || env["SEED"].to_s[/\A\d+\z/]
    end

    def without_seed(argv)
      skip = false
      argv.each_with_object([]) do |a, kept|
        if skip then skip = false
        elsif %w[--seed -s].include?(a) then skip = true
        elsif !a.match?(/\A(?:--seed=|-s)\d+\z/) then kept << a
        end
      end
    end

    # After a failing shard run, print how to rerun it and each failing file. Call once
    # minitest is loaded (smoke_helper loads it).
    def install_repro_reporter(value, seed, flags)
      klass = Class.new(Minitest::AbstractReporter) do
        define_method(:initialize) { super(); @failing = [] }
        define_method(:record) { |r| @failing |= [r.source_location&.first].compact unless r.passed? || r.skipped? }
        define_method(:passed?) { true }
        define_method(:report) do
          next if @failing.empty?

          warn ""
          SmokeShard.repro_lines(value, seed, flags, @failing.map { |f| f.sub("#{Dir.pwd}/", "") }).each { |l| warn l }
        end
      end
      Minitest.extensions << "smoke_shard_repro"
      Minitest.define_singleton_method(:plugin_smoke_shard_repro_init) { |_| reporter << klass.new }
    end
  end
end
