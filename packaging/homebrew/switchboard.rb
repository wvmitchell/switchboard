# Homebrew formula for switchboard. The source of truth lives here; on each
# release, .github/workflows/release.yml (packaging/release.rb) points url +
# sha256 at the new tag and pushes it to the wvmitchell/homebrew-switchboard tap.
class Switchboard < Formula
  desc "Keyboard-only tmux switcher/creator for git-worktree workspaces"
  homepage "https://github.com/wvmitchell/switchboard"
  url "https://github.com/wvmitchell/switchboard/archive/refs/tags/v0.50.0.tar.gz"
  sha256 "REPLACE_WITH_RELEASE_TARBALL_SHA256"
  license "MIT"
  head "https://github.com/wvmitchell/switchboard.git", branch: "main"

  depends_on "gh"
  depends_on "git"
  depends_on "ruby" # macOS system Ruby is 2.6; switchboard needs >= 3.3
  depends_on "tmux"

  def install
    # Pin the interpreter: tmux panes run a non-interactive shell where
    # `env ruby` can resolve to system Ruby.
    inreplace "bin/switchboard", %r{\A#!/usr/bin/env ruby}, "#!#{formula_opt_bin("ruby")}/ruby"
    libexec.install "bin", "lib", "switchboard.tmux", "launcher"
    bin.install_symlink libexec/"bin/switchboard"
    bin.install_symlink libexec/"bin/switchboard" => "sb"
  end

  def caveats
    <<~EOS
      To start switchboard at login: `switchboard install --at-login`, allow
      "Switchboard" when macOS asks to find devices on your local network, then
      run `switchboard` to attach. Do this first: running `switchboard` before
      it starts a server from your terminal, which the login item can't take over.

      Otherwise, wire switchboard into tmux (adds one line to your tmux.conf
      and writes an empty config at ~/.config/switchboard/config.yml):
        switchboard install

      Then run `switchboard` (or `sb`) from any shell. `switchboard doctor`
      checks the setup. To update later: `switchboard upgrade`.

      After `brew upgrade switchboard`, run `switchboard upgrade`: it moves
      start-at-login onto Switchboard.app.

      Moving from a git clone? Run `switchboard uninstall` from the clone
      first, then `switchboard install` here (inside tmux, or reload tmux
      after); it repoints your configured projects' worktree hooks at this install
      (run `switchboard enable-hooks` in any other hooked repo). Finally
      press your sidebar toggle key (prefix-s by default) twice in each session
      so its sidebars restart from this install. Full steps:
      docs/howto-install-and-upgrade.md in the repo.

      Before `brew uninstall switchboard`, run `switchboard uninstall` so tmux
      stops sourcing a file that is about to disappear.
    EOS
  end

  test do
    # A --HEAD build's formula version is HEAD-<sha>; the binary reports version.rb.
    expected = build.head? ? /switchboard \d+\.\d+\.\d+/ : "switchboard #{version}"
    assert_match expected, shell_output("#{bin}/switchboard --version")

    # Wiring must bake the upgrade-proof opt/ path, never the versioned keg.
    ENV["SWITCHBOARD_CONFIG"] = testpath/"config.yml"
    out = shell_output("#{bin}/switchboard install --print-tmux --no-codex-hooks")
    assert_match "#{opt_libexec}/switchboard.tmux", out
    refute_match "Cellar", out

    if OS.mac?
      # Local Network permission is credited to the launcher's per-slice LC_UUIDs; a
      # harmless re-sign changes the file's hash but not these.
      app = libexec/"launcher/Switchboard.app"
      exe = app/"Contents/MacOS/Switchboard"
      assert_predicate exe, :executable?
      system "codesign", "-v", app
      recorded = (libexec/"launcher/MANIFEST").read.scan(/^uuid (\S+) (\S+)$/).sort
      actual = shell_output("dwarfdump --uuid #{exe}").scan(/^UUID: (\S+) \((\S+)\)/).map(&:reverse).sort
      assert_equal recorded, actual
    end
  end
end
