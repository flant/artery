# frozen_string_literal: true

describe Artery::Sync do
  let(:logger) { ActiveSupport::TaggedLogging.new(Logger.new(nil)) }
  let(:source) do
    instance_double(Artery::Subscription, subscriber: 'Source', uri: Artery::Routing.uri('other.sources.*'),
                                          synchronize!: true)
  end
  let(:item) do
    instance_double(Artery::Subscription, subscriber: 'Item', uri: Artery::Routing.uri('other.items.*'),
                                          synchronize!: true)
  end
  let(:subscriptions) { [source, item] }

  before do
    allow(Artery).to receive_messages(logger: logger)
    allow(Artery).to receive(:handle_error)
    allow(logger).to receive(:error)
    allow(Artery).to receive(:subscriptions).and_return(
      subscriptions.to_h { |subscription| [subscription.uri, [subscription]] }
    )
  end

  describe '.run' do
    subject(:run) { described_class.run([]) }

    context 'when every synchronization completes' do
      it 'returns true and logs no failure', :aggregate_failures do
        expect(run).to be(true)
        expect(logger).not_to have_received(:error)
      end
    end

    context 'when a synchronization fails' do
      before do
        allow(source).to receive(:synchronize!).and_return(false)
      end

      it 'synchronizes the rest, logs the failed subscription and returns false', :aggregate_failures do
        expect(run).to be(false)
        expect(item).to have_received(:synchronize!)
        expect(logger).to have_received(:error).with('Synchronization failed: <Source> [other.sources.*]')
      end
    end

    context 'when a synchronization raises' do
      before do
        allow(source).to receive(:synchronize!).and_raise(RuntimeError, 'boom')
      end

      it 'reports the exception, synchronizes the rest and returns false', :aggregate_failures do
        expect(run).to be(false)
        expect(item).to have_received(:synchronize!)
        expect(Artery).to have_received(:handle_error).with(
          an_instance_of(Artery::Error).and(having_attributes(message: /<Source> \[other.sources.\*\].*boom/))
        )
      end
    end

    context 'when a synchronization raises and the error handler fails' do
      before do
        allow(source).to receive(:synchronize!).and_raise(RuntimeError, 'boom')
        allow(Artery).to receive(:handle_error).and_raise(RuntimeError, 'handler failed')
      end

      it 'logs the failed report, synchronizes the rest and returns false', :aggregate_failures do
        expect(run).to be(false)
        expect(item).to have_received(:synchronize!)
        expect(logger).to have_received(:error).with(/Failed to report .*boom.*handler failed/)
      end
    end

    context 'when nothing is to be synchronized' do
      let(:subscriptions) { [] }

      it { is_expected.to be(true) }
    end

    context 'when no subscription is defined and services are given' do
      subject(:run) { described_class.run(['other']) }

      before do
        allow(Artery).to receive(:subscriptions).and_return(nil)
      end

      it { is_expected.to be(true) }
    end

    # A broadcast logger runs the block of #tagged once per tagged sink and returns an Array of the results.
    context 'when the first logger of Artery is a broadcast to several tagged loggers' do
      let(:rails_logger) do
        ActiveSupport::BroadcastLogger.new(*Array.new(2) { ActiveSupport::TaggedLogging.new(Logger.new(nil)) })
      end

      around do |example|
        defined = Artery.instance_variable_defined?(:@logger)
        saved = Artery.instance_variable_get(:@logger)
        Artery.instance_variable_set(:@logger, nil)
        example.run
      ensure
        if defined
          Artery.instance_variable_set(:@logger, saved)
        else
          Artery.remove_instance_variable(:@logger)
        end
      end

      before do
        allow(Artery).to receive(:logger).and_call_original
        allow(Rails).to receive(:logger).and_return(rails_logger)
      end

      it 'synchronizes once and returns true', :aggregate_failures do
        expect(run).to be(true)
        expect(source).to have_received(:synchronize!).once
      end
    end
  end

  describe '#execute' do
    before do
      allow(source).to receive(:synchronize!).and_raise(RuntimeError, 'boom')
    end

    it 'raises the exception of a synchronization, as the worker expects' do
      expect { described_class.new('worker').execute }.to raise_error(RuntimeError, 'boom')
    end
  end
end
