# frozen_string_literal: true

require_relative "test_helper"
require "digest"
require "open3"

module Switchboard
  # Holds the prebuilt launcher (launcher/Switchboard.app) to launcher/MANIFEST, which
  # packaging/launcher/build writes. macOS credits Local Network permission to the
  # executable's exact bytes, so any edit to the source or the bundle without a deliberate
  # rebuild must fail here. Pure file reads (no codesign or dwarfdump), so it runs on Linux
  # CI too; formula.yml's macOS job runs the binary itself (packaging/launcher/check).
  class LauncherManifestTest < Minitest::Test
    ROOT = File.expand_path("..", __dir__)
    LAUNCHER = File.join(ROOT, "launcher")
    BUNDLE = "Switchboard.app"
    EXECUTABLE = "#{BUNDLE}/Contents/MacOS/Switchboard".freeze
    BUNDLE_ID = "com.github.wvmitchell.switchboard.launcher"
    TOOLCHAIN_KEYS = %w[xcode clang ld sdk deployment-target flags runner signing].freeze

    # Value: protects=the committed source and bundle are what MANIFEST records; fails_when=main.c, Info.plist, the binary or CodeResources changes without packaging/launcher/build; why_new=new; seam=none; no_claim=that the bytes are what the toolchain produces (build --verify on macOS)
    def test_every_manifest_hash_matches_the_file
      stale = hashes.reject { |path, sha| File.file?(File.join(LAUNCHER, path)) && Digest::SHA256.file(File.join(LAUNCHER, path)).hexdigest == sha }
      assert_empty stale.keys, "run packaging/launcher/build (a deliberate rebuild asks every user again)"
      assert_includes hashes.keys, "src/main.c"
      assert_includes hashes.keys, EXECUTABLE
      assert_includes hashes.keys, "#{BUNDLE}/Contents/_CodeSignature/CodeResources"
    end

    # Value: protects=nothing rides in the bundle unrecorded (a stray file breaks the seal); fails_when=a file is added under Switchboard.app without a rebuild; why_new=new; seam=none; no_claim=none
    def test_every_bundle_file_is_in_the_manifest
      on_disk = Dir.glob("#{BUNDLE}/**/*", File::FNM_DOTMATCH, base: LAUNCHER).select { |f| File.file?(File.join(LAUNCHER, f)) }
      assert_empty on_disk - hashes.keys, "unlisted bundle files; run packaging/launcher/build"
    end

    # Value: protects=MANIFEST says how to reproduce the bytes and what identity they carry; fails_when=a toolchain or uuid line goes missing; why_new=new; seam=none; no_claim=that the recorded toolchain is installed anywhere
    def test_manifest_records_the_toolchain_and_uuids
      toolchain = lines("toolchain").to_h { |key, value| [key, value] }
      assert_empty TOOLCHAIN_KEYS - toolchain.keys
      assert_equal "13.0", toolchain["deployment-target"]
      assert_match(/-g0\b.*-arch arm64 -arch x86_64.*-ffile-prefix-map=/, toolchain["flags"])
      assert_includes toolchain["signing"], "-i #{BUNDLE_ID}"
      uuids = lines("uuid").to_h { |arch, uuid| [arch, uuid] }
      assert_equal %w[arm64 x86_64], uuids.keys.sort
      uuids.each_value { |uuid| assert_match(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/, uuid) }
    end

    # Value: protects=the pinned bundle id and executable name launchd and macOS key on; fails_when=Info.plist renames either; why_new=new; seam=none; no_claim=that macOS accepts the plist (codesign -v in check)
    def test_info_plist_pins_the_identity
      plist = File.read(File.join(LAUNCHER, BUNDLE, "Contents/Info.plist"))
      assert_equal BUNDLE_ID, plist_string(plist, "CFBundleIdentifier")
      assert_equal "Switchboard", plist_string(plist, "CFBundleExecutable")
      assert_match(%r{<key>LSUIElement</key>\s*<true/>}, plist)
      refute_empty plist_string(plist, "NSLocalNetworkUsageDescription").to_s
    end

    # Value: protects=the release tarball's exec bit (git archive takes modes from the index); fails_when=the executable is committed 100644 or another bundle file 100755; why_new=new; seam=none; no_claim=modes on a checkout that never went through git
    def test_git_modes
      out, status = Open3.capture2e("git", "-C", ROOT, "ls-files", "-s", "--", "launcher")
      skip "git unavailable" unless status.success?
      modes = out.lines.to_h { |l| l.split(/\s+/, 4).values_at(3, 0) }.transform_keys { |p| p.chomp.delete_prefix("launcher/") }
      skip "launcher/ not in the index" if modes.empty?
      assert_equal "100755", modes[EXECUTABLE]
      others = modes.reject { |path, _| path == EXECUTABLE }
      assert_empty others.reject { |_, mode| mode == "100644" }, "only the executable may be 100755"
    end

    # Value: protects=git never converts the bundle's bytes, and the tarball carries the whole launcher; fails_when=the binary attribute goes or anything under launcher/ is export-ignored; why_new=new; seam=none; no_claim=GitHub's archive honoring .gitattributes beyond git's own
    def test_gitattributes_keep_the_bundle_binary_and_exported
      rules = File.readlines(File.join(ROOT, ".gitattributes")).map(&:strip).reject { |l| l.empty? || l.start_with?("#") }
      assert_includes rules, "launcher/Switchboard.app/** binary"
      assert_empty rules.select { |l| l.include?("export-ignore") && l.match?(%r{\A/?(launcher|\*)}) }
      refute rules.any? { |l| l.match?(%r{\A/?launcher/(src|MANIFEST)}) }, "main.c and MANIFEST stay diffable"

      files = hashes.keys.map { |p| "launcher/#{p}" }
      out, status = Open3.capture2e("git", "-C", ROOT, "check-attr", "export-ignore", "--", *files)
      skip "git unavailable" unless status.success?
      assert_empty out.lines.grep(/: export-ignore: set$/), "git would leave these out of the release tarball"
    end

    private

    def lines(kind)
      File.readlines(File.join(LAUNCHER, "MANIFEST"), chomp: true).filter_map do |line|
        key, rest = line.split(" ", 2)
        rest.split(" ", 2) if key == kind
      end
    end

    def hashes = lines("sha256").to_h

    def plist_string(plist, key) = plist[%r{<key>#{key}</key>\s*<string>([^<]*)</string>}, 1]
  end
end
