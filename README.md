# Artery
Main messaging system between Rails [micro]services implementing message bus pattern on NATS (for now).

## Usage
How to use my plugin.

## Installation
Add this line to your application's Gemfile:

```ruby
gem 'artery'
```

And then execute:
```bash
$ bundle
```

Or install it yourself as:
```bash
$ gem install artery
```

Then install migrations and run (if using ActiveRecord):
```bash
$ rake artery:install:migrations
$ rake db:migrate
```

## Request errors

If a subscription raises an unhandled exception, the worker reports it and runs the remaining subscriptions for that delivery. If no handler published to the request's reply inbox through `Artery.publish` during synchronous dispatch, the worker replies with `{"error":"internal_error"}`. The requester receives an `Artery::RequestError` through `on.error`.

An explicit success or error reply takes precedence over this fallback. If all handlers finish normally without replying, the requester still waits for its timeout. Replies from other processes or asynchronous jobs are outside the worker's tracking scope.

## NATS connection recovery

The NATS client first uses its normal reconnect policy (`ARTERY_RECONNECT_ATTEMPTS`, 10 by default). If it exhausts those attempts and closes, the next `Artery.request` or `Artery.publish` starts a new connection in the background. That call and any others arriving before the connection is ready raise `NATS::IO::ConnectionClosedError`. Artery never replays them.

Only one recovery attempt runs at a time. If it fails, another request or publication can trigger recovery after `ARTERY_RECONNECT_TIMEOUT` seconds (at least one second). This applies to clients without application subscriptions. Workers, publishers run with `Artery.start`, explicitly stopped clients and clients with retries disabled keep their existing behavior.

The initial connection is synchronous. Concurrent callers share its result. If it fails, all waiting callers receive the error and a later call can try again.

## Synchronization

`artery-sync [service ...]` synchronizes the subscriptions with `synchronize` or `synchronize_updates`, all of them or only those on the given services. A failed synchronization is reported through the error handler, and the rest still run: a request that times out, finds no responders or gets an error reply, a response in a wrong format, or an exception while handling it, including the request for the attributes of an update. A synchronization of updates stops at the first update whose attributes it requested and failed to get or handle: it saves the index of the last update handled before it, and the next run requests the updates again from the failed one. While the failure repeats, for example a handler error on one object, the subscription receives no updates after it. To move past such an update, call `Model.artery_resync!` when the subscription has `synchronize`: it requests all objects again. Otherwise set the `latest_index` of the subscription to the `_index` of the failed update, which the error context has in `subscription.data` (`extra.artery` in Sentry): `Model.artery[:subscriptions].detect { ... }.info.update!(latest_index: <_index>)`. The next run requests the updates after it, and the failed update is not handled. A `not_found` reply to that request skips the update and is not a failure. Any other exception while handling an update keeps the index before the page of updates, and the next run requests that page again.

If any synchronization failed, the command ends with the log line `Synchronization failed: <Subscriber> [route], ...` and exits with status 1. Otherwise it exits with 0, also when there is nothing to synchronize or another process is synchronizing a subscription. A retry of the Kubernetes Job requests the failed update again, so a Job completes once the failure is gone.

## Code reloading

The worker picks up reloaded handlers of its models but subscribes to NATS subjects only on start. After adding or removing a subscription route, restart `artery-worker`: until then a new route gets no messages, and a request on a removed one may reach this worker and time out.

## NATS permissions

Artery works with NATS users whose permissions allow only the subjects of their service.

