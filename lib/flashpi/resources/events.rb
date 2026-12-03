# frozen_string_literal: true

module Flashpi
  module Resources
    # Events: what happened to documents, certificates, email sending and exports, newest first.
    class Events < Internal::Resource
      response_methods :list, :get

      # Lists events, optionally by type, issuer, document or certificate.
      #
      # @return [Flashpi::Page]
      def list(params = nil, **options)
        paginate(operation(:get, "/v1/events", query: params, options:))
      end

      # Retrieves an event: the same object its webhook delivered.
      #
      # @return [Hash{Symbol => Object}] the event
      def get(event_id, **options)
        send_request(operation(:get, "/v1/events/{}", event_id, options:))
      end
    end

    # The status of the API and of the SRI. It needs no API key.
    class Status < Internal::Resource
      response_methods :get

      # Whether Flashpi is operational (`status`), and the availability of the SRI's web services
      # per environment (`sri`, `test` and `production`), which Flashpi checks every minute.
      #
      # @return [Hash{Symbol => Object}] the status
      def get(**options)
        send_request(operation(:get, "/v1/status", options:))
      end
    end
  end
end
