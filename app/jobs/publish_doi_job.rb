# frozen_string_literal: true

# Background job that performs DOI Publication for Plan Snapshots
class PublishDoiJob < ApplicationJob
  queue_as :default

  retry_on(*ExternalApis::DataciteService::RETRYABLE_ERRORS,
           ExternalApis::DataciteService::TransientError,
           wait: :polynomially_longer, attempts: 3)

  def perform(snapshot)
    return unless snapshot&.persisted? && snapshot.publicly_visible?

    DoiPublisherService.update_canonical_and_relationships(snapshot)
  rescue StandardError => e
    Rails.logger.error("PublishDoiJob failed for PlanSnapshot ##{snapshot&.id}: #{e.message}")
    Rollbar.error(e, "PublishDoiJob failed for PlanSnapshot ##{snapshot&.id}") if defined?(Rollbar)
    raise e
  end
end
