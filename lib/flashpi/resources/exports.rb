# frozen_string_literal: true

module Flashpi
  module Resources
    # Bulk exports of an issuer's documents: a ZIP with the authorized XML and the RIDE (PDF) of
    # each authorized document issued between two dates, plus an `index.csv` of every document of
    # those dates in any status. Exports are free. Creating one needs a read_write API key; any key
    # of the mode reads them, and an issuer-scoped key only sees its issuer's.
    class Exports < Internal::Resource
      PATH = "/v1/exports"
      ITEM = "/v1/exports/{}"

      response_methods :create, :list, :get, :download_link

      # Queues an export of one issuer's documents of the API key's mode (test keys export test
      # documents, live keys live ones) whose issue date is between `issueDateFrom` and
      # `issueDateTo`: dates in Ecuador, both included, at most one year apart and none after
      # today. Flashpi builds it in the background (`queued`, then `processing`): follow it with
      # the `export.completed` and `export.failed` webhooks or with {#get}, then ask for its
      # {#download_link}.
      #
      # Refused with 409 `export_in_progress` while the issuer has another export of the mode
      # queued or being built.
      #
      # @return [Hash{Symbol => Object}] the export, `queued`
      def create(body, **options)
        send_request(operation(:post, PATH, body:, options:))
      end

      # Lists the exports of the API key's mode, newest first, optionally by issuer or status.
      #
      # @return [Flashpi::Page]
      def list(params = nil, **options)
        paginate(operation(:get, PATH, query: params, options:))
      end

      # Retrieves an export: its status, its progress (`processedCount` of `documentCount`) and,
      # once `completed`, what the ZIP holds and until when it can be downloaded (`expiresAt`).
      #
      # @return [Hash{Symbol => Object}] the export
      def get(export_id, **options)
        send_request(operation(:get, ITEM, export_id, options:))
      end

      # A link to the ZIP of a `completed` export, straight from storage: `url`, `expiresAt` and
      # `filename`. It works for 5 minutes (a download that started finishes): ask for a new one
      # whenever you need it, until the export expires 7 days after it was built. Download `url`
      # with a plain HTTP request **without** the Authorization header: the link carries its own
      # signature, and the API key must never go to the storage.
      #
      # Refused with 409 `export_not_ready` before the export is `completed` (or after it
      # `failed`), and with 410 `export_expired` once its ZIP was deleted.
      #
      # @return [Hash{Symbol => Object}] the link
      def download_link(export_id, **options)
        send_request(operation(:get, "#{ITEM}/download", export_id, options:))
      end
    end
  end
end
