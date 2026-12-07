# frozen_string_literal: true

require "json"

module Switchboard
  # What the last `switchboard boot` did, for doctor: when, who started it (the login item or
  # a person), the tmux server it started or found, and how it ended. A manual boot keeps the
  # last login-item result beside its own, since that's the one nobody saw.
  module BootStatus
    module_function

    def path = Paths.state("SWITCHBOARD_BOOT_FILE", "boot.json")

    def read
      data = JSON.parse(File.read(path))
      data.is_a?(Hash) ? data : nil
    rescue StandardError
      nil
    end

    # The last result the login item left: this one, or the one a manual boot kept.
    def last_login(data = read)
      return nil unless data

      data["origin"] == "login_item" ? data : data["last_login"]
    end

    def write(data)
      prev = read
      kept = prev && (prev["origin"] == "login_item" ? prev : prev["last_login"])
      data = data.merge("last_login" => kept.reject { |k, _| k == "last_login" }) if data["origin"] != "login_item" && kept
      MarkerBlock.atomic_write(path, JSON.generate(data))
      true
    rescue SystemCallError
      false
    end
  end
end
