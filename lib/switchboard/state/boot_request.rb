# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"

module Switchboard
  # A note from `login-item on` or `upgrade` to the `boot` its reload is about to start: a
  # fresh nonce, so readiness waits for this launch's record and not an earlier one (a job
  # that already finished has no pid to match), and that someone is at the keyboard. Single
  # use, and only good for a minute, so a later login never mistakes it for its own.
  module BootRequest
    MAX_AGE = 60

    module_function

    def path = Paths.state("SWITCHBOARD_BOOT_REQUEST", "boot-request.json")

    # Writes a request and returns its nonce (nil when it couldn't be written).
    def write(now: Time.now)
      nonce = SecureRandom.hex(8)
      FileUtils.mkdir_p(File.dirname(path))
      MarkerBlock.atomic_write(path, JSON.generate("nonce" => nonce, "at" => now.to_i))
      nonce
    rescue SystemCallError
      nil
    end

    # The request's nonce if one is fresh, removing it either way.
    # Claimed by a rename, so a request written meanwhile by a second reload survives.
    def consume(now: Time.now)
      claimed = "#{path}.#{Process.pid}"
      File.rename(path, claimed)
      data = JSON.parse(File.read(claimed))
      data["nonce"] if data.is_a?(Hash) && (now.to_i - data["at"].to_i).between?(0, MAX_AGE)
    rescue StandardError
      nil
    ensure
      File.delete(claimed) if claimed && File.exist?(claimed)
    end
  end
end
