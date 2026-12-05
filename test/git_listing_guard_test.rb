# frozen_string_literal: true

require_relative "test_helper"
require "ripper"

module Switchboard
  # Listing a project's workspaces goes through WorkspaceList, and "which repo is this path
  # in" through Model (hook_root, workspace_at) or Registrar, never straight to git: a
  # project with no git behind it can only answer through those seams, and a direct call
  # would ask git about whatever repo encloses it. This pins every direct call in lib/, by
  # file. The map only shrinks: route a new caller through a seam instead of adding it.
  # Calls come from Ripper tokens, so a comment or a string naming one doesn't count.
  class GitListingGuardTest < Minitest::Test
    LIB = File.expand_path("../lib/switchboard", __dir__)
    GUARDED = %w[worktrees toplevel].freeze

    ALLOWED = {
      "adapters/workspace_list" => { "worktrees" => 1 }, # the seam itself
      "ops/registrar" => { "toplevel" => 1 },            # registering a repo is asking git
      "state/model" => { "toplevel" => 2 }               # hook_root and workspace_at
    }.freeze

    def calls(src)
      toks = Ripper.lex(src, raise_errors: true).reject { |_, type, _| %i[on_sp on_nl on_ignored_nl on_comment].include?(type) }
      toks.each_cons(3).filter_map do |(_, t1, x1), (_, t2, x2), (_, t3, x3)|
        x3 if t1 == :on_const && x1 == "Git" && t2 == :on_period && x2 == "." && t3 == :on_ident && GUARDED.include?(x3)
      end
    end

    def counts
      Dir[File.join(LIB, "**", "*.rb")].sort.filter_map do |f|
        name = f.delete_prefix("#{LIB}/").delete_suffix(".rb")
        next if name == "adapters/git"

        found = calls(File.read(f)).tally
        [name, found] unless found.empty?
      end.to_h
    end

    def test_git_listing_goes_through_the_seams
      assert_equal ALLOWED, counts, "list workspaces with WorkspaceList.trees and resolve a path with Model.hook_root / workspace_at"
    end

    # Value: protects=the guard can fire; fails_when=the token match misses a call or counts
    # a comment; seam=none
    def test_the_matcher_counts_calls_not_mentions
      src = "# Git.worktrees(x)\nGit.worktrees(a, strict: true)\ns = \"Git.toplevel(y)\"\nGit.toplevel(b)\n"
      assert_equal %w[worktrees toplevel], calls(src)
    end
  end
end
