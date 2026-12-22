# frozen_string_literal: true

class AddPublicationIndexToArteryMessages < ActiveRecord::Migration[5.2]
  disable_ddl_transaction!

  BATCH_SIZE = 1_000
  INDEX_COLUMNS = %i[model publication_index].freeze
  INDEX_NAME = :index_artery_messages_on_model_and_publication_index

  def up
    return if index_exists?(:artery_messages, INDEX_COLUMNS, unique: true, name: INDEX_NAME)

    last_id = select_value('SELECT MAX(id) FROM artery_messages').to_i
    add_column :artery_messages, :publication_index, :bigint unless column_exists?(:artery_messages, :publication_index)
    backfill(last_id)
    add_index :artery_messages, INDEX_COLUMNS, unique: true, name: INDEX_NAME
  end

  def down
    raise ActiveRecord::IrreversibleMigration, 'Publication indexes may have been used as subscriber cursors'
  end

  private

  def backfill(last_id)
    cursor = 0

    loop do
      ids = select_values(<<~SQL).map(&:to_i)
        SELECT id FROM artery_messages
        WHERE id > #{cursor} AND id <= #{last_id} AND publication_index IS NULL
        ORDER BY id LIMIT #{BATCH_SIZE}
      SQL
      break if ids.empty?

      execute <<~SQL
        UPDATE artery_messages SET publication_index = id
        WHERE id IN (#{ids.join(', ')}) AND publication_index IS NULL
      SQL
      cursor = ids.last
    end
  end
end
