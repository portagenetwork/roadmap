# frozen_string_literal: true

require 'cgi'
module ExternalApis
  # This service provides an interface to the DataCite API
  class DataciteService < BaseService
    # Raised when a DataCite request fails (API error, network failure, or missing configuration).
    # `status` holds the HTTP status code when the failure came from an API response.
    class Error < StandardError
      attr_reader :status

      def initialize(message = nil, status: nil)
        super(message)
        @status = status
      end
    end

    class TransientError < Error; end

    RETRYABLE_ERRORS = [
      HTTParty::Error,
      Net::OpenTimeout,
      Net::ReadTimeout,
      Net::WriteTimeout,
      Errno::ECONNRESET,
      SocketError
    ].freeze

    class << self
      def api_base_url
        Rails.configuration.x.datacite&.api_base_url || super
      end

      def active?
        Rails.configuration.x.datacite&.active || false
      end

      def minting_base_url
        Rails.configuration.x.datacite&.minting_base_url
      end

      def auth_repository_id
        Rails.configuration.x.datacite&.repository_id
      end

      def auth_password
        Rails.configuration.x.datacite&.password
      end

      # Mints a new DOI via DataCite REST API (POST /dois)
      def mint_doi(payload:)
        perform_request(:post, '/dois', payload)
      rescue Error => e
        # Rescue 409 / already exists errors from prior timed-out attempts
        # to prevent minting again and instead save bare doi from payload to DB
        if e.status == 409
          payload_hash = if payload.is_a?(Hash)
                           payload
                         else
                           begin
                             JSON.parse(payload)
                           rescue StandardError # rubocop:disable Metrics/BlockNesting
                             {}
                           end
                         end
          bare_doi = payload_hash.dig('data', 'attributes', 'doi')
          return { 'data' => { 'id' => bare_doi, 'type' => 'dois' } } if bare_doi.present?
        end

        raise
      end

      # Updates an existing DOI record via DataCite REST API (PUT /dois/:id)
      # Used to update canonical DOIs to include all snapshot DOIs
      def update_doi(doi_id:, payload:)
        clean_id = DoiNormalizerService.bare_doi(doi_id)
        endpoint = "/dois/#{CGI.escape(clean_id)}"
        perform_request(:put, endpoint, payload)
      end

      def extract_description(attrs)
        descriptions = attrs[:descriptions]
        return nil if descriptions.blank?

        abstract = descriptions.find { |d| d[:descriptionType] == 'Abstract' }

        # If an abstract hash was found, extract its text content.
        # Otherwise, fall back to the very first text item in the array
        target_description = abstract&.dig(:description) || descriptions.first&.dig(:description)

        ExternalApis::DoiResolutionService.sanitize_and_normalize_description(target_description)
      end

      def execute_api_get(clean_doi)
        url = "#{api_base_url}/dois/#{CGI.escape(clean_doi)}"
        HTTParty.get(
          url,
          headers: { 'Accept' => 'application/vnd.api+json' },
          open_timeout: 5,
          read_timeout: 5
        )
      end

      def parse_attributes(body, clean_doi)
        json = JSON.parse(body).with_indifferent_access
        attributes = json.dig(:data, :attributes)
        return nil if attributes.blank?

        {
          title: attributes.dig(:titles, 0, :title),
          description: extract_description(attributes),
          output_type: ResearchOutput.output_type_from_datacite(attributes.dig(:types, :resourceTypeGeneral)),
          # Strictly use the 'Issued' date type. If unavailable, leave release_date nil
          release_date: extract_issued_date(attributes),
          doi: clean_doi
        }
      end

      def log_and_notify_error(error, doi)
        # Local logs for immediate debugging
        Rails.logger.error "DataCite Service Error: #{error.message}"
        # External error tracking to notify the team
        Rollbar.error(error, "DataCite Service Error for DOI: #{doi}")
        nil
      end

      private

      def extract_issued_date(attributes)
        dates = attributes[:dates] || []
        issued_entry = dates.find { |d| d[:dateType]&.casecmp?('issued') }
        issued_entry&.dig(:date)
      end

      def perform_request(http_method, endpoint, payload)
        raise Error, 'DataCite integration is disabled or credentials missing.' unless active?

        url = "#{minting_base_url}#{endpoint}"
        response = HTTParty.public_send(http_method, url, request_body(payload))

        parse_response(response)
      rescue StandardError => e
        log_and_notify_error(e, "#{http_method.to_s.upcase} #{endpoint}")
        # Preserve existing DataCite errors and their HTTP status; wrap other
        # request failures in a DataCite error while retaining their cause.
        raise if e.is_a?(Error)

        raise request_error_class(e), "DataCite request failed: #{e.class}: #{e.message}"
      end

      def request_error_class(error)
        RETRYABLE_ERRORS.any? { |type| error.is_a?(type) } ? TransientError : Error
      end

      def parse_response(response)
        unless response.success?
          status = response.code
          # Request timeouts, rate limits and server errors may succeed on a later attempt.
          error_class = [408, 429].include?(status) || (500..599).cover?(status) ? TransientError : Error
          raise error_class.new("DataCite API Error [#{status}]: #{response.body}", status: status)
        end

        JSON.parse(response.body)
      end

      def request_body(payload)
        {
          body: payload.is_a?(String) ? payload : payload.to_json,
          headers: {
            'Content-Type' => 'application/vnd.api+json',
            'Accept' => 'application/vnd.api+json'
          },
          basic_auth: {
            username: auth_repository_id,
            password: auth_password
          },
          open_timeout: 10,
          read_timeout: 10
        }
      end
    end
  end
end
