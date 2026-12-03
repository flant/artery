# frozen_string_literal: true

RSpec.describe Artery::Subscription, '#synchronize!' do
  subject(:synchronize) { subscription.synchronize! }

  let(:subscription) { Recipient.artery[:subscriptions].detect(&:synchronize?) }
  let(:info) { subscription.info }
  let(:response) { ->(_handler) { raise NATS::IO::NoRespondersError } }

  before do
    # The dummy app watches its own service, and synchronize! skips the subscriptions of its own service.
    allow(Artery).to receive(:service_name).and_return(:other)
    allow(Artery).to receive(:handle_error)
    allow(Artery).to receive(:request) do |_route, _data = {}, &block|
      handler = Multiblock.wrapper
      block.call(handler)
      response.call(handler)
    end
  end

  around do |example|
    subscription.reset_info!
    example.run
  ensure
    subscription.send(:stop_synchronization_heartbeat)
    Artery.synchronizing_subscriptions.clear
    subscription.reset_info!
  end

  context 'when the request raises' do
    it 'clears the synchronization mark and raises' do
      expect { synchronize }.to raise_error(NATS::IO::NoRespondersError)

      expect(info.reload).to have_attributes(synchronization_in_progress: false, synchronization_heartbeat: nil)
      expect(Artery.synchronizing_subscriptions).not_to include(subscription)
    end

    it 'stops the heartbeat thread' do
      started = []
      allow(Thread).to receive(:new).and_wrap_original do |original, *args, &block|
        original.call(*args, &block).tap { |thread| started << thread }
      end

      expect { synchronize }.to raise_error(NATS::IO::NoRespondersError)

      expect(started).not_to be_empty
      expect(started.each { |thread| thread.join(1) }).to all(have_attributes(alive?: false))
    end
  end

  context 'when the synchronization is interrupted' do
    let(:response) { ->(_handler) { raise Interrupt } }

    it 'clears the synchronization mark and raises' do
      expect { synchronize }.to raise_error(Interrupt)

      expect(info.reload.synchronization_in_progress).to be(false)
    end
  end

  context 'when the request for updates raises' do
    before do
      info.update!(latest_index: 3)
      allow(subscription).to receive(:synchronize_updates?).and_return(true)
    end

    it 'clears the synchronization mark and raises' do
      expect { synchronize }.to raise_error(NATS::IO::NoRespondersError)

      expect(Artery).to have_received(:request).with('test.sources.get_updates', hash_including(after_index: 3))
      expect(info.reload).to have_attributes(synchronization_in_progress: false, latest_index: 3)
    end
  end

  context 'when nobody listens on the route' do
    let(:response) do
      lambda do |handler|
        handler.call(:error, Artery::NoRespondersError.new('No responders for test.sources.get_all'))
      end
    end

    it 'clears the synchronization mark and reports the failure' do
      synchronize

      expect(info.reload.synchronization_in_progress).to be(false)
      expect(Artery).to have_received(:handle_error).with(
        an_instance_of(Artery::Error).and(having_attributes(message: /No responders for test.sources.get_all/))
      )
    end

    it { is_expected.to be(false) }
  end

  describe 'result' do
    context 'when the source sends all objects' do
      let(:response) { ->(handler) { handler.call(:success, { _index: 5, objects: [] }) } }

      it { is_expected.to be(true) }
    end

    context 'when the request times out' do
      let(:response) { ->(handler) { handler.call(:error, Artery::TimeoutError.new) } }

      it { is_expected.to be(false) }
    end

    context 'when the source replies with an error' do
      let(:response) { ->(handler) { handler.call(:error, Artery::RequestError.new(nil, { error: 'internal_error' })) } }

      it { is_expected.to be(false) }
    end

    context 'when handling the response fails' do
      let(:response) { ->(handler) { handler.call(:success, { _index: 5 }) } }

      it { is_expected.to be(false) }
    end

    context 'when the response is in a wrong format' do
      before do
        allow(Artery).to receive(:request).and_call_original
        allow(Artery.backend).to receive(:request).and_yield('not json')
      end

      it { is_expected.to be(false) }
    end

    context 'when the subscription is on the service itself' do
      before do
        allow(Artery).to receive(:service_name).and_return(:test)
      end

      it { is_expected.to be(true) }
    end

    context 'when it receives updates' do
      let(:updates) { [{ uuid: 'def', action: 'create', _index: 5 }, { uuid: 'abc', action: 'create', _index: 4 }] }
      let(:enrichment) { ->(handler) { handler.call(:success, { uuid: 'abc', name: 'Source' }.with_indifferent_access) } }
      let(:pages) do
        [
          ->(handler) { handler.call(:success, { _index: 5, updates: updates, _continue: true }) },
          ->(handler) { handler.call(:success, { _index: 6, updates: [] }) }
        ]
      end
      let(:attributes) do
        {
          'abc' => enrichment,
          'def' => ->(handler) { handler.call(:success, { uuid: 'def', name: 'Next' }.with_indifferent_access) }
        }
      end
      let(:requested_uuids) { [] }

      before do
        info.update!(latest_index: 3)
        allow(subscription).to receive(:synchronize_updates?).and_return(true)
        allow(Artery).to receive(:request) do |route, data = {}, &block|
          handler = Multiblock.wrapper
          block.call(handler)
          case route
          when 'test.sources.get_updates' then pages.shift.call(handler)
          when 'test.sources.get'
            requested_uuids << data[:uuid]
            attributes.fetch(data[:uuid]).call(handler)
          else raise "Unexpected request to #{route}"
          end
        end
      end

      it 'handles every page and returns true', :aggregate_failures do
        expect(synchronize).to be(true)
        expect(Recipient.order(:uuid).pluck(:uuid, :name)).to eq([%w[abc Source], %w[def Next]])
        expect(info.reload.latest_index).to eq(6)
      end

      it 'requests the attributes of the updates in the order of their index' do
        expect { synchronize }.to change { requested_uuids.dup }.from([]).to(%w[abc def])
      end

      context 'when the attributes of an update cannot be requested' do
        let(:enrichment) { ->(handler) { handler.call(:error, Artery::TimeoutError.new) } }

        it 'stops at the update, keeps the index before it and returns false', :aggregate_failures do
          expect(synchronize).to be(false)
          expect(requested_uuids).to eq(%w[abc])
          expect(Recipient.count).to eq(0)
          expect(info.reload).to have_attributes(latest_index: 3, synchronization_in_progress: false)
        end

        it 'does not request the next page' do
          synchronize

          expect(Artery).to have_received(:request).with('test.sources.get_updates', anything).once
        end
      end

      context 'when handling the received attributes of an update fails' do
        before do
          allow(subscription).to receive(:handle_data).and_call_original
          allow(subscription).to receive(:handle_data).with(anything, hash_including(uuid: 'abc')).and_raise('boom')
        end

        it 'stops at the update, keeps the index before it and returns false', :aggregate_failures do
          expect(synchronize).to be(false)
          expect(requested_uuids).to eq(%w[abc])
          expect(info.reload.latest_index).to eq(3)
        end
      end

      context 'when an update after a handled one fails' do
        let(:attributes) do
          {
            'abc' => enrichment,
            'def' => ->(handler) { handler.call(:error, Artery::TimeoutError.new) }
          }
        end

        it 'saves the index of the handled update and returns false', :aggregate_failures do
          expect(synchronize).to be(false)
          expect(Recipient.pluck(:uuid, :name)).to eq([%w[abc Source]])
          expect(info.reload.latest_index).to eq(4)
        end
      end

      context 'when the source has no such object' do
        let(:enrichment) { ->(handler) { handler.call(:error, Artery::RequestError.new(nil, { error: 'not_found' })) } }

        it { is_expected.to be(true) }
      end
    end
  end

  context 'when another process synchronizes the subscription' do
    let(:heartbeat) { 10.seconds.ago.change(usec: 0) }

    before { info.update!(synchronization_in_progress: true, synchronization_heartbeat: heartbeat) }

    it 'skips the synchronization and returns true', :aggregate_failures do
      expect(synchronize).to be(true)
      expect(Artery).not_to have_received(:request)
    end

    it 'keeps the mark of that process' do
      expect { subscription.receive_all }.to raise_error(NATS::IO::NoRespondersError)

      expect(info.reload.synchronization_in_progress).to be(true)
      expect(info.synchronization_heartbeat).to eq(heartbeat)
    end
  end

  context 'when the next synchronization succeeds' do
    let(:responses) do
      [
        ->(_handler) { raise NATS::IO::NoRespondersError },
        ->(handler) { handler.call(:success, { _index: 5, objects: [] }) }
      ]
    end
    let(:response) { ->(handler) { responses.shift.call(handler) } }

    it 'synchronizes the subscription again' do
      expect { subscription.synchronize! }.to raise_error(NATS::IO::NoRespondersError)

      subscription.synchronize!

      expect(Artery).to have_received(:request).twice
      expect(info.reload).to have_attributes(synchronization_in_progress: false, latest_index: 5)
    end

    it 'starts a heartbeat thread for each synchronization' do
      started = []
      allow(Thread).to receive(:new).and_wrap_original do |original, *args, &block|
        original.call(*args, &block).tap { |thread| started << thread }
      end

      expect { subscription.synchronize! }.to raise_error(NATS::IO::NoRespondersError)
      subscription.synchronize!

      expect(started.size).to eq(2)
    end
  end
end
