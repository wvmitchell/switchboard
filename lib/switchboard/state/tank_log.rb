# frozen_string_literal: true

require "fileutils"
require_relative "../support/paths"
require_relative "tank_snapshot"

module Switchboard
  # tank.log: at most one line per event kind per process, the file kept under LIMIT.
  # Lines name the pane and boot so doctor reads only the current tank's. No env values
  # or snapshot contents; $HOME is shown as ~ and control characters are stripped.
  module TankLog
    LIMIT = 64 * 1024
    FIELD = 300

    module_function

    def written = (@written ||= {})

    def write(kind, code:, pane:, boot:, cause:, state:, detail: nil, path: TankSnapshot.log_path)
      return if written[kind]

      written[kind] = true
      FileUtils.mkdir_p(File.dirname(path))
      File.truncate(path, 0) if File.exist?(path) && File.size(path) > LIMIT
      line = [Time.now.utc.strftime("%FT%TZ"), code, "pane=#{pane}", "boot=#{boot}", "state=#{state}",
              "cause=#{clean(cause)}"].join(" ")
      File.open(path, "a") do |f|
        f.puts(line)
        detail&.each { |d| f.puts("  #{clean(d)}") }
      end
    rescue StandardError
      nil
    end

    def clean(text)
      text.to_s.gsub(Dir.home, "~").gsub(/[[:cntrl:]]/, " ")[0, FIELD]
    rescue StandardError
      text.to_s.gsub(/[[:cntrl:]]/, " ")[0, FIELD]
    end

    # The last line for a pane and boot, for doctor.
    def last_for(pane, boot, path: TankSnapshot.log_path)
      return nil unless File.exist?(path)

      File.readlines(path, chomp: true).reverse.find { |l| l.include?(" pane=#{pane} ") && l.include?(" boot=#{boot} ") }
    rescue StandardError
      nil
    end
  end
end
