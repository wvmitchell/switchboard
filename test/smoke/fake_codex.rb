#!/usr/bin/env ruby
# frozen_string_literal: true

# A stand-in for Codex in the resume smoke test — never the real thing. Installed on PATH as
# `codex`, so its argv names the agent the way Codex's does. It logs its argv, starts a new
# conversation or resumes the one it was given, and calls switchboard's installed hook entry
# (`monitoring-nudge`) with a SessionStart payload, as Codex's hook block does. A kill ends it
# with no SessionEnd, like Codex.
#
#   FAKE_CODEX_DIR=<dir> FAKE_CODEX_RUBY=<ruby> codex [resume <id>] [flags…] [prompt]
#
# FAKE_CODEX_RUBY runs the hook: a pane's `ruby` can be too old for switchboard.
require "json"
require "securerandom"

dir = ENV.fetch("FAKE_CODEX_DIR")
File.open(File.join(dir, "argv.log"), "a") { |f| f.puts(JSON.generate(ARGV)) }
resuming = ARGV.first == "resume"
id = resuming ? ARGV[1] : SecureRandom.uuid
transcript = File.join(dir, "#{id}.jsonl")
File.write(transcript, "{}\n") unless File.exist?(transcript)
payload = { "session_id" => id, "transcript_path" => transcript, "cwd" => Dir.pwd,
            "source" => resuming ? "resume" : "startup", "hook_event_name" => "SessionStart" }
IO.popen([ENV.fetch("FAKE_CODEX_RUBY"), ENV.fetch("SWITCHBOARD_BIN"), "monitoring-nudge"], "w", out: File::NULL, err: File::NULL) do |io|
  io.write(JSON.generate(payload))
end
puts "fake codex #{resuming ? 'resumed' : 'started'} #{id}"
%w[TERM HUP INT].each { |sig| trap(sig) { exit } }
sleep
