# frozen_string_literal: true

module Artery
  module ActiveRecord
    class Message < ::ActiveRecord::Base
      include MessageModel

      self.table_name = 'artery_messages'

      serialize :data, coder: JSON

      after_create :record_inline_index, if: -> { Artery.inline_publish? && has_attribute?(:publication_index) }
      after_commit :publish_to_artery, on: :create, if: -> { Artery.inline_publish? }

      def index
        self[self.class.index_column]
      end

      class << self
        def after_index(model, index)
          where(model: model)
            .where(arel_table[index_column].gt(index)).order(index_column)
        end

        def latest_index(model)
          latest = where(model: model).maximum(index_column).to_i
          [latest, Artery.model_info_class.last_published_id_for(model)].max
        end

        def index_column
          Artery.inline_publish? ? :id : :publication_index
        end

        def delete_old
          max_aged_id = where(arel_table[:created_at].lt(MAX_MESSAGE_AGE.ago)).maximum(:id)
          where(arel_table[:id].lteq(max_aged_id)).delete_all if max_aged_id.to_i.positive?
        end
      end

      def previous_index
        column = self.class.index_column
        scope = self.class.where(model: model).where.not(column => nil).order(column)
        scope = scope.where(self.class.arel_table[column].lt(index)) if index

        scope.reverse_order.limit(1).pluck(column).first.to_i
      end

      private

      def record_inline_index
        update_column(:publication_index, id)
      end
    end
  end
end
