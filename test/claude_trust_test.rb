# frozen_string_literal: true

require_relative "test_helper"

module Switchboard
  # Claude's trust record, read never written. Only an exact "yes" for the folder or one
  # above it counts; any other shape is "not known", so the caller asks.
  class ClaudeTrustTest < SandboxTest
    def write_config(data, base: path("claude-config"))
      FileUtils.mkdir_p(base)
      File.write(File.join(base, ".claude.json"), data.is_a?(String) ? data : JSON.generate(data))
      base
    end

    # Value: protects=a folder Claude trusts, or one under a trusted folder, needs no
    # question, and a sibling of a trusted session folder still does; fails_when=trust is
    # matched loosely (prefix, any truthy value) or ancestors are skipped; why_new=folder
    # projects ask once at the project folder; seam=none; no_claim=Claude's own behavior
    def test_a_trusted_folder_covers_the_folders_under_it_and_nothing_beside_it
      ops = path("ops")
      FileUtils.mkdir_p(File.join(ops, "one"))
      base = write_config({ "projects" => { real(ops) => { "hasTrustDialogAccepted" => true },
                                            File.join(real(ops), "..", "opsy") => { "hasTrustDialogAccepted" => true } } })
      assert ClaudeTrust.trusted?(ops, base: base)
      assert ClaudeTrust.trusted?(File.join(ops, "one"), base: base), "a session folder under it"
      refute ClaudeTrust.trusted?(path("ops-two"), base: base), "a name that only starts the same"
      base = write_config({ "projects" => { File.join(real(ops), "one") => { "hasTrustDialogAccepted" => true } } })
      refute ClaudeTrust.trusted?(ops, base: base), "a session's trust doesn't cover its project"
    end

    # Value: protects=anything but an exact yes means ask; fails_when=a missing, broken or
    # reshaped file reads as trusted; why_new=the file is undocumented; seam=none
    def test_an_unrecognized_record_is_never_trusted
      ops = path("ops")
      FileUtils.mkdir_p(ops)
      refute ClaudeTrust.trusted?(ops, base: path("nowhere"))
      ["{not json", "[]", { "projects" => [] }, { "projects" => { real(ops) => true } },
       { "projects" => { real(ops) => { "hasTrustDialogAccepted" => "yes" } } }].each do |data|
        refute ClaudeTrust.trusted?(ops, base: write_config(data)), data.inspect
      end
    end

    # Value: protects=only the real path's folders count, as Claude checks the real path;
    # fails_when=a trusted folder above a link in the path as written says trusted;
    # why_new=re-review finding; seam=none
    def test_a_trusted_folder_above_a_link_covers_nothing_beyond_it
      outside = path("outside", "ops")
      FileUtils.mkdir_p(outside)
      FileUtils.mkdir_p(path("trusted"))
      File.symlink(path("outside"), path("trusted", "link"))
      base = write_config({ "projects" => { real(path("trusted")) => { "hasTrustDialogAccepted" => true } } })
      refute ClaudeTrust.trusted?(path("trusted", "link", "ops"), base: base)
      base = write_config({ "projects" => { real(path("outside")) => { "hasTrustDialogAccepted" => true } } })
      assert ClaudeTrust.trusted?(path("trusted", "link", "ops"), base: base), "its real parent counts"
    end

    def test_a_record_over_the_cap_is_not_read
      ops = path("ops")
      FileUtils.mkdir_p(ops)
      base = write_config({ "projects" => { real(ops) => { "hasTrustDialogAccepted" => true } } })
      stub_const_cap = ClaudeTrust.send(:remove_const, :MAX_BYTES)
      ClaudeTrust.const_set(:MAX_BYTES, 10)
      refute ClaudeTrust.trusted?(ops, base: base)
    ensure
      ClaudeTrust.send(:remove_const, :MAX_BYTES)
      ClaudeTrust.const_set(:MAX_BYTES, stub_const_cap)
    end

    def test_the_record_lives_in_the_config_dir_or_home
      assert_equal File.join(Dir.home, ".claude.json"), ClaudeTrust.config_file("")
      assert_equal "/x/.claude.json", ClaudeTrust.config_file("/x")
    end

    def real(dir) = File.realpath(dir)
  end
end
