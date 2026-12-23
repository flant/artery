# frozen_string_literal: true

require_relative '../../db/migrate/20261222132000_add_publication_index_to_artery_messages'

RSpec.describe AddPublicationIndexToArteryMessages, type: :model do
  self.use_transactional_tests = false

  let(:migration) { described_class.new }
  let(:connection) { Artery.message_class.connection }
  let(:table) { :artery_messages }

  before do
    connection.remove_index(table, name: described_class::INDEX_NAME)
    connection.remove_column(table, :publication_index)
    stub_const("#{described_class}::BATCH_SIZE", 2)
  end

  after do
    connection.execute("DELETE FROM artery_messages WHERE model = 'publication_index_migration'")
    described_class.new.up
    Artery.message_class.reset_column_information
  end

  it 'commits bounded batches and leaves newer rows pending', :aggregate_failures do
    3.times { insert_message }
    allow(migration).to receive(:backfill).and_wrap_original do |backfill, last_id|
      insert_message
      backfill.call(last_id)
    end

    2.times { migration.migrate(:up) }

    ids = message_rows.map(&:first)
    expect(message_rows.map(&:last)).to eq([*ids.take(3), nil])
    expect(migration.class.disable_ddl_transaction).to be(true)
  end

  it 'resumes a partly applied backfill and accepts an existing index', :aggregate_failures do
    2.times { insert_message }
    connection.add_column(table, :publication_index, :bigint)
    first_id, second_id = message_rows.map(&:first)
    connection.execute("UPDATE artery_messages SET publication_index = #{second_id + 1} WHERE id = #{first_id}")

    2.times { migration.migrate(:up) }

    expect(message_rows).to eq([[first_id, second_id + 1], [second_id, second_id]])
    index_exists = connection.index_exists?(
      table, described_class::INDEX_COLUMNS, unique: true, name: described_class::INDEX_NAME
    )
    expect(index_exists).to be(true)
  end

  def insert_message
    connection.execute(<<~SQL)
      INSERT INTO artery_messages (model, action, data)
      VALUES ('publication_index_migration', 'update', '{}')
    SQL
  end

  def message_rows
    connection.select_rows(<<~SQL)
      SELECT id, publication_index FROM artery_messages WHERE model = 'publication_index_migration' ORDER BY id
    SQL
  end
end
