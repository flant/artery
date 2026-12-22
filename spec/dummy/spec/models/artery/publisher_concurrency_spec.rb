# frozen_string_literal: true

require 'timeout'

RSpec.describe Artery::Publisher, 'with concurrent inserts', type: :model do
  self.use_transactional_tests = false

  let(:model_name) { 'publisher_concurrency' }
  let(:publisher) { described_class.new }
  let(:messages) { Artery.message_class.where(model: model_name) }

  before do
    skip 'Concurrent inserts require PostgreSQL' unless ActiveRecord::Base.connection.adapter_name == 'PostgreSQL'

    allow(Artery).to receive(:inline_publish?).and_return(false)
    Artery.model_info_class.create!(model: model_name)
  end

  after do
    if ActiveRecord::Base.connection.adapter_name == 'PostgreSQL'
      messages.delete_all
      Artery.model_info_class.where(model: model_name).delete_all
    end
  end

  it 'publishes a late commit at a new stream index and offers it to catch-up readers', :aggregate_failures do
    inserted = Queue.new
    release = Queue.new
    sent = []
    allow(Artery).to receive(:publish) { |_, data| sent << data }
    first = start_uncommitted_insert(inserted, release)

    Timeout.timeout(10) do
      first_id = inserted.pop
      second = Artery.message_class.transaction do
        messages.create!(action: 'update', data: { uuid: 'first to commit' })
      end

      expect(first_id).to be < second.id
      expect(messages.exists?(first_id)).to be false
      expect(publisher.send(:publish_batch, model_name)).to eq(1)
      published_index = sent.fetch(0).fetch('_index')
      expect(Artery.message_class.latest_index(model_name)).to eq(published_index)

      release << true
      first.value

      expect(publisher.send(:publish_batch, model_name)).to eq(1)
      late_event = sent.fetch(1)
      expect(late_event).to include('uuid' => 'late commit', '_previous_index' => published_index)
      expect(late_event.fetch('_index')).to be > published_index
      expect(Artery.message_class.after_index(model_name, published_index).map(&:to_artery))
        .to eq([late_event.except('_previous_index')])
      expect(publisher.send(:publish_batch, model_name)).to eq(0)
    end
  ensure
    release << true
    first&.join
  end

  def start_uncommitted_insert(inserted, release)
    connection_pool = Artery.message_class.connection_pool
    model = model_name

    Thread.new do
      connection_pool.with_connection do |connection|
        connection.transaction do
          message = Artery.message_class.create!(model: model, action: 'update', data: { uuid: 'late commit' })
          inserted << message.id
          release.pop
        end
      end
    end
  end
end
