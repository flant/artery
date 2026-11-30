# frozen_string_literal: true

require 'artery'

module Artery
  # Helpers for the fake backend, enabled by `require 'artery/rspec'` in the RSpec setup.
  module RSpecHelpers
    # Allows requests, publishes and subscriptions to subjects matching these patterns, or every call with :all,
    # in the strict mode for the current example. Replies are prepared separately.
    def allow_artery(*patterns)
      Artery.backend.allow(*patterns)
    end
  end
end

RSpec.configure do |config|
  config.include Artery::RSpecHelpers
  config.after { Artery.backend.clear_allowed if Artery.backend_in_use == :fake }
end
