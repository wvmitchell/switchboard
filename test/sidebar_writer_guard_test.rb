# frozen_string_literal: true

require "ripper"
require_relative "test_helper"

module Switchboard
  # Every glyph the sidebar puts on its pane goes out through Render's paint helpers, so it
  # lands inside one sync-output batch (and, with the line diff, resets the painted frame).
  # A stray `print` would draw outside the batch and tear again over SSH. This holds the rule
  # for the next feature, the way name_folder_guard_test holds Worktree#display_name.
  class SidebarWriterGuardTest < Minitest::Test
    SIDEBAR_FILES = [File.expand_path("../lib/switchboard/sidebar.rb", __dir__),
                     *Dir[File.expand_path("../lib/switchboard/sidebar/*.rb", __dir__)]].freeze
    WRITERS = %w[paint_glyphs write_modes].freeze   # the only defs that write to $stdout
    CALLS = %w[print puts p warn].freeze             # Kernel writes, as calls
    STREAMS = %w[$stdout $stderr STDOUT STDERR].freeze
    STREAM_WRITES = %w[write print puts syswrite <<].freeze
    ALLOWED = [["sidebar.rb", "run", "warn"]].freeze # before the pane is set up: goes to the terminal that ran it
    VALUE_STARTS = %i[on_tstring_beg on_lparen on_ident on_ivar on_gvar on_const on_int
                      on_backtick on_symbeg on_heredoc_beg].freeze

    # [line, def, call] for each direct write outside WRITERS. Comments and strings can't
    # match: Ripper gives them their own tokens.
    def self.offenders(src)
      toks = Ripper.lex(src).reject { |(_, type, _)| %i[on_sp on_ignored_nl on_comment].include?(type) }
      current = nil
      found = []
      toks.each_with_index do |((line, _), type, text), i|
        current = toks[i + 1][2] if type == :on_kw && text == "def" && toks[i + 1]
        prev = i.positive? ? toks[i - 1] : nil
        nxt = toks[i + 1]
        if type == :on_ident && CALLS.include?(text) && nxt && VALUE_STARTS.include?(nxt[1]) &&
           !(prev && (prev[1] == :on_period || prev[2] == "|" || prev[2] == "def"))
          found << [line, current, text]
        elsif STREAMS.include?(text) && nxt
          call = nxt[1] == :on_period ? toks[i + 2]&.dig(2) : nxt[2]
          found << [line, current, "#{text}.#{call}"] if STREAM_WRITES.include?(call)
        end
      end
      found.reject { |_, in_def, _| WRITERS.include?(in_def) }
    end

    def test_the_sidebar_writes_to_its_pane_only_through_the_paint_helpers
      strays = SIDEBAR_FILES.flat_map do |file|
        self.class.offenders(File.read(file)).filter_map do |line, in_def, call|
          next if ALLOWED.include?([File.basename(file), in_def, call])

          "#{file.delete_prefix("#{File.expand_path('..', __dir__)}/")}:#{line} (#{in_def || 'top level'}) #{call}"
        end
      end
      assert_empty strays, "these write to the pane directly; route glyphs through paint_untracked " \
                           "(or paint_frame) and modes through write_modes (see docs/explanation-sidebar-views.md):\n  " \
                           "#{strays.join("\n  ")}"
    end

    # The guard itself: what must pass, and what must be caught.
    def test_the_guard_ignores_reads_strings_comments_and_block_params
      src = <<~'RUBY'
        def ok
          rows, cols = $stdout.winsize
          $stdout.flush
          items.each { |p| p.name }
          projects.each { |p| refresh(p["name"]) }
          label = "print this"
          # print the frame
          p2 = 1
        end
      RUBY
      assert_empty self.class.offenders(src)
    end

    def test_the_guard_catches_direct_writes
      src = <<~'RUBY'
        def bad
          print "\e[1;1Hx"
          puts("row")
          $stdout.write("x")
          $stderr << "y"
          warn "z"
        end
        def write_modes(seq)
          $stdout.write(seq)
        end
      RUBY
      calls = self.class.offenders(src).map(&:last)
      assert_equal %w[print puts $stdout.write $stderr.<< warn], calls
    end
  end
end
