# frozen_string_literal: true

describe Artery::Sync do
  let(:synchronized) { [] }
  let(:subscriptions) { [] }
  let(:logger) { ActiveSupport::TaggedLogging.new(Logger.new(nil)) }

  before do
    allow(Artery).to receive_messages(logger: logger)
    allow(Artery).to receive(:handle_error)
    allow(logger).to receive(:error)
    allow(Artery).to receive(:subscriptions).and_return(
      subscriptions.to_h { |subscription| [subscription.uri, [subscription]] }
    )
  end

  # Sync runs the subscriptions in a fiber, where the first call of a `let` fails in rspec-core.
  def subscription(model, result)
    uri = Artery::Routing.uri("other.#{model}.*")
    calls = synchronized
    instance_double(Artery::Subscription, subscriber: model.to_s.classify, uri: uri).tap do |subscription|
      allow(subscription).to receive(:synchronize!) do
        calls << model
        result.is_a?(Exception) ? raise(result) : result
      end
    end
  end

  describe '.run' do
    subject(:run) { described_class.run([]) }

    context 'when every synchronization completes' do
      let(:subscriptions) { [subscription(:sources, true), subscription(:items, true)] }

      it 'returns true' do
        expect(run).to be(true)

        expect(synchronized).to eq(%i[sources items])
        expect(logger).not_to have_received(:error)
      end
    end

    context 'when a synchronization fails' do
      let(:subscriptions) { [subscription(:sources, false), subscription(:items, true)] }

      it 'synchronizes the rest, logs the failed one and returns false' do
        expect(run).to be(false)

        expect(synchronized).to eq(%i[sources items])
        expect(logger).to have_received(:error).with('Synchronization failed: <Source> [other.sources.*]')
      end
    end

    context 'when a synchronization raises' do
      let(:subscriptions) { [subscription(:sources, RuntimeError.new('boom')), subscription(:items, true)] }

      it 'reports the exception, synchronizes the rest and returns false' do
        expect(run).to be(false)

        expect(synchronized).to eq(%i[sources items])
        expect(Artery).to have_received(:handle_error).with(
          an_instance_of(Artery::Error).and(having_attributes(message: /<Source> \[other.sources.\*\].*boom/))
        )
      end
    end

    context 'when nothing is to be synchronized' do
      it 'returns true' do
        expect(run).to be(true)
      end
    end
  end

  describe '#execute' do
    let(:subscriptions) { [subscription(:sources, RuntimeError.new('boom')), subscription(:items, true)] }

    it 'raises the exception of a synchronization, as the worker expects' do
      expect { described_class.new('worker').execute }.to raise_error(RuntimeError, 'boom')

      expect(synchronized).to eq(%i[sources])
    end
  end
end
