# frozen_string_literal: true

describe Artery::Permissions do
  let(:get_subscription) do
    instance_double(Artery::Subscription, uri: Artery::Routing.uri(model: :sources, action: :get),
                                          requested_routes: [])
  end
  let(:watch_subscription) do
    instance_double(Artery::Subscription, uri: Artery::Routing.uri(service: :bush, model: :user, action: '*'),
                                          requested_routes: %w[bush.users.get_updates bush.users.get])
  end
  let(:backend) { instance_double(Artery::Backends::NATSPure, inbox_prefix: '_INBOX.test') }

  before do
    stub_const('Artery::Check::ESSENTIAL_SERVICES', %w[billing])
    allow(Artery).to receive_messages(
      models: [class_double(Source, artery_source_model?: true, artery_model_name: :source),
               class_double(Recipient, artery_source_model?: false, artery_model_name: :recipient)],
      subscriptions: { get_subscription.uri => [get_subscription], watch_subscription.uri => [watch_subscription] },
      outgoing_routes: %w[license.licenses.daas_tokens test.healthz.check],
      backend: backend
    )
  end

  describe '#publish' do
    subject { described_class.new.publish }

    let(:routes) do
      %w[
        _INBOX.>
        billing.healthz.check
        bush.healthz.check
        bush.users.get
        bush.users.get_updates
        license.licenses.daas_tokens
        test.healthz.check
        test.source.*
      ]
    end

    it { is_expected.to eq(routes) }

    context 'with a subscription to every service' do
      let(:watch_subscription) do
        instance_double(Artery::Subscription, uri: Artery::Routing.uri(service: '*', model: :user, action: '*'),
                                              requested_routes: [])
      end

      it { is_expected.not_to include('*.healthz.check') }
    end

    context 'with an own inbox prefix outside _INBOX' do
      let(:backend) { instance_double(Artery::Backends::NATSPure, inbox_prefix: 'REPLIES.test') }

      it { is_expected.to include('_INBOX.>', 'REPLIES.test.>') }
    end
  end

  describe '#subscribe' do
    subject { described_class.new.subscribe }

    it { is_expected.to eq(['_INBOX.test.>', watch_subscription.uri.to_route, 'test.>']) }

    context 'without inbox prefix' do
      let(:backend) { instance_double(Artery::Backends::NATSPure, inbox_prefix: nil) }

      it { is_expected.to include('_INBOX.>') }
    end

    context 'with an inbox prefix inside the namespace of the service' do
      let(:backend) { instance_double(Artery::Backends::NATSPure, inbox_prefix: 'test.replies') }

      it { is_expected.to eq([watch_subscription.uri.to_route, 'test.>']) }
    end

    context 'with subscriptions to its own events and to services named alike' do
      let(:watch_subscription) do
        instance_double(Artery::Subscription, uri: Artery::Routing.uri(service: :test, model: :source, action: '*'),
                                              requested_routes: [])
      end
      let(:alike_subscriptions) do
        %i[testing * test_old].map do |name|
          uri = Artery::Routing.uri(service: name, model: :source, action: '*')
          [uri, [instance_double(Artery::Subscription, uri: uri, requested_routes: [])]]
        end
      end

      before do
        allow(Artery).to receive(:subscriptions).and_return(
          { get_subscription.uri => [get_subscription], watch_subscription.uri => [watch_subscription] }
            .merge(alike_subscriptions.to_h)
        )
      end

      it { is_expected.to eq(%w[*.source.* _INBOX.test.> test.> test_old.source.* testing.source.*]) }
    end

    context 'with a service name that cannot name a namespace' do
      ['*', '>', 'other.test', 'other*', 'test 1', "test\t", '', '_INBOX', '$SYS'].each do |name|
        it "refuses #{name.inspect}" do
          allow(Artery).to receive(:service_name).and_return(name)
          expect { described_class.new.subscribe }.to raise_error(ArgumentError, /cannot name a NATS namespace/)
        end
      end
    end
  end

  describe '.generate' do
    subject { described_class.generate { described_class.generating? } }

    before do
      allow(described_class).to receive(:load_application)
    end

    it { is_expected.to be(true) }

    context 'when the generation fails' do
      before do
        described_class.generate { raise 'failed' }
      rescue RuntimeError
        nil
      end

      it 'resets the mark' do
        expect(described_class).not_to be_generating
      end
    end
  end

  describe '#dump' do
    subject(:dumped) { JSON.parse(described_class.new.dump) }

    it 'lists the service and its subjects' do
      expect(dumped).to include('service' => 'test', 'publish' => include('test.source.*'),
                                'subscribe' => include('_INBOX.test.>'))
    end
  end

  describe '#diff' do
    subject { described_class.new.diff(written) }

    let(:written) { described_class.new.dump.sub('"test.source.*"', '"test.old.*"') }

    it { is_expected.to eq(['+ publish test.source.*', '- publish test.old.*']) }

    context 'without a written file' do
      let(:written) { '' }

      it { is_expected.to include('service: nil -> "test"', '+ subscribe _INBOX.test.>') }
    end

    context 'with a file listing the routes of the service' do
      let(:listed) { %w[test.healthz.check test.healthz.worker test.sources.get] }
      let(:written) { described_class.new.dump.sub('"test.>"', listed.map(&:inspect).join(', ')) }

      it { is_expected.to eq(['+ subscribe test.>', *listed.map { |route| "- subscribe #{route}" }]) }
    end

    context 'with a route written twice' do
      let(:written) { described_class.new.dump.sub('"_INBOX.>",', '"_INBOX.>", "_INBOX.>",') }

      it { is_expected.to contain_exactly(start_with('line 4: ')) }
    end

    context 'with a file holding null' do
      let(:written) { 'null' }

      it { is_expected.to contain_exactly(start_with('line 1: ')) }
    end

    context 'without the last line break' do
      let(:written) { described_class.new.dump.chomp }

      it { is_expected.to contain_exactly(end_with('"}" found')) }
    end

    context 'with a broken file' do
      let(:written) { '{' }

      it { is_expected.to eq(['line 1: "{\\n" expected, "{" found']) }
    end
  end

  describe '#to_nats_user' do
    subject(:entry) { described_class.new.to_nats_user }

    it { is_expected.to include(%("user": "test"), %("password": $TEST_PASSWORD_HASH)) }

    it 'puts the routes into their sections', :aggregate_failures do
      expect(entry).to match(/"publish": \{\s*"allow": \[[^\]]*"test\.source\.\*"/)
      expect(entry).to match(/"subscribe": \{\s*"allow": \[[^\]]*"_INBOX\.test\.>"/)
    end

    context 'with a password variable' do
      subject { described_class.new.to_nats_user(password_variable: 'BILLING_NATS') }

      it { is_expected.to include(%("password": $BILLING_NATS)) }
    end

    context 'with a password variable that is not a variable name' do
      subject(:entry) { described_class.new.to_nats_user(password_variable: "PASSWORD\n}") }

      it 'refuses to print the entry' do
        expect { entry }.to raise_error(ArgumentError)
      end
    end

    context 'with a service name that is not a variable name' do
      before do
        allow(Artery).to receive(:service_name).and_return(:'kibana-elasticsearch')
      end

      it { is_expected.to include(%("password": $KIBANA_ELASTICSEARCH_PASSWORD_HASH)) }
    end

    context 'with a service name starting with a digit' do
      before do
        allow(Artery).to receive(:service_name).and_return(:'2fa')
      end

      it { is_expected.to include(%("password": $_2FA_PASSWORD_HASH)) }
    end

    context 'with a user name' do
      subject { described_class.new.to_nats_user(user: 'billing_nats') }

      it { is_expected.to include(%("user": "billing_nats")) }
    end
  end

  describe '.permitted?' do
    # The permissions of a user and what nats-server 2.14.10 allowed and denied it.

    context 'when it publishes' do
      subject { published.keys.to_h { |name| [name, described_class.permitted?(publish, name)] } }

      let(:publish) { %w[exact.subject one.* tail.> mid.*.end *.lead] }
      let(:published) do
        {
          'exact.subject' => true,
          'exact.subject.more' => false,
          'exact' => false,
          'one.a' => true,
          'one.a.b' => false,
          'one' => false,
          'tail.a' => true,
          'tail.a.b.c' => true,
          'tail' => false,
          'mid.x.end' => true,
          'mid.x.y.end' => false,
          'x.lead' => true,
          'a.b.lead' => false,
          'lead' => false,
          'exact.subject.' => false,
          'one.' => false,
          '.lead' => false,
          'tail..x' => false,
          'tail.a.' => false
        }
      end

      it { is_expected.to eq(published) }
    end

    context 'when a declared pattern is malformed' do
      subject do
        denied.keys.to_h do |name|
          [name, described_class.permitted?(publish, name)]
        end
      end

      let(:denied) do
        { 'orders.events.write' => false, 'orders.events.read' => false, 'orders.events' => false, '' => false }
      end

      let(:publish) { ['orders.>.read', 'orders.events.', ''] }

      it { is_expected.to eq(denied) }
    end

    context 'when a requested subscription has a token after >' do
      subject { described_class.permitted?(%w[sub.tail.>], 'sub.tail.>.events') }

      it { is_expected.to be(false) }
    end

    context 'when it subscribes' do
      subject { subscribed.keys.to_h { |name| [name, described_class.permitted?(subscribe, name)] } }

      let(:subscribe) { %w[sub.exact sub.one.* sub.tail.> sub.*.mid] }
      let(:subscribed) do
        {
          'sub.exact' => true,
          'sub.one.a' => true,
          'sub.one.*' => true,
          'sub.one.>' => true,
          'sub.tail.a' => true,
          'sub.tail.*' => true,
          'sub.tail.>' => true,
          'sub.tail' => false,
          'sub.*' => false,
          'sub.>' => false,
          'sub.x.mid' => true,
          'sub.*.mid' => true,
          'sub.x.*' => false,
          'sub.exact.*' => false,
          'sub.*.*' => false,
          '>' => false
        }
      end

      it { is_expected.to eq(subscribed) }
    end
  end
end
