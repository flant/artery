# frozen_string_literal: true

module Artery
  # NATS subjects the service publishes to and subscribes to, derived from its models, subscriptions and
  # declared outgoing routes. Call it after the application has been eager loaded (`load_application`).
  class Permissions
    VARIABLE_NAME = /\A[A-Za-z_][A-Za-z0-9_]*\z/.freeze
    # One subject token outside the prefixes NATS reserves for replies and for itself.
    SERVICE = /\A(?!_INBOX\z|\$)[^\s.*>]+\z/.freeze
    FILE = 'config/artery_permissions.json'

    # A reference to a nats.conf variable, written unquoted.
    VariableReference = Struct.new(:name) do
      def to_json(*)
        "$#{name}"
      end
    end

    class << self
      # Whether a subject falls under a permission pattern, as nats-server checks it: `*` takes one token and `>`
      # one or more; wildcards of the subject itself, as in a subscription, count as plain tokens. An empty subject
      # or pattern, one with an empty token or with `>` before its end matches nothing: nats-server rejects such a
      # pattern in its configuration and such a subscription as an invalid subject.
      def permitted?(patterns, subject)
        patterns.any? { |pattern| match?(pattern.to_s, subject.to_s) }
      end

      def match?(pattern, subject)
        pattern_tokens = pattern.split('.', -1)
        subject_tokens = subject.split('.', -1)
        tokens = pattern_tokens + subject_tokens
        return false if pattern_tokens.empty? || subject_tokens.empty? || tokens.any?(&:empty?)
        return false if (pattern_tokens[0...-1] + subject_tokens[0...-1]).include?('>')

        pattern_tokens.each_with_index do |token, index|
          return subject_tokens.size > index if token == '>'
          return false unless token == '*' ? subject_tokens[index] : token == subject_tokens[index]
        end
        pattern_tokens.size == subject_tokens.size
      end

      # Loads every model and declaration the worker loads, also those of engines and gems: the permissions are
      # derived from them. Rails initializes rake tasks without eager loading, and the flag alone does not show
      # whether an application initialized earlier was loaded; loading again is a no-op.
      def load_application
        return unless defined?(::Rails) && ::Rails.application

        app = ::Rails.application
        ActiveSupport.run_load_hooks(:before_eager_load, app) unless app.config.eager_load
        Zeitwerk::Loader.eager_load_all if defined?(Zeitwerk::Loader)
        app.config.eager_load_namespaces.each(&:eager_load!)
      end

      # Loads the application and yields its permissions. Meanwhile the strict fake backend checks nothing, as it
      # would read the file being written, also for a request made by a load hook.
      def generate
        @generating = true
        load_application
        yield new
      ensure
        @generating = false
      end

      def generating?
        @generating
      end

      # Marks the generation before the application boots, for calls the application makes while booting.
      def generating!
        @generating = true
      end

      # The committed file with the permissions, written by `rake artery:permissions:dump` and read by the strict
      # fake backend, so tests need not load the application.
      def file
        path = ENV.fetch('ARTERY_PERMISSIONS_FILE', nil).presence || FILE
        root = defined?(::Rails) && ::Rails.application ? ::Rails.root : Pathname.pwd
        root.join(path)
      end
    end

    def service
      Artery.service_name.to_s
    end

    # The content of the permissions file: sorted, without secrets, so a change is reviewed as a diff.
    def dump
      "#{JSON.pretty_generate(service: service, publish: publish, subscribe: subscribe)}\n"
    end

    # How a written permissions file differs from the current permissions: routes it lacks (+) and has extra (-),
    # or else its first line that differs from `dump`, as for a repeated route or a broken file.
    def diff(written)
      parsed = written.present? ? JSON.parse(written) : {}
      return first_difference(written) unless parsed.is_a?(Hash)

      lines = parsed['service'] == service ? [] : ["service: #{parsed['service'].inspect} -> #{service.inspect}"]
      %w[publish subscribe].each do |section|
        previous = Array(parsed[section])
        lines += (public_send(section) - previous).map { |route| "+ #{section} #{route}" }
        lines += (previous - public_send(section)).map { |route| "- #{section} #{route}" }
      end
      lines.presence || first_difference(written)
    rescue JSON::ParserError, TypeError
      first_difference(written)
    end

    # Replies go to the inboxes of the requesters: `_INBOX.>` covers the default prefixes, and an own prefix
    # outside `_INBOX` is added so the service can answer itself. Other prefixes are declared as outgoing routes.
    def publish
      routes = ['_INBOX.>']
      routes << "#{inbox_prefix}.>" unless inbox_prefix == '_INBOX' || inbox_prefix.start_with?('_INBOX.')
      routes += healthz_services.map { |name| "#{name}.healthz.check" }
      routes += Artery.models.select(&:artery_source_model?).map { |model| "#{service}.#{model.artery_model_name}.*" }
      routes += subscriptions.values.flatten.flat_map(&:requested_routes)
      routes += Artery.outgoing_routes
      normalize(routes)
    end

    # The whole namespace of the service: its own requests, health checks and the events of its own models it
    # watches, so a new action or model needs no change of the server configuration. Routes it covers, compared by
    # tokens, are left out; routes of other services and the inbox prefix outside the namespace stay listed.
    def subscribe
      routes = ["#{inbox_prefix}.>"] + subscriptions.keys.map(&:to_route)
      normalize([namespace] + routes.reject { |route| self.class.match?(namespace, route.to_s) })
    end

    # A user entry of the `authorization.users` list of nats.conf. The password is a reference to a variable
    # holding its bcrypt hash, so no secret is printed.
    def to_nats_user(password_variable: nil, user: nil)
      password_variable ||= "#{service.upcase.gsub(/[^A-Z0-9]/, '_').sub(/\A(?=\d)/, '_')}_PASSWORD_HASH"
      unless VARIABLE_NAME.match?(password_variable)
        raise ArgumentError, "Invalid password variable name: #{password_variable.inspect}"
      end

      JSON.pretty_generate(
        user: user.presence || service,
        password: VariableReference.new(password_variable),
        permissions: { publish: { allow: publish }, subscribe: { allow: subscribe } }
      )
    end

    private

    def first_difference(written)
      expected = dump.lines
      found = written.lines
      index = expected.zip(found).index { |line, other| line != other } || expected.size
      ["line #{index + 1}: #{expected[index].inspect} expected, #{found[index].inspect} found"]
    end

    def subscriptions
      Artery.subscriptions || {}
    end

    # A wildcard in the service name would widen the namespace to other services, `_INBOX` or `$` to the replies of
    # other services or to the subjects of NATS itself, whitespace makes nats-server reject it, and Artery reads the
    # first token of a route as its service.
    def namespace
      unless SERVICE.match?(service)
        raise ArgumentError, "Service name #{service.inspect} cannot name a NATS namespace: it must be one subject " \
                             'token outside _INBOX and $'
      end

      "#{service}.>"
    end

    # nats-pure uses `_INBOX` when the backend names no prefix.
    def inbox_prefix
      Artery.backend.inbox_prefix || '_INBOX'
    end

    # Services whose health checks the service may request: itself, `Check::ESSENTIAL_SERVICES` (the default
    # list of `Check#execute`) and the services of its subscriptions (checked when the list is empty, as
    # `artery-check` without arguments does). A wildcard service names no service to check.
    def healthz_services
      subscription_services = subscriptions.keys.map(&:service).reject { |name| name.to_s == '*' }
      [service] + Artery::Check::ESSENTIAL_SERVICES + subscription_services
    end

    def normalize(routes)
      routes.map(&:to_s).uniq.sort
    end
  end
end
