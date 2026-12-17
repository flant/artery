# frozen_string_literal: true

require 'concurrent'
require 'nats/client'

module Artery
  module Backends
    class NATSPure < Base
      PERMISSIONS_VIOLATION = /'Permissions Violation/i.freeze
      # nats-server quotes the subject as Go does, escaping quotes and backslashes.
      DENIED_SUBJECT = /Permissions Violation for .*? (?:to|of) ("(?:[^"\\]|\\.)*")/i.freeze
      ERROR_QUEUE_SIZE = 100
      GO_ESCAPES = { 'a' => "\a", 'b' => "\b", 'f' => "\f", 'n' => "\n", 'r' => "\r", 't' => "\t", 'v' => "\v" }.freeze

      # nats-pure (2.0-2.8) treats every -ERR from a server with authentication as an authentication error:
      # it drops the connection and removes the server from the pool once a reconnect attempt fails,
      # so a single denied publish or subscription can close the client for good. nats-server keeps the
      # connection open after a permissions violation, so only the error callback is called, as nats.go does.
      module PermissionViolationHandling
        private

        def process_err(err)
          return super unless PERMISSIONS_VIOLATION.match?(err.to_s)

          error = ::NATS::IO::ServerError.new(err)
          synchronize { @last_err = error }
          err_cb_call(self, error, nil)
        end
      end

      # NATS clears subscriptions on close. Only the request inbox can be recreated automatically.
      module ClientTracking
        attr_reader :subscribed, :reconnect_exhausted

        def subscribe(...)
          @subscribed = true
          super
        end

        # The pool can also be temporarily empty during a manual close mid-reconnect.
        # Capture the cause before nats-pure flushes pending writes and can replace it with EPIPE.
        def close(...)
          @reconnect_exhausted = server_pool.empty? && last_error.is_a?(::NATS::IO::NoServersError)
          super
        end
      end

      ConnectionAttempt = Struct.new(:error)
      private_constant :ConnectionAttempt

      def initialize(config = {})
        super
        @mode = :client
        @state_lock = Mutex.new
        @connect_lock = Mutex.new
        @connect_attempt = ConnectionAttempt.new
      end

      def client
        @client || connect_client
      end

      # Error handlers of the application run on their own thread, in order: on the reading thread of nats-pure a
      # slow handler would hold back the replies to other requests. Reports beyond the queue are dropped.
      def error_reporter
        @error_reporter ||= Concurrent::ThreadPoolExecutor.new(
          min_threads: 0, max_threads: 1, max_queue: ERROR_QUEUE_SIZE, fallback_policy: :discard
        )
      end

      delegate :connected?, :connecting?, :subscribe, :flush, to: :client

      def connect
        @state_lock.synchronize { @mode = :client if @mode == :stopped }
        connect_client
      end

      def stop
        connection = @state_lock.synchronize do
          @mode = :stopped
          @client
        end
        connection&.close
        @error_reporter&.shutdown
        @error_reporter = nil
      end

      def start
        @state_lock.synchronize { @mode = :service }
        connect_client

        yield

        sleep 0.1 until @mode == :stopped
      end

      def request(route, data, opts = {})
        opts[:timeout] ||= Artery.request_timeout
        response = client_for_send.request route, data, **opts
        yield response.data
      rescue ::NATS::Timeout
        yield(TimeoutError.new(request: { route: route, data: data }))
      rescue ::NATS::IO::NoRespondersError
        yield(NoRespondersError.new("No responders for #{route}", request: { route: route, data: data }))
      end

      def publish(route, data)
        client_for_send.publish route, data
      end

      private

      # Never replay a failed request or publication on the replacement connection.
      def client_for_send
        connection = client
        return connection unless connection.closed?

        schedule_recovery(connection)
        raise ::NATS::IO::ConnectionClosedError
      end

      # Capture the attempt before waiting for the lock. If it fails, its waiters
      # receive the same error without each spending the full retry budget.
      def connect_client
        attempt = @connect_attempt
        connection = @connect_lock.synchronize do
          raise ::NATS::IO::ConnectionClosedError if @mode == :stopped
          raise attempt.error if attempt.error

          if !@client || @client.closed?
            open_client
          else
            @client.connect unless @client.connected?
            @client
          end
        end
        raise ::NATS::IO::ConnectionClosedError unless connection

        Artery::Instrumentation.instrument(
          :connection, state: :connected, server: sanitized_server(connection.connected_server)
        )
        connection
      end

      # Reopening a closed client clears the reply map of requests still waiting for a timeout.
      # Keep the new client private until it is ready, and discard it if stop won the race.
      def open_client
        client = ::NATS.connect(options)
        client.extend(PermissionViolationHandling)
        client.extend(ClientTracking)
        client.on_error { |_nc, error, _sub| report_error(error) }
        client.on_reconnect { report_reconnection(client) }
        client.on_disconnect { Artery::Instrumentation.instrument(:connection, state: :disconnected) }
        client.on_close { Artery::Instrumentation.instrument(:connection, state: :closed) }
        return client if @state_lock.synchronize { @client = client unless @mode == :stopped }

        client.close
        nil
      rescue StandardError => e
        @connect_attempt.error = e
        @connect_attempt = ConnectionAttempt.new
        raise
      end

      def report_reconnection(client)
        Artery::Instrumentation.instrument(
          :connection, state: :reconnected, server: sanitized_server(client.connected_server)
        )
      end

      # A worker or publisher started with #start owns its connection and has its own lifecycle.
      def schedule_recovery(connection)
        return if connection.subscribed || !connection.reconnect_exhausted
        return unless connection.options[:max_reconnect_attempts].positive?

        @state_lock.synchronize do
          return unless @mode == :client && @client.equal?(connection)
          return if @recovery&.alive?
          return if @retry_after && Process.clock_gettime(Process::CLOCK_MONOTONIC) < @retry_after

          @recovery = Thread.new { recover_connection(connection) }
        end
      end

      def recover_connection(connection)
        replacement = @connect_lock.synchronize do
          return unless @mode == :client && @client.equal?(connection) && connection.closed? && !connection.subscribed

          open_client
        end
        report_reconnection(replacement) if replacement
      rescue StandardError => e
        @retry_after = Process.clock_gettime(Process::CLOCK_MONOTONIC) + [config[:reconnect_timeout].to_f, 1].max
        Artery.logger.warn "[Artery] NATS recovery failed: #{e.class}"
      end

      # Reports errors sent by the server. Network errors are left to the disconnect and reconnect events.
      def report_error(error)
        return unless error.is_a?(::NATS::IO::ServerError) || error.is_a?(::NATS::IO::AuthError)

        # nats-pure passes these errors unraised, and error handlers need a backtrace.
        error.set_backtrace(caller) unless error.backtrace
        # nats-pure reads the error as bytes; nats-server sends UTF-8.
        message = error.message.to_s.dup.force_encoding(Encoding::UTF_8).scrub
        subject = denied_subject(message)
        error_class = PERMISSIONS_VIOLATION.match?(message) ? PermissionError : BackendError

        reported = error_class.new("NATS server error: #{message}", original_exception: error, subject: subject)
        error_reporter.post { handle_reported_error(reported) }
        Artery::Instrumentation.instrument(:connection, state: :error, error: message, subject: subject)
      rescue StandardError => e
        # Raised on the reading thread, it would make nats-pure reconnect.
        begin
          warn "[Artery] Failed to log NATS error #{error.inspect}: #{e.inspect}"
        rescue StandardError
          # stderr is gone as well
        end
      end

      # The application executor returns what the handler checked out, such as a database connection, since the
      # reporting thread outlives the report.
      def handle_reported_error(error)
        if defined?(::Rails.application.executor)
          ::Rails.application.executor.wrap { Artery.handle_error(error) }
        else
          Artery.handle_error(error)
        end
      rescue StandardError => e
        Artery.logger.error "Failed to report NATS error #{error.inspect}: #{e.inspect}"
      end

      # Unquotes the subject as Go's strconv.Quote quotes it, keeping printable UTF-8.
      def denied_subject(message)
        quoted = message[DENIED_SUBJECT, 1]
        quoted && quoted[1..-2].gsub(/\\(x\h{2}|u\h{4}|U\h{8}|.)/) do
          code = Regexp.last_match(1)
          code.length > 1 ? [code[1..].hex].pack('U') : GO_ESCAPES.fetch(code, code)
        end
      end

      # Returns server address without credentials, so they never reach instrumentation subscribers (logs).
      def sanitized_server(server)
        return server if server.nil?

        uri = server.is_a?(URI::Generic) ? server.dup : URI.parse(server.to_s)
        uri.password = nil
        uri.user = nil
        uri
      rescue URI::InvalidURIError
        nil
      end

      def options
        options = {}

        options[:servers] = config[:servers].dup unless config[:servers].blank?
        options[:user]    = config[:user]     unless config[:user].blank?
        options[:pass]    = config[:password] unless config[:password].blank?

        options[:reconnect_time_wait]    = config[:reconnect_timeout]  unless config[:reconnect_timeout].blank?
        options[:max_reconnect_attempts] = config[:reconnect_attempts] unless config[:reconnect_attempts].blank?
        options[:custom_inbox_prefix]    = inbox_prefix if inbox_prefix

        if ENV.key?('NATS_URL')
          options[:servers] ||= []
          options[:servers] << ENV['NATS_URL']
        end

        options
      end
    end
  end
end
