# frozen_string_literal: true

require 'rspec/core/sandbox'

# A handler of the subscription of Recipient publishes while the strict fake backend is in use, and the example
# replaces the backend afterwards. The subscription rescues errors of handlers, so the example is run in a sandbox
# to see what the hook of artery/rspec makes of it.
describe Artery::RSpecHelpers do
  subject(:failure) do
    strict = backend
    replacement = Artery::Backends::Fake.new
    handled = message
    published = route
    RSpec::Mocks.with_temporary_scope do
      RSpec::Core::Sandbox.sandboxed do |config|
        described_class.configure(config)
        group = RSpec.describe('a handler', metadata) do
          before do
            allow(Artery).to receive_messages(backend: strict, backend_in_use: :fake)
            allow(Recipient).to receive(:create!) { Artery.publish(published, {}) }
          end

          # Runs before the hook of artery/rspec, as an after hook of an application may.
          after do
            allow(Artery).to receive(:backend).and_return(replacement)
          end

          it('handles the message') { expect { handled.subscription.handle(handled) }.not_to raise_error }
        end
        group.run
        group.examples.first.execution_result.exception
      end
    end
  end

  let(:backend) { Artery::Backends::Fake.new(strict_permissions: true) }
  let(:subscription) do
    model = Recipient # the model subscribes when it is loaded
    Artery.subscriptions.values.flatten.find { |subscription| subscription.subscriber == model }
  end
  let(:message) do
    Artery::Subscription::IncomingMessage.new(subscription, { uuid: 'recipient-1' }.with_indifferent_access, nil,
                                              'test.source.create')
  end
  let(:metadata) { {} }

  # The examples use the permissions file of the dummy application.
  around do |example|
    saved = %w[ARTERY_STRICT_PERMISSIONS ARTERY_PERMISSIONS_FILE].to_h { |name| [name, ENV.delete(name)] }
    example.run
  ensure
    saved.each { |name, value| ENV[name] = value if value }
  end

  before do
    backend.reply('test.sources.get', uuid: 'recipient-1', name: 'Recipient')
  end

  context 'when the handler publishes to a route it has not declared' do
    let(:route) { 'billing.invoice.paid' }

    it 'fails the example on the rescued denial' do
      expect(failure).to have_attributes(class: Artery::PermissionDenied,
                                         message: a_string_including('denied calls', 'billing.invoice.paid'))
    end
  end

  context 'when the handler publishes to a declared route' do
    let(:route) { 'test.source.create' }

    it { is_expected.to be_nil }
  end

  context 'when the example checks the denial itself' do
    let(:route) { 'billing.invoice.paid' }
    let(:metadata) { { artery_denials: true } }

    it { is_expected.to be_nil }
  end
end
