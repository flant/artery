# frozen_string_literal: true

module Artery
  module Backends
    # For the test environment. Requests get the replies prepared with `reply` and `time_out`, an empty one
    # otherwise. The strict mode, enabled by `strict_permissions` in `backend_config` or by
    # ARTERY_STRICT_PERMISSIONS=1, raises `Artery::PermissionDenied` for a request, publish or subscription the
    # service has no permission for in `Artery::Permissions`, before a prepared reply is returned.
    class Fake < Base
      HINTS = {
        publish: 'declare the routes it requests or publishes directly with Artery.add_outgoing_routes',
        subscribe: 'subscribe with artery_watch_model in a model'
      }.freeze

      def initialize(config = {})
        super
        @replies = {}
        @loading = Monitor.new
        return if !strict_permissions? || Artery.service_name?

        raise Error, 'Strict permissions of the fake backend need Artery.service_name'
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

      # Either setting enables it, so the environment variable works whatever the configuration says.
      def strict_permissions?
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

        return if loading_application?
        return if Permissions.new.permits?(operation, subject)

        raise PermissionDenied, "#{Artery.service_name} has no permission to #{operation} to #{subject}: " \
                                "#{HINTS.fetch(operation)}"
      end

      # Loads the application once and tells whether the call comes from that load. Models and subscriptions
      # register when their classes load, and tests load them lazily; other threads wait for the load. Calls made by
      # the load itself, from a load hook, are not checked: the registry is not complete yet. A failed load is
      # retried by the next check.
      def loading_application?
        @loading.synchronize do
          return @application_loading if @application_loading || @application_loaded

          begin
            @application_loading = true
            Permissions.load_application
            @application_loaded = true
          ensure
            @application_loading = false
          end
          false
        end
      end
    end
  end
end