- Replies to `Artery.request` arrive on inbox subjects under `_INBOX.<service_name>`, or under `_INBOX` if `service_name` is not configured. Set `inbox_prefix` in `backend_config` or `ARTERY_INBOX_PREFIX` to use another prefix. A restricted user needs `subscribe` on `<prefix>.>` to receive replies, and `publish` on the prefixes of its requesters to answer them: `_INBOX.>` while they keep prefixes under `_INBOX`. NATS `allow_responses` is a narrower alternative to that `publish`, allowing only replies to received requests, limited in number and time, so a late or repeated reply is denied. With the default prefix of a service named by one token, the reply subject of a request has four tokens, `_INBOX.<service_name>.<connection>.<request>` (three with `old_style`), so an ACL such as `_INBOX.*.*` no longer matches it.
- When the server denies a publish or a subscription, the connection stays open. The error is logged at once and reported through the error handler as `Artery::PermissionError` with the denied subject in its context. The error handler runs on its own thread, so a slow handler delays no replies, and on Rails 5 and later inside the Rails executor, so database connections it uses go back to the pool. Reports still pending when the process exits, or beyond 100 pending ones, reach only the log. Other server errors on an established connection, such as a failed authentication on reconnect, are reported as `Artery::BackendError`. A stale connection only reconnects, and a failure of the first connect is still raised by `Artery.connect`.
- A request to a denied subject fails with `Artery::TimeoutError` after the request timeout, so `artery-sync` on a denied route exits with status 1.
- On start, the worker waits until the server has processed its subscriptions, so a denied subscription is reported right away. A denied subscription is not retried until the connection is re-established. This includes the reply inbox, which every process subscribes to once, on its first request (unless requests use `old_style`): once the permissions are fixed, restart every process that was denied, not only the worker.

### Generating permissions

`rake artery:permissions` loads the application and prints its user entry for the `authorization.users` list of `nats.conf`. The subjects come from:

- `Artery.models`, the classes that call `artery_model`: a source model publishes its events;
- `Artery.subscriptions`: the worker subscribes to them, and a subscription requests `get`, `get_updates` and `get_all` of the watched model as its handlers and synchronization options need;
- health checks: `healthz.check` of the service itself, of `ARTERY_CHECK_ESSENTIAL_SERVICES` and of the services it subscribes to;
- the inbox prefix described above: `subscribe` on it, and `publish` on it as well when it is outside `_INBOX`, so the service can answer itself;
- outgoing routes declared by the application or by gems.

The service subscribes to its whole namespace, `<service>.>`: its requests such as `get`, its health checks, the events of its own models it watches and its other subscriptions there, so a new request it answers needs no change of the `subscribe` list. Routes outside the namespace are listed apart: subscriptions to other services, and the inbox prefix unless it lies inside the namespace (`_INBOX.<service>` does not). Subjects the service publishes stay listed one by one, so a new source model still adds its events to `publish`. The task fails when the service name cannot name a namespace: it is not one NATS token (it contains a dot, `*`, `>` or whitespace), it is `_INBOX` or it starts with `$`.

Routes requested or published directly with `Artery.request` or `Artery.publish` are not visible from models and subscriptions. Declare them, for example in an initializer; a gem declares its own the same way:

```ruby
Artery.configure do |config|
  config.add_outgoing_routes 'other_service.events.new', 'another_service.tokens.issue'
end
```

Declare the same way the inbox prefixes of requesters outside `_INBOX` (`REPLIES.other_service.>`), and `<service>.healthz.check` of a service that `artery-check <service>` checks while the service neither subscribes to it nor lists it in `ARTERY_CHECK_ESSENTIAL_SERVICES`.

Subscriptions made with `Artery.subscribe` outside models are not included, unless they lie in the namespace of the service.

The user is named after the service; pass another name as the second task argument. Nothing is read from the connection credentials. The password is a reference to a variable holding its bcrypt hash, `$<SERVICE>_PASSWORD_HASH` by default; pass another name as the first task argument. Routes are sorted and unique, so the output can be compared with the configuration by a diff. Run the task with `ARTERY_CHECK_ESSENTIAL_SERVICES` set as in the deployment.

When a source model is removed or renamed, keep its old route until the old processes are stopped and the publisher has sent the messages already queued for it.

```console
$ bundle exec rake "artery:permissions[MY_SERVICE_NATS_PASSWORD_HASH]"
{
  "user": "my_service",
  "password": $MY_SERVICE_NATS_PASSWORD_HASH,
  "permissions": {
    "publish": {
      "allow": [
        "_INBOX.>",
        "my_service.healthz.check",
        "other_service.healthz.check",
        "other_service.projects.get",
        "other_service.projects.get_all",
        "other_service.projects.get_updates"
      ]
    },
    "subscribe": {
      "allow": [
        "_INBOX.my_service.>",
        "my_service.>",
        "other_service.project.*"
      ]
    }
  }
}
```

