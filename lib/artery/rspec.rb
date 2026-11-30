# frozen_string_literal: true

require 'artery'

module Artery
  # Helpers for the fake backend, enabled by `require 'artery/rspec'` in the RSpec setup.
  module RSpecHelpers
    def self.configure(config)
      config.include self
      # The backend that got the allowance, also when the example has replaced `Artery.backend` since.
      config.after { Array(@artery_allowed_backends).uniq.each(&:clear_allowed) }
    end

    # Allows requests and publishes to subjects matching these patterns, or every call with :all, in the strict
    # mode for the current example. Replies are prepared separately.
    def allow_artery(*patterns)
      (@artery_allowed_backends ||= []) << Artery.backend
      Artery.backend.allow(*patterns)
    end
  end
end

RSpec.configure { |config| Artery::RSpecHelpers.configure(config) }
