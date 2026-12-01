# frozen_string_literal: true

require 'artery'

module Artery
  # Helpers for the fake backend, enabled by `require 'artery/rspec'` in the RSpec setup.
  module RSpecHelpers
    def self.configure(config)
      config.include self
      # The backend that got the allowance, also when the example has replaced `Artery.backend` since.
      config.after { Array(@artery_allowed_backends).uniq.each(&:clear_allowed) }
      config.after { |example| RSpecHelpers.check_denials(example) }
    end

    # Fails the example on a call the fake backend denied, also when the code rescued the error, as a handler of a
    # subscription does. An example that checks a denial itself is marked with `artery_denials: true`.
    def self.check_denials(example)
      return unless Artery.backend_in_use == :fake

      denials = Artery.backend.take_denials
      return if denials.empty? || example.metadata[:artery_denials]

      raise PermissionDenied, "Artery denied calls of this example:\n#{denials.join("\n")}"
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
