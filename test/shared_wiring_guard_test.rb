# frozen_string_literal: true

require_relative "test_helper"
require "ripper"

module Switchboard
  # Shared wiring (the global codex block, the reporter every hooked worktree runs) is only
  # replaced by the installed binary. The writers default to add-only, so the authority is
  # granted at the call site: an `install_global` call (it rewrites the block), a
  # `replace_reporter:` or a `shared:` whose value isn't the literal `false`. This pins every
  # grant in lib/, by file; a new one must be gated on Installer.installed_bin? (or the
  # ownership install captured before touching PATH), then added here. Ripper tokens, so a
  # comment or a string doesn't count, and a def's own parameter list isn't a grant.
  class SharedWiringGuardTest < Minitest::Test
    LIB = File.expand_path("../lib/switchboard", __dir__)
    LABELS = %w[replace_reporter: shared:].freeze

    ALLOWED = {
      "adapters/agent_hooks" => { "shared:" => 1 },             # forwards the caller's grant
      "adapters/claude_hook" => { "shared:" => 1 },             # forwards the caller's grant
      "adapters/codex_hook" => { "replace_reporter:" => 1 },    # forwards the caller's grant
      "adapters/hook_file" => { "replace_reporter:" => 1 },     # enable forwards `shared`
      "cli" => { "install_global" => 1, "replace_reporter:" => 1, "shared:" => 1 }, # gated on installed_bin?
      "ops/creator" => { "shared:" => 1 },                      # installed_bin?
      "ops/installer" => { "install_global" => 2, "replace_reporter:" => 3 } # ownership / installed_bin?
    }.freeze

    def grants(src)
      toks = Ripper.lex(src, raise_errors: true).reject { |_, type, _| %i[on_sp on_nl on_ignored_nl on_comment].include?(type) }
      found = []
      params = 0 # paren depth inside a def's parameter list
      toks.each_with_index do |(_, type, text), i|
        prev = toks[i - 1] if i.positive?
        if params.positive?
          params += 1 if type == :on_lparen
          params -= 1 if type == :on_rparen
          next
        end
        if type == :on_lparen && i >= 2 && toks[i - 2][2] == "def" then params = 1
        elsif type == :on_ident && text == "install_global" && prev && prev[1] == :on_period then found << text
        elsif type == :on_label && LABELS.include?(text) && toks[i + 1]&.[](2) != "false" then found << text
        end
      end
      found
    end

    def counts
      Dir[File.join(LIB, "**", "*.rb")].sort.filter_map do |f|
        found = grants(File.read(f)).tally
        [f.delete_prefix("#{LIB}/").delete_suffix(".rb"), found] unless found.empty?
      end.to_h
    end

    def test_shared_wiring_grants_are_pinned
      assert_equal ALLOWED, counts, "only the installed binary replaces shared wiring — gate a new grant on " \
                                    "Installer.installed_bin? (or install's captured ownership), then pin it here"
    end

    # Value: protects=the guard can fire; fails_when=the token match misses a grant, counts a
    # comment, a literal false or a def's parameter; seam=none
    def test_the_matcher_counts_grants_not_mentions
      src = <<~RUBY
        # CodexHook.install_global(replace_reporter: true)
        def enable(worktree, shared: false) = HookFile.enable(worktree, shared: shared)
        HookFile.ensure_script(replace_reporter: false)
        CodexHook.install_global(mode: :refresh, replace_reporter: owner)
        s = "shared: true"
      RUBY
      assert_equal %w[shared: install_global replace_reporter:], grants(src)
    end
  end
end
