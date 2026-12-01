# frozen_string_literal: true

# Required by rake before the application boots: the application selects the fake backend and publishes during boot.
require 'active_support/lazy_load_hooks'

ActiveSupport.on_load(:after_initialize) do
  Artery.use_backend :fake
  Artery.publish('test.source.create', {})
end
