# frozen_string_literal: true

module Artery
  module Backends
    # For the test environment. Requests get the replies prepared with `reply` and `time_out`, an empty one
    # otherwise. The strict mode, enabled by `strict_permissions` in `backend_config` or by
    # ARTERY_STRICT_PERMISSIONS=1, raises `Artery::PermissionDenied` for a request, publish or subscription the
    # permissions file does not allow, before a prepared reply is returned; `allow` lets a test make more calls.
    class Fake < Base
      HINTS = {
        publish: 'declare the routes it requests or publishes directly with Artery.add_outgoing_routes',
        subscribe: 'subscribe with artery_watch_model in a model'
      }.freeze

      @denials = []

      class << self
        attr_reader :denials

        # The denials of any fake backend since the last call, also those the caller rescued, as a handler of a
        # subscription does, and those of a backend replaced since.
        def take_denials
          denials.slice!(0..)
        end
      end

      def initialize(config = {})
        super
        @replies = {}
        @allowed = []
        rules if strict_permissions?
      end

      def reply(route, data)
        @replies[Routing.uri(route).to_route] = data
      end

      def time_out(route)
        @replies[Routing.uri(route).to_route] = :timeout
      end

      def clear_replies
        @replies.clear
      end

      # Allows requests and publishes to subjects matching these patterns, or every call with :all, until
      # `clear_allowed`.
      def allow(*patterns)
        @allowed.concat(patterns.flatten)
      end

      def clear_allowed
        @allowed.clear
      end

      # Either setting enables it, so the environment variable works whatever the configuration says.
      def strict_permissions?
        return false if Permissions.generating?

        [config[:strict_permissions], ENV.fetch('ARTERY_STRICT_PERMISSIONS', nil)].any? do |value|
          value.to_s.in?(%w[1 true])
        end
      end

      def start(*_args); end

      def connect(*_args); end

      def subscribe(route = nil, *_args)
        check_permission(:subscribe, route)
      end

      def unsubscribe(*_args); end

      def publish(route = nil, *_args)
        check_permission(:publish, route)
      end

      def request(route, data, _opts = {})
        check_permission(:publish, route)
        return unless block_given?
        return yield unless @replies.key?(route.to_s)

        reply = @replies[route.to_s]
        return yield(TimeoutError.new(request: { route: route, data: data })) if reply == :timeout

        yield(reply.nil? || reply.is_a?(String) ? reply : reply.to_json)
      end

      def stop(*_args); end

      private

      def check_permission(operation, subject)
        return unless strict_permissions?
        return if @allowed.include?(:all) || (operation == :publish && Permissions.permitted?(@allowed, subject))
        return if Permissions.permitted?(rules.fetch(operation.to_s), subject)

        message = "#{rules['service']} has no permission to #{operation} to #{subject}: " \
                  "#{HINTS.fetch(operation)}, then rake artery:permissions:dump"
        self.class.denials << message
        raise PermissionDenied, message
      end

      # Read once, so the permissions do not change during a test run and the application need not be loaded.
      def rules
        @rules ||= JSON.parse(Permissions.file.read).tap do |rules|
          next if rules.is_a?(Hash) && rules['service'].is_a?(String) &&
                  rules.values_at('publish', 'subscribe').all? { |routes| routes.is_a?(Array) && routes.all?(String) }

          raise JSON::ParserError, 'no service with publish and subscribe lists of routes'
        end
      rescue SystemCallError, JSON::ParserError => e
        raise Error, "Strict permissions of the fake backend need #{Permissions.file}, " \
                     "written by rake artery:permissions:dump: #{e.message}"
      end
    end
  end
end
