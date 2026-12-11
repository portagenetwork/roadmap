# frozen_string_literal: true

module Api
  module CommonMadmp
    # Controller for the RDA Common MADMP API.
    class PlansController < BaseApiController
      include Api::CommonMadmp::Filtering
      include Api::CommonMadmp::Sorting

      before_action -> { doorkeeper_authorize! :common_madmp_write }, only: %i[create]
      POLICY = Api::V2::PlansPolicy

      # GET /api/madmp/dmps/:id
      def show
        @plan = plans_scope.find_by(id: params[:id])

        return dmp_not_found_error unless plans_policy(@plan).show?

        response.headers['Last-Modified'] = @plan.updated_at.httpdate

        render '/api/common_madmp/dmps/show', status: :ok
      end

      # GET /api/madmp/dmps
      def index
        @plans = plans_scope
        @plans = apply_filters(@plans)
        return if performed?

        @plans = apply_sorting(@plans)
        return if performed?

        @items = paginate_response(results: @plans)
        render '/api/common_madmp/dmps/index', status: :ok
      end

      # POST /dmps
      def create
        # The Common MaDMP request body shares the v2 `{ "dmp": { ... } }` structure
        result = Api::Plans::CreateFromDmpService.new(json: @json, caller: @resource_owner, api_version: :v2).call

        return render_create_error(result) unless result[:plan].present?

        @plan = plans_scope.find_by(id: result[:plan].id)
        response.headers['Last-Modified'] = @plan.updated_at.httpdate

        # The common-madmp-api spec documents 200 (not 201) for a successful create
        render '/api/common_madmp/dmps/show', status: :ok
      end

      private

      def plans_scope
        POLICY::Scope.new(@resource_owner).resolve
      end

      def plans_policy(plan)
        POLICY.new(@resource_owner, plan)
      end

      # Maps CreateFromDmpService failures onto the Common MaDMP error codes
      def render_create_error(result)
        message = Array(result[:errors]).join(', ')

        if result[:status] == :conflict
          dmp_already_exists_error(message)
        elsif result[:status] == :bad_request
          dmp_invalid_error(message)
        else
          Rails.logger.error "Unable to create DMP: #{message}"
          internal_server_error
        end
      end

      def dmp_not_found_error
        render_error(
          error_code: 'dmp_not_found',
          error_message: _('Plan not found'),
          status: :not_found
        )
      end

      def dmp_invalid_error(message = '')
        render_error(
          error_code: 'dmp_invalid',
          error_message: message,
          status: :bad_request
        )
      end

      def dmp_already_exists_error(message)
        render_error(
          error_code: 'dmp_already_exists',
          error_message: message,
          status: :conflict
        )
      end
    end
  end
end
