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
      before { run }

      it { is_expected.to be(true) }

      it 'logs no failure' do
        expect(logger).not_to have_received(:error)
      end
    end

    context 'when a synchronization fails' do
      before do
        allow(source).to receive(:synchronize!).and_return(false)
        run
      end

      it { is_expected.to be(false) }

      it 'synchronizes the rest' do
        expect(item).to have_received(:synchronize!)
      end

      it 'logs the failed subscription' do
        expect(logger).to have_received(:error).with('Synchronization failed: <Source> [other.sources.*]')
      end
    end

    context 'when a synchronization raises' do
      before do
        allow(source).to receive(:synchronize!).and_raise(RuntimeError, 'boom')
        run
      end

      it { is_expected.to be(false) }

      it 'synchronizes the rest' do
        expect(item).to have_received(:synchronize!)
      end

      it 'reports the exception' do
        expect(Artery).to have_received(:handle_error).with(
          an_instance_of(Artery::Error).and(having_attributes(message: /<Source> \[other.sources.\*\].*boom/))
        )
      end
    end

    context 'when a synchronization raises and the error handler fails' do
      before do
        allow(source).to receive(:synchronize!).and_raise(RuntimeError, 'boom')
        allow(Artery).to receive(:handle_error).and_raise(RuntimeError, 'handler failed')
        run
      end

      it { is_expected.to be(false) }

      it 'synchronizes the rest' do
        expect(item).to have_received(:synchronize!)
      end

      it 'logs the failed report' do
        expect(logger).to have_received(:error).with(/Failed to report .*boom.*handler failed/)
      end
    end

    context 'when nothing is to be synchronized' do
      let(:subscriptions) { [] }

      it { is_expected.to be(true) }
    end
  end

  describe '#execute' do
    before { allow(source).to receive(:synchronize!).and_raise(RuntimeError, 'boom') }

    it 'raises the exception of a synchronization, as the worker expects' do
      expect { described_class.new('worker').execute }.to raise_error(RuntimeError, 'boom')
    end
  end
end
