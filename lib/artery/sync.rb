# frozen_string_literal: true

module Artery
  class Sync
    attr_accessor :sync_id

    def initialize(sync_id)
      @sync_id = sync_id
    end

    # Returns the subscriptions whose synchronization failed. An exception stops the synchronization, unless
    # continue_on_error is set: then it is reported to Artery.handle_error and the next subscription is synchronized.
    def execute(services = nil, continue_on_error: false)
      services = Array.wrap(services).map(&:to_sym)
      subscriptions_on_services = services.blank? ? Artery.subscriptions : Artery.subscriptions_on(services)

      if subscriptions_on_services.blank?
        Artery.logger.warn 'No suitable subscriptions defined, exiting...'
        return []
      end

      @sync_fiber = Fiber.new do # all synchronization inside must be synchronous
        subscriptions_on_services.values.flatten.uniq.reject do |subscription|
          synchronize(subscription, continue_on_error)
        end
      end
      @sync_fiber.resume
    end

    # Returns false when a synchronization failed, for the exit status of artery-sync.
    def self.run(subscriptions)
      sync_id = SecureRandom.hex
      Artery.logger.tagged('Sync', sync_id) do
        failed = Artery::Sync.new(sync_id).execute(subscriptions, continue_on_error: true)
        if failed.any?
          Artery.logger.error "Synchronization failed: #{failed.map { |s| "<#{s.subscriber}> [#{s.uri}]" }.join(', ')}"
        end
        failed.empty?
      ensure
        Artery.clear_synchronizing_subscriptions!
      end
    end

    private

    def synchronize(subscription, continue_on_error)
      subscription.synchronize!
    rescue StandardError => e
      raise unless continue_on_error

      Artery.handle_error Error.new("Synchronization of <#{subscription.subscriber}> [#{subscription.uri}] failed: " \
                                    "#{e.inspect}", original_exception: e)
      false
    end
  end
end