### Checking permissions in tests

`rake artery:permissions:dump` writes the subjects of the service to `config/artery_permissions.json` (`ARTERY_PERMISSIONS_FILE` sets another path), and `rake artery:permissions:check` fails with the difference when the committed file is out of date, for example in CI. The file holds the same routes as the `nats.conf` entry, so a change to them, also one brought by an update of a gem, shows up as a diff.

The `fake` backend answers requests without NATS: with the reply prepared for the route, or an empty one.

```ruby
# spec/rails_helper.rb
require 'artery/rspec'
Artery.use_backend :fake

# in a test
Artery.backend.reply('other_service.permission.effective_permissions', permissions: %w[read])
Artery.backend.time_out('other_service.users.get')
Artery.backend.clear_replies # after each test
```

With `ARTERY_STRICT_PERMISSIONS=1`, or `strict_permissions: true` in `backend_config`, requests, publishes and subscriptions outside the permissions file raise `Artery::PermissionDenied`, before a prepared reply is returned. The backend reads the file when it is built and fails if the file is missing; it does not load the application.

`allow_artery('other_service.users.*')` from `artery/rspec` allows requests and publishes to matching subjects for the current example, and `allow_artery(:all)` allows every call; prepared replies are unaffected.

```sh
ARTERY_STRICT_PERMISSIONS=1 bundle exec rspec
```

With `artery/rspec`, an example also fails when the backend denied a call that the code rescued, as the handler of a subscription does; mark an example that checks a denial itself with `artery_denials: true`.

Only calls the tests reach are checked, and stubs of `Artery.request` bypass the backend and its check.

## Publishing modes

Artery supports two modes for publishing messages to NATS:

### Inline mode (`inline_publish = true`, default)

Messages are published directly from the `after_commit` callback. No additional processes required -- convenient for development and testing. However, under high concurrency `after_commit` callbacks can execute out of order across transactions, which may lead to incorrect `_previous_index` values. **Recommended for development only.**

### Publisher mode (`inline_publish = false`)

A separate Publisher process polls `artery_messages` for committed messages. It assigns increasing indexes per model and stores them before sending the batch. A message that commits late receives a new stream index, even if its database ID is lower than those already sent. Live events and `get_updates` use the same indexes. The message insert remains part of the source transaction. **Recommended for production.**

To upgrade an existing publisher-mode deployment:

1. Stop the old publisher before running the migration. If it sends a message with an empty publication index after backfill, the upgraded publisher will send that message again under a new index.
2. Run the Artery migration. Writers can continue inserting rows. The migration preserves existing stream indexes and leaves rows beyond its initial ID cutoff for the upgraded publisher.
3. Upgrade the other processes, including those that serve `get_updates`. Then start the upgraded publisher to drain the queue.

New inline messages store their database ID as their publication index. For a model without a row in `artery_model_infos`, the first publisher starts at the latest indexed inline message. For an existing row with `last_published_id = 0`, publisher initialization uses the stored `latest_index`, which can lag behind inline delivery. When switching an inline-only model with such a row, stop inline publication and set its `last_published_id` to that model's `MAX(publication_index)` before starting the publisher. Use that procedure only for inline-only models with no pending publisher backlog.

Returning an existing publisher-mode stream to inline mode requires rebuilding its stream indexes and resetting subscriber cursors, because inline mode uses database IDs.

```ruby
Artery.configure do |config|
  config.inline_publish = false
end
```

Running the publisher:

```bash
$ bundle exec artery-publisher
```

The publisher uses a `concurrent-ruby` thread pool. Pool size is controlled by `RAILS_MAX_THREADS` (default 5). Each model gets its own thread that polls for unpublished messages.

## Admin interface

In admin interface you can list your artery endpoints and check their statuses.
You can mount admin ui to your routes via:
```ruby
mount Artery::Engine => '/artery'
```
And then you can access it by url `http(s)://{ your_app_url }/artery/`.

## Logging

Artery uses `ActiveSupport::Notifications` for instrumentation and `ActiveSupport::TaggedLogging` for request-scoped log tagging.

