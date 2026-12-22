# frozen_string_literal: true

class AddPublicationIndexToArteryMessages < ActiveRecord::Migration[5.2]
  def up
    add_column :artery_messages, :publication_index, :bigint

    # Keep the indexes already exposed to subscribers, including the queued messages.
    execute 'UPDATE artery_messages SET publication_index = id'

    add_index :artery_messages, %i[model publication_index], unique: true,
                                                          name: :index_artery_messages_on_model_and_publication_index
  end

  def down
    raise ActiveRecord::IrreversibleMigration, 'Publication indexes may have been used as subscriber cursors'
  end
end
