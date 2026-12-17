# frozen_string_literal: true

module Nats
  module Methods
    # Hold the first connect until a second caller is waiting on the same backend.
    def overlapping_connections(backend, release)
      connect = lambda do
        backend.client
      rescue NATS::IO::AuthError => e
        e
      end

      Timeout.timeout(2) do
        opening = Thread.new(&connect)
        Thread.pass until release.num_waiting == 1
        waiting = Thread.new(&connect)
        Thread.pass until waiting.status == 'sleep'
        release.close
        [opening.value, waiting.value]
      end
    ensure
      release.close
    end
  end
end