### Configuration

```ruby
Artery.configure do |config|
  config.service_name = :my_service

  # When true, messages are published inline from after_commit (no publisher needed).
  # Set to false in production when running the publisher process.
  # Default: true
  config.inline_publish = false

  # Log every message (publish/request/subscribe/response).
  # When false, only lifecycle events (errors, sync, connect/disconnect) are logged.
  # Default: true
  config.log_messages = true

  # Maximum bytes of message body included in logs.
  # nil = no limit (full dumps). Default: nil
  config.message_body_max_size = 1024
end
```

### Log levels

| Level | What is logged |
|-------|----------------|
| `debug` | Message payloads (request, publish, received, response), skip reasons, sync page details |
| `info` | Lifecycle events: backend connected/reconnected, worker started, sync started/completed |
| `warn` | Backend disconnected, request errors, no subscriptions defined |
| `error` | Exception handling (via `ErrorHandler`/`SentryErrorHandler`), errors sent by the backend server |

### Request-scoped tagging

All logs emitted during message processing are automatically tagged with the request ID (`reply_to` or a generated hex ID). This includes nested operations (enrich, sub-requests) and any Rails logs (e.g., ActiveRecord queries) that go through the shared logger:

```
[Artery] [Worker] [abc123] [INBOX.xyz789] [RECV] <svc.model.update> {"uuid":"..."}
[Artery] [Worker] [abc123] [INBOX.xyz789]   Source Load (0.5ms)  SELECT ...
[Artery] [Worker] [abc123] [INBOX.xyz789] [DONE] <svc.model.update> (12.3ms)
```

On Rails 7.0+ with `config.active_support.isolation_level = :fiber`, this tagging is fiber-safe.

### Instrumentation events

All events follow the `event_name.artery` convention. You can subscribe to them for metrics, tracing, or custom logging:

```ruby
ActiveSupport::Notifications.subscribe('request.artery') do |event|
  StatsD.measure('artery.request', event.duration, tags: { route: event.payload[:route] })
end
```

Available events (each uses a `stage:`, `state:`, or `action:` payload key to distinguish sub-stages):

| Event | Key | Values | Other payload | Description |
|-------|-----|--------|---------------|-------------|
| `request.artery` | `stage` | `:sent` | `route`, `data` | Outbound request sent |
| | | `:response` | `route`, `data` | Response received |
| | | `:error` | `route`, `error` | Request timeout or error (always logged) |
| `publish.artery` | — | — | `route`, `data` | Fire-and-forget publish |
| `message.artery` | `stage` | `:received` | `route`, `data`, `request_id` | Incoming message |
| | | `:handled` | `route`, `request_id` | Finished processing (block, has duration) |
| | | `:skipped` | `reason` | Message skipped |
| `sync.artery` | `stage` | `:receive_all` | `route` | Full sync (block, has duration) |
| | | `:receive_updates` | `route` | Incremental sync (block, has duration) |
| | | `:page` | `route`, `page` | Page received |
| | | `:continue` | — | Not all updates received, continuing |
| `connection.artery` | `state` | `:connected` | `server` | Connected to backend |
| | | `:disconnected` | — | Disconnected from backend |
| | | `:reconnected` | `server` | Reconnected to backend |
| | | `:closed` | — | Connection closed |
| | | `:error` | `error`, `subject` | Error sent by the server; `subject` is set for a denied publish or subscription |
| `worker.artery` | `action` | `:started` | `worker_id` | Worker started |
| | | `:subscribing` | `route` | Subscribing to route |
| `lock.artery` | `state` | `:waiting` | `latest_index` | Waiting for subscription lock |
| | | `:acquired` | `latest_index` | Lock acquired |
| `publisher.artery` | `action` | `:started` | — | Publisher loop started |
| | | `:model_started` | `model` | Model polling thread started |
| | | `:publishing` | `model`, `count` | Batch published (block, has duration) |
| | | `:error` | `model`, `error` | Publisher error for model |

## Contributing
Contribution directions go here.

## License
The gem is available as open source under the terms of the [MIT License](http://opensource.org/licenses/MIT).
