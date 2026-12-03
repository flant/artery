# frozen_string_literal: true

module Artery
  class Subscription
    module Synchronization
      extend ActiveSupport::Concern

      ALIVE_EDGE = 2.minutes
      HEARTBEAT_INTERVAL = 30.seconds

      def synchronize?
        options[:synchronize]
      end

      def synchronize_updates?
        options[:synchronize_updates]
      end

      def synchronization_scope
        options[:synchronize].is_a?(Hash) ? options[:synchronize][:scope] : nil
      end

      def synchronization_per_page
        options[:synchronize].is_a?(Hash) ? options[:synchronize][:per_page] : nil
      end

      def synchronize_updates_scope
        (options[:synchronize_updates].is_a?(Hash) && options[:synchronize_updates][:scope]) || synchronization_scope
      end

      def synchronize_updates_per_page
        (options[:synchronize_updates].is_a?(Hash) && options[:synchronize_updates][:per_page]) ||
          synchronization_per_page
      end

      def synchronize_updates_autoenrich?
        options[:synchronize_updates].is_a?(Hash) ? options[:synchronize_updates][:autoenrich] : false
      end

      def synchronization_in_progress?
        info.synchronization_in_progress? && synchronization_alive?
      end

      def synchronization_alive?
        info.synchronization_heartbeat.blank? || (Time.zone.now - info.synchronization_heartbeat) < ALIVE_EDGE
      end

      def synchronization_in_progress!(val = true)
        if val
          Artery.synchronizing_subscriptions << self
          run_synchronization_heartbeat

          info.update! synchronization_in_progress: true, synchronization_heartbeat: Time.zone.now
        else
          Artery.synchronizing_subscriptions.delete self
          stop_synchronization_heartbeat

          info.update! synchronization_in_progress: false, synchronization_heartbeat: nil
        end
      end

      def synchronization_transaction(&blk)
        return unless blk
        return info.synchronization_transaction(&blk) if info.respond_to?(:synchronization_transaction)

        blk.call
      end

      def synchronization_page_update!(page)
        info.update! synchronization_page: page
      end

      # Returns false when the synchronization did not complete. The failure is reported to Artery.handle_error.
      def synchronize!
        return true if uri.service == Artery.service_name || synchronization_in_progress?

        if !new? && synchronize_updates?
          receive_updates
        elsif new? && synchronize?
          receive_all
        else
          true
        end
      end

      def receive_all
        synchronization_in_progress! unless synchronization_in_progress?

        reset_synchronization_on_failure do
          Artery::Instrumentation.instrument(:sync, stage: :receive_all, route: uri.to_route) do
            reset_latest_index!
            receive_until_done { receive_all_once }
          end
        end
      end

      def receive_updates
        synchronization_in_progress!

        reset_synchronization_on_failure do
          Artery::Instrumentation.instrument(:sync, stage: :receive_updates, route: uri.to_route) do
            receive_until_done { receive_updates_once }
          end
        end
      end

      def rewind_message_counter! # rubocop:disable Naming/PredicateMethod
        return false unless rewindable?

        local_index = latest_message_index
        return false unless local_index.positive?

        remote_index = request_publisher_latest_index!
        return false unless remote_index.positive?
        return false if remote_index >= local_index

        Artery.logger.info(
          "Rewinding #{uri} latest_index from #{local_index} to #{remote_index}"
        )
        info.update!(latest_index: remote_index)
        true
      end

      private

      def request_publisher_latest_index!
        route = uri.request_uri(:get_all).to_route

        remote_index = nil

        Artery.request(
          route,
          representation: representation_name,
          scope: synchronize_updates_scope,
          page: 0,
          per_page: 1
        ) do |on|
          on.success do |data|
            remote_index = data[:_index].to_i
          end

          on.error do |error|
            raise Error, "Failed to fetch artery index for #{uri}: #{error.message}"
          end
        end

        remote_index.to_i
      end

      def run_synchronization_heartbeat
        return if @heartbeat_thread

        @heartbeat_thread = Thread.new do
          while @heartbeat_thread
            sleep HEARTBEAT_INTERVAL

            info.update! synchronization_heartbeat: Time.zone.now
          end
        end
      end

      # The next synchronization in this process starts a new heartbeat thread.
      def stop_synchronization_heartbeat
        @heartbeat_thread&.exit
        @heartbeat_thread = nil
      end

      # An exception that escapes the synchronization must not leave the subscription marked as synchronizing:
      # the heartbeat of this process would keep the mark alive, and every process would skip the synchronization
      # and the incoming messages of the subscription until this process exits. Only the mark set by this process
      # is cleared. Exception covers interruptions too: Interrupt on Ctrl-C during artery_resync! in a console
      # and Timeout::ExitException leave the process running, and its heartbeat with it.
      def reset_synchronization_on_failure
        yield
      rescue Exception
        synchronization_in_progress!(false) if Artery.synchronizing_subscriptions.include?(self)
        raise
      end

      # Repeats the request while the source has more to send. False when a request failed, its response was in a
      # wrong format or handling it failed.
      def receive_until_done # rubocop:disable Naming/PredicateMethod
        status = yield
        status = yield while status == :continue
        status == :done
      end

      def receive_all_once # rubocop:disable Metrics/AbcSize
        status = nil
        all_uri = uri.request_uri(:get_all)

        page = info.synchronization_page ? info.synchronization_page + 1 : 0 if synchronization_per_page

        objects = nil

        all_data = {
          representation: representation_name,
          scope: synchronization_scope,
          page: page,
          per_page: synchronization_per_page
        }

        Artery.request all_uri.to_route, all_data do |on|
          on.success do |data|
            objects = data[:objects].map(&:with_indifferent_access)

            synchronization_transaction { handler.call(:synchronization, objects, page) }

            if synchronization_per_page && objects.any?
              synchronization_page_update!(page)
              Artery::Instrumentation.instrument(:sync, stage: :page, route: all_uri.to_route, page: page)
              status = :continue
            else
              synchronization_page_update!(nil) if synchronization_per_page
              synchronization_in_progress!(false)
              update_info_by_message!(IncomingMessage.new(self, data, nil, all_uri.to_route))
              status = :done
            end
          rescue Exception => e
            synchronization_in_progress!(false)
            Artery.handle_error Error.new("Error in all objects request handling: #{e.inspect}",
                                          original_exception: e,
                                          request: {
                                            route: all_uri.to_route,
                                            data: all_data.to_json
                                          },
                                          response: data.to_json)
          end

          on.error do |e|
            synchronization_in_progress!(false)
            error = Error.new(
              "Failed to get all objects #{uri.model} from #{uri.service} with " \
              "scope='#{synchronization_scope}': #{e.message}",
              **e.artery_context
            )
            Artery.handle_error error
          end
        end
        status
      end

      def receive_updates_once # rubocop:disable Metrics/AbcSize
        status = nil
        updates_uri = uri.request_uri(:get_updates)
        updates_data = {
          after_index: latest_message_index
        }

        # Configurable autoenrich updates
        if synchronize_updates_autoenrich?
          # we must setup per_page as data is autoenriched and can be big
          updates_data.merge! representation: representation_name,
                              scope: synchronize_updates_scope,
                              per_page: synchronize_updates_per_page
        end

        Artery.request updates_uri.to_route, updates_data do |on|
          on.success do |data|
            updates = data[:updates].map(&:with_indifferent_access)
            handled = synchronization_transaction do
              handle_updates(updates).tap do |all_handled|
                update_info_by_message! IncomingMessage.new(self, data, nil, updates_uri.to_route) if all_handled
              end
            end

            if !handled
              synchronization_in_progress!(false)
              status = :failed
            elsif data[:_continue]
              Artery::Instrumentation.instrument(:sync, stage: :continue)
              status = :continue
            else
              synchronization_in_progress!(false)
              status = :done
            end
          rescue Exception => e
            synchronization_in_progress!(false)
            Artery.handle_error Error.new("Error in updates request handling: #{e.inspect}",
                                          original_exception: e,
                                          request: {
                                            route: updates_uri.to_route,
                                            data: updates_data.to_json
                                          },
                                          response: data.to_json)
          end

          on.error do |e|
            synchronization_in_progress!(false)
            Artery.handle_error Error.new("Failed to get updates for #{uri.model} from #{uri.service}: #{e.message}",
                                          **e.artery_context)
          end
        end
        status
      end

      # Handles the updates in the order of their index. When the attributes of an update could not be requested or
      # handled, it saves the index of the last handled update, does not handle the rest and returns false: the
      # next synchronization requests the updates again from the failed one.
      def handle_updates(updates) # rubocop:disable Naming/PredicateMethod
        handled_index = nil

        updates.sort_by { |u| u[:_index] }.each do |update|
          from = Routing.uri(service: uri.service, model: uri.model, action: update.delete(:action)).to_route
          message = IncomingMessage.new(self, update, nil, from, from_updates: true)
          handle(message)

          if message.enrich_failed?
            info.update!(latest_index: handled_index) if handled_index
            return false
          end

          handled_index = message.index
        end

        true
      end

      def reset_latest_index!
        return unless latest_message_index.positive?

        info.update!(latest_index: 0)
      end
    end
  end
end
