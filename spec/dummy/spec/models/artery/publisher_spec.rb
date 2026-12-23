# frozen_string_literal: true

RSpec.describe Artery::Publisher do
  subject(:publisher) { described_class.new }

  let(:model_name) { 'source' }

  before do
    allow(Artery).to receive(:inline_publish?).and_return(false)

    Artery::ActiveRecord::ModelInfo.find_or_create_by!(model: model_name) do |r|
      r.latest_index = 0
      r.last_published_id = 0
    end
  end

  describe '#discover_models (via send)' do
    before do
      Artery.model_info_class.where(model: model_name).delete_all
      publisher.instance_variable_set(:@known_models, Concurrent::Set.new)
    end

    it 'publishes a newly discovered source model with no cursor' do
      create(:source)
      publisher.send(:discover_models)

      expect(publisher.send(:publish_batch, model_name)).to eq(1)
    end

    it 'starts after indexed inline messages when a model switches to publisher mode', :aggregate_failures do
      allow(Artery).to receive(:inline_publish?).and_return(true)
      create(:source)
      inline_message = Artery.message_class.find_by!(model: model_name)
      expect(inline_message.publication_index).to eq(inline_message.id)

      allow(Artery).to receive(:inline_publish?).and_return(false)
      publisher.send(:discover_models)

      expect(Artery.model_info_class.last_published_id_for(model_name)).to eq(inline_message.id)
      expect(publisher.send(:publish_batch, model_name)).to eq(0)
    end
  end

  describe '#publish_batch (via send)' do
    it 'returns 0 when no unpublished messages exist' do
      result = publisher.send(:publish_batch, model_name)
      expect(result).to eq(0)
    end

    it 'publishes messages and advances last_published_id' do
      create(:source)
      create(:source)
      messages = Artery.message_class.where(model: model_name).order(:id).to_a

      received = []
      Artery.subscribe('test.source.create') { |m| received << m }

      result = publisher.send(:publish_batch, model_name)

      sleep 0.2

      expect(result).to eq(2)
      expect(received.size).to eq(2)

      row = Artery::ActiveRecord::ModelInfo.find_by!(model: model_name)
      expect(row.last_published_id).to eq(messages.last.id)
    end

    it 'builds correct _previous_index chain' do # rubocop:disable RSpec/MultipleExpectations
      3.times { create(:source) }
      messages = Artery.message_class.where(model: model_name).order(:id).to_a

      received = []
      Artery.subscribe('test.source.create') { |m| received << m }

      publisher.send(:publish_batch, model_name)

      sleep 0.2

      expect(received.size).to eq(3)
      expect(received[0]['_previous_index']).to eq(0)
      expect(received[1]['_previous_index']).to eq(messages[0].id)
      expect(received[2]['_previous_index']).to eq(messages[1].id)
    end

    it 'resumes from last_published_id on subsequent calls' do
      create(:source)
      publisher.send(:publish_batch, model_name)

      create(:source)
      first_message = Artery.message_class.where(model: model_name).order(:id).first

      received = []
      Artery.subscribe('test.source.create') { |m| received << m }

      publisher.send(:publish_batch, model_name)

      sleep 0.2

      expect(received.size).to eq(1)
      expect(received[0]['_previous_index']).to eq(first_message.id)
    end
  end

  it 'assigns all stream indexes in a batch with one UPDATE' do
    3.times { create(:source) }
    updates = []
    capture = ->(*, payload) { updates << payload[:sql] if payload[:sql].match?(/\AUPDATE [`"]artery_messages[`"]/i) }

    ActiveSupport::Notifications.subscribed(capture, 'sql.active_record') do
      publisher.send(:publish_batch, model_name)
    end

    expect(updates.size).to eq(1)
  end

  it 'preserves assigned indexes across a partial publish failure', :aggregate_failures do
    create(:source)
    create(:source)
    first, second = Artery.message_class.where(model: model_name).order(:id).to_a

    allow(Artery).to receive(:publish)
    allow(Artery).to receive(:publish).with(second.route, hash_including('uuid' => second.data.fetch('uuid')))
                                      .and_raise('publish failed')

    expect { publisher.send(:publish_batch, model_name) }.to raise_error('publish failed')
    expect(Artery.message_class.after_index(model_name, 0).pluck(:publication_index)).to eq([first.id, second.id])
    expect(Artery.model_info_class.last_published_id_for(model_name)).to eq(0)
  end

  describe '#process_model (via send)' do
    it 'publishes all pending messages and releases' do
      3.times { create(:source) }

      received = []
      Artery.subscribe('test.source.create') { |m| received << m }

      publisher.send(:process_model, model_name)

      sleep 0.2

      expect(received.size).to eq(3)

      row = Artery::ActiveRecord::ModelInfo.find_by!(model: model_name)
      expect(row.last_published_id).to eq(Artery.message_class.where(model: model_name).maximum(:id))
    end

    it 'handles errors without raising' do
      allow(Artery.model_info_class).to receive(:transaction).and_raise(StandardError, 'db gone')
      allow(Artery).to receive(:handle_error)

      expect { publisher.send(:process_model, model_name) }.not_to raise_error

      expect(Artery).to have_received(:handle_error).with(
        an_instance_of(Artery::Error).and(having_attributes(message: /db gone/))
      )
    end
  end
end
