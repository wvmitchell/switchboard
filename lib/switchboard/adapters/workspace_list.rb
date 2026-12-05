# frozen_string_literal: true

module Switchboard
  # The one place a project's workspaces are listed. Every caller asks here rather than
  # asking git directly (test/git_listing_guard_test.rb), so a project kind with no git
  # behind it can answer through the same seam. Today every project is a git project and
  # this is Git.worktrees: the same shape ([{path:, branch:, bare:}]), and nil under
  # `strict` when the listing can't be read.
  module WorkspaceList
    module_function

    def trees(path, strict: false) = Git.worktrees(path, strict: strict)
  end
end
