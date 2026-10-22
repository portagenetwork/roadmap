# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Api::CommonMadmp::PlansController do
  include ApiHelper
  include Api::CommonMadmp::Helpers
  include Mocks::ApiV2JsonSamples
  include Webmocks
  include IdentifierHelper

  context 'OAuth (authorization_code grant type) — on behalf of a user' do
    before do
      @user = create(:user)
      @client = create(:oauth_application, scopes: 'common_madmp_read common_madmp_write')
      token = mock_authorization_code_token(oauth_application: @client, user: @user).plaintext_token

      @headers = {
        Accept: 'application/json',
        'Content-Type': 'application/json',
        Authorization: "Bearer #{token}"
      }
    end

    def fetch_plans_json_response
      get(api_madmp_dmps_path, headers: @headers)
      expect(response).to render_template('api/common_madmp/dmps/index')
      JSON.parse(response.body).with_indifferent_access
    end

    def fetch_plan_json_response(plan)
      get(api_madmp_dmp_path(plan), headers: @headers)
      expect(response).to render_template('api/common_madmp/dmps/show')
      JSON.parse(response.body).with_indifferent_access
    end

    def expect_invalid_token_response
      headers = @headers.merge('Authorization' => "Bearer #{SecureRandom.uuid}")
      yield(headers)

      expect(response.code).to eql('401')
      expect_authentication_required_response
    end

    def expect_insufficient_scope_response
      read_only_client = create(:oauth_application, scopes: 'common_madmp_read')
      token = mock_authorization_code_token(oauth_application: read_only_client, user: @user).plaintext_token
      headers = @headers.merge('Authorization' => "Bearer #{token}")
      yield(headers)

      expect(response.code).to eql('403')
    end

    describe 'Content negotiation (Accept header)' do
      let!(:plan) do
        plan = create(:plan, org: @user.org)
        plan.add_user!(@user.id, :creator)
        plan
      end

      let(:vendor_type) { Api::CommonMadmp::ContentNegotiation::RDA_DMP_CONTENT_TYPE }

      context 'when no Accept header is included' do
        it 'defaults to the stock JSON response' do
          get(api_madmp_dmps_path, headers: @headers.except(:Accept))

          expect(response).to have_http_status(:ok)
          expect(response.headers['Content-Type']).to start_with('application/json')
          expect(response).to render_template('api/common_madmp/dmps/index')
        end
      end

      context 'when the RDA DMP v1.3 MIME type is requested' do
        it 'returns the RDA DMP v1.3 content type' do
          get(api_madmp_dmps_path, headers: @headers.merge(Accept: vendor_type))

          expect(response).to have_http_status(:ok)
          expect(response.headers['Content-Type']).to start_with(vendor_type)
          expect(response).to render_template('api/common_madmp/dmps/index')
        end
      end

      context 'when an unsupported MIME type is requested' do
        let(:bogus_type) { 'application/vnd.org.rd-alliance.dmp-common.v1.999+json' }

        it 'returns 406 Not Acceptable' do
          get(api_madmp_dmps_path, headers: @headers.merge(Accept: bogus_type))

          expect(response).to have_http_status(:not_acceptable)
          expect(response).to render_template('api/common_madmp/error')
        end

        it 'does not echo the unsupported type back as Content-Type' do
          get(api_madmp_dmps_path, headers: @headers.merge(Accept: bogus_type))

          expect(response.headers['Content-Type']).not_to start_with(bogus_type)
        end

        it 'returns the expected error_code in the body' do
          get(api_madmp_dmps_path, headers: @headers.merge(Accept: bogus_type))

          json = JSON.parse(response.body)
          expect(json['error_code']).to eq('not_acceptable')
          expect(json['error_message']).to be_present
        end
      end
    end

    describe 'GET /dmps (index)' do
      context 'an invalid API token is included' do
        it 'returns a 401 and the expected Oauth 2.0 headers' do
          expect_invalid_token_response { |headers| get(api_madmp_dmps_path, headers: headers) }
        end
      end

      context 'a valid API token is included' do
        let(:json) { fetch_plans_json_response }
        it 'returns a 200 and the expected Common MaDMP response body' do
          expect(json[:items]).to eq([])
          expect(json[:total_count]).to eq(0)
        end

        it 'returns an empty array if no plans are available' do
          # Items array is empty
          expect(json[:items]).to eq([])

          # total_count reflects that nothing is returned
          expect(json[:total_count]).to eq(0)
        end

        it 'returns the expected plans' do
          # See `app/policies/api/v2/plans_policy.rb for plans included/excluded via `GET api/v2/plans`

          # Create the included plans
          included_plans = [create(:plan, org: @user.org), create(:plan)]
          included_plans[0].add_user!(@user.id, :creator)
          # Add multiple roles for testing (ensure duplicate plans will not returned)
          included_plans[1].add_user!(@user.id, :editor)
          included_plans[1].add_user!(@user.id, :commenter)

          # Created the excluded plans
          create(:plan, :creator, org: @user.org)
          inactive_plan = create(:plan, :creator)
          inactive_plan.add_user!(@user.id, :editor)
          Role.where(plan_id: inactive_plan.id, user_id: @user.id).update(active: false)

          expect(json[:items].length).to be(included_plans.length)
          expect(json[:items].map { |item| item[:id] }).to contain_exactly(*included_plans.map(&:id))
        end

        it 'filters plans by title when requested' do
          matching = create(:plan, org: @user.org, title: 'Alpha Project')
          other = create(:plan, org: @user.org, title: 'Beta Project')
          matching.add_user!(@user.id, :creator)
          other.add_user!(@user.id, :creator)
          get(api_madmp_dmps_path, params: { title: 'Alpha' }, headers: @headers)

          expect(response).to have_http_status(:ok)
          json = JSON.parse(response.body).with_indifferent_access
          expect(json[:items].map { |item| item[:id] }).to eq([matching.id])
        end

        it 'preserves filter and sort params while returning the Common MaDMP list payload' do
          original_page_size = Rails.configuration.x.application.api_max_page_size
          Rails.configuration.x.application.api_max_page_size = 2

          begin
            3.times do |index|
              plan = create(:plan, org: @user.org, title: "Alpha Project #{index}")
              plan.add_user!(@user.id, :creator)
            end

            get(api_madmp_dmps_path, params: { title: 'Alpha', sort: 'created,desc', count: 2 }, headers: @headers)
            expect(response).to have_http_status(:ok)

            json = JSON.parse(response.body).with_indifferent_access
            expect(json[:items].length).to eq(2)
            expect(json[:total_count]).to be >= 2
          ensure
            Rails.configuration.x.application.api_max_page_size = original_page_size
          end
        end

        it 'filters plans by query across plan and dataset text fields' do
          matching_title = create(:plan, org: @user.org, title: 'Climate resilience plan',
                                         description: 'A plan for climate adaptation and biodiversity research.')
          matching_dataset = create(:plan, org: @user.org, title: 'Unrelated project',
                                           description: 'General operations')
          matching_dataset.research_outputs.create!(
            title: 'Biodiversity atlas',
            description: 'A dataset about climate adaptation.',
            output_type: :dataset,
            access: :open
          )
          other = create(:plan, org: @user.org, title: 'Finance report',
                                description: 'Everything else is finance and policy.')
          [matching_title, matching_dataset, other].each { |plan| plan.add_user!(@user.id, :creator) }

          get(api_madmp_dmps_path, params: { query: %w[climate biodiversity] }, headers: @headers)

          expect(response).to have_http_status(:ok)
          json = JSON.parse(response.body).with_indifferent_access
          expect(json[:items].map { |item| item[:id] }).to include(matching_title.id, matching_dataset.id)
        end

        it 'filters plans by created_after when requested' do
          older = create(:plan, org: @user.org, title: 'Older', created_at: 3.days.ago)
          newer = create(:plan, org: @user.org, title: 'Newer', created_at: 1.day.ago)
          older.add_user!(@user.id, :creator)
          newer.add_user!(@user.id, :creator)

          get(api_madmp_dmps_path, params: { created_after: 2.days.ago.to_date.iso8601 }, headers: @headers)

          expect(response).to have_http_status(:ok)
          json = JSON.parse(response.body).with_indifferent_access
          expect(json[:items].map { |item| item[:id] }).to include(newer.id)
          expect(json[:items].map { |item| item[:id] }).not_to include(older.id)
        end

        it 'rejects an unparseable created_after value with an invalid_query_string error' do
          get(api_madmp_dmps_path, params: { created_after: 'not-a-date' }, headers: @headers)
          expect(response).to have_http_status(:bad_request)
          json = JSON.parse(response.body)
          expect(json['error_code']).to eq('invalid_query_string')
        end

        it 'sorts by created date in descending order by default' do
          older = create(:plan, org: @user.org, title: 'Older', created_at: 2.days.ago)
          newer = create(:plan, org: @user.org, title: 'Newer', created_at: 1.day.ago)
          older.add_user!(@user.id, :creator)
          newer.add_user!(@user.id, :creator)

          get(api_madmp_dmps_path, headers: @headers)

          expect(response).to have_http_status(:ok)
          json = JSON.parse(response.body).with_indifferent_access
          expect(json[:items].map { |item| item[:id] }).to eq([newer.id, older.id])
        end

        it 'rejects unsupported sort values with an invalid_query_string error' do
          get(api_madmp_dmps_path, params: { sort: ['x,asc'] }, headers: @headers)

          expect(response).to have_http_status(:bad_request)
          json = JSON.parse(response.body)
          expect(json['error_code']).to eq('invalid_query_string')
        end

        it 'returns the requested page window without additional response metadata' do
          original_page_size = Rails.configuration.x.application.api_max_page_size
          Rails.configuration.x.application.api_max_page_size = 10

          create_list(:plan, 11, :publicly_visible) do |plan|
            plan.add_user!(@user.id, :commenter)
          end

          json = fetch_plans_json_response

          expect(json[:items].length).to eq(10)
          expect(json[:total_count]).to eq(11)

          Rails.configuration.x.application.api_max_page_size = original_page_size
        end

        it 'returns the requested record window for the given offset and count' do
          original_page_size = Rails.configuration.x.application.api_max_page_size
          Rails.configuration.x.application.api_max_page_size = 10

          create_list(:plan, 25, :publicly_visible) do |plan|
            plan.add_user!(@user.id, :commenter)
          end

          expected_ids = Plan.order(created_at: :desc).offset(10).limit(10).pluck(:id)

          get(api_madmp_dmps_path, params: { offset: '10', count: '10' }, headers: @headers)
          expect(response).to have_http_status(:ok)

          json = JSON.parse(response.body).with_indifferent_access
          expect(json[:items].map { |item| item[:id] }).to eq(expected_ids)

          Rails.configuration.x.application.api_max_page_size = original_page_size
        end
      end
    end

    shared_examples 'returns a 404 Plan not found' do
      it do
        expect(response.code).to eql('404')
        expect(response).to render_template('api/common_madmp/error')

        json = JSON.parse(response.body).with_indifferent_access

        expect(json[:error_code]).to eq('dmp_not_found')
        expect(json[:error_message]).to eq('Plan not found')
      end
    end

    describe 'GET /dmps/:id (show)' do
      context 'an invalid API token is included' do
        it 'returns a 401 and the expected Oauth 2.0 headers' do
          plan = create(:plan)
          expect_invalid_token_response { |headers| get(api_madmp_dmp_path(plan), headers: headers) }
        end
      end

      context 'a valid API token is included' do
        it 'returns a 200 and the requested plan' do
          plan = create(:plan, org: @user.org)
          plan.add_user!(@user.id, :creator)

          json = fetch_plan_json_response(plan)

          expect(response.code).to eql('200')
          expect(response.headers['Last-Modified']).to eq(plan.updated_at.httpdate)

          expect(json[:id]).to eq(plan.id)
          expect(json[:dmp]).to be_a(Hash)
          identifier = json.dig(:dmp, :dmp_id, :identifier)
          expect(identifier).to be_present
          expect(URI(identifier).path).to eq(api_madmp_dmp_path(plan))
        end

        context 'when the user does not have an active role on the plan' do
          before do
            other_plan = create(:plan)
            get(api_madmp_dmp_path(other_plan), headers: @headers)
          end

          it_behaves_like 'returns a 404 Plan not found'
        end

        context 'when the plan does not exist' do
          before { get(api_madmp_dmp_path(id: 0), headers: @headers) }

          it_behaves_like 'returns a 404 Plan not found'
        end
      end
    end

    describe 'POST /dmps (create)' do
      before do
        stub_ror_service
        mock_identifier_schemes
        create(:template, :publicly_visible, is_default: true, published: true)
        @json = JSON.parse(minimal_create_json).with_indifferent_access
      end

      it 'returns 403 if the OAuth app does not have the `write` scope' do
        expect_insufficient_scope_response do |headers|
          post(api_madmp_dmps_path, params: @json.to_json, headers: headers)
        end
      end

      it 'returns a 400 with a dmp_invalid error if the DMP is invalid' do
        post(api_madmp_dmps_path, params: { dmp: {} }.to_json, headers: @headers)

        expect(response).to have_http_status(:bad_request)
        expect(JSON.parse(response.body)['error_code']).to eq('dmp_invalid')
      end

      it 'returns a 400 with a bad_request error if the body is not valid JSON' do
        post(api_madmp_dmps_path, params: '{invalid json', headers: @headers)

        expect(response).to have_http_status(:bad_request)
        expect(JSON.parse(response.body)['error_code']).to eq('bad_request')
      end

      it 'creates the plan and returns the DMP with a 200' do
        expect do
          post(api_madmp_dmps_path, params: @json.to_json, headers: @headers)
        end.to change(Plan, :count).by(1)

        expect(response).to have_http_status(:ok)
        expect(response).to render_template('api/common_madmp/dmps/show')
        expect(response.headers['Last-Modified']).to be_present
        expect(JSON.parse(response.body)['id']).to eq(Plan.last.id)
      end

      context 'complete JSON' do
        before { @json = JSON.parse(complete_create_json).with_indifferent_access }

        it 'returns a 200 if the incoming JSON is valid' do
          post(api_madmp_dmps_path, params: @json.to_json, headers: @headers)

          expect(response).to have_http_status(:ok)
          expect(response).to render_template('api/common_madmp/dmps/show')
        end

        it 'returns a 409 dmp_already_exists error if the dmp_id refers to an existing plan' do
          existing = create(:plan, org: @user.org)
          existing.add_user!(@user.id, :creator)
          @json[:dmp][:dmp_id] = { type: 'url', identifier: "http://www.example.com#{api_madmp_dmp_path(existing)}" }

          expect do
            post(api_madmp_dmps_path, params: @json.to_json, headers: @headers)
          end.not_to change(Plan, :count)

          expect(response).to have_http_status(:conflict)
          expect(response).to render_template('api/common_madmp/error')
          json = JSON.parse(response.body)
          expect(json['error_code']).to eq('dmp_already_exists')
          expect(json['error_message']).to eq('Plan already exists. Send an update instead.')
        end

        it 'fails if invalid JSON is passed' do
          Api::V2::Deserialization::Plan.stubs(:deserialize).raises(JSON::ParserError)
          post(api_madmp_dmps_path, params: @json.to_json, headers: @headers)

          expect(response).to have_http_status(:bad_request)
          expect(response).to render_template('api/common_madmp/error')

          json = JSON.parse(response.body)
          expect(json['error_code']).to eq('dmp_invalid')
          expect(json['error_message']).to eq('Invalid JSON')
        end

        it 'fails if the JSON could not be deserialized to a Plan' do
          Api::V2::Deserialization::Plan.stubs(:deserialize).returns(nil)
          post(api_madmp_dmps_path, params: @json.to_json, headers: @headers)

          expect(response).to have_http_status(:bad_request)
          expect(response).to render_template('api/common_madmp/error')

          json = JSON.parse(response.body)
          expect(json['error_code']).to eq('dmp_invalid')
          expect(json['error_message']).to eq('Invalid JSON')
        end

        it 'returns contextualized errors' do
          @json[:dmp][:title] = {}
          post(api_madmp_dmps_path, params: @json.to_json, headers: @headers)

          expect(response).to have_http_status(:bad_request)
          expect(response).to render_template('api/common_madmp/error')

          json = JSON.parse(response.body)
          expect(json['error_code']).to eq('dmp_invalid')
          expect(json['error_message']).to eq(':title is a required field')
        end

        it 'creates the Plan' do
          post(api_madmp_dmps_path, params: @json.to_json, headers: @headers)

          expect(response).to have_http_status(:ok), "Unable to create Plan: #{response.body.inspect}"
          expect(response).to render_template('api/common_madmp/dmps/show')
          expect(response).to render_template('api/v2/plans/_show')

          original = @json[:dmp]
          json = JSON.parse(response.body).with_indifferent_access
          created = json[:dmp]
          dmp = Plan.find_by(id: json[:id])

          expect(dmp.present?).to be(true)
          expect(created[:title]).to eql(original[:title])
          expect(dmp.title).to eql(original[:title])

          expect(created[:description]).to eql(original[:description])
          expect(dmp.description).to eql(original[:description])

          # Defaulting lang to English for now since the Plan does not retain this info
          expect(created[:language]).to eql('eng')

          expect(created[:created]).to eql(dmp.created_at.to_formatted_s(:iso8601))
          expect(created[:modified]).to eql(dmp.updated_at.to_formatted_s(:iso8601))

          expect(created[:ethical_issues_exist]).to eql(original[:ethical_issues_exist])
          bool = Api::V2::ConversionService.yes_no_unknown_to_boolean(created[:ethical_issues_exist])
          expect(bool).to eql(dmp.ethical_issues)
          expect(created[:ethical_issues_description]).to eql(original[:ethical_issues_description])
          expect(created[:ethical_issues_report]).to eql(original[:ethical_issues_report])

          expect(created[:dmp_id][:type]).to eql('url')
          expect(URI(created[:dmp_id][:identifier]).path).to eq(api_madmp_dmp_path(dmp))

          # Contact verification
          expect(created[:contact][:mbox]).to eql(@user.email)
          expect(created[:contact][:name]).to eql(@user.name(false))
          expect(created[:contact][:affiliation][:name]).to eql(@user.org.name)
          expect(created[:contact][:mbox]).to eql(dmp.owner.email)
          expect(created[:contact][:name]).to eql(dmp.owner.name(false))
          expect(created[:contact][:affiliation][:name]).to eql(dmp.owner.org.name)

          # Contributor verification
          expect(created[:contributor].length).to eql(original[:contributor].length)
          created[:contributor].each do |contributor|
            orig_contrib = original[:contributor].select do |c|
              c[:mbox] == contributor[:mbox] || c[:name] == contributor[:name]
            end

            contrib = Contributor.find_by(email: orig_contrib.first[:mbox])
            expect(contributor[:name]).to eql(orig_contrib.first[:name])
            expect(contributor[:mbox]).to eql(orig_contrib.first[:mbox])

            # If the request body affiliation was an existing org,
            # make sure that affiliation is included in the response body.
            org = Org.find_by(name: orig_contrib.first.dig(:affiliation, :name))
            expect(contributor[:affiliation].present?).to eq(org.present?)

            expect(contributor[:name]).to eql(contrib.name)
            expect(contributor[:mbox]).to eql(contrib.email)

            contributor[:role].each do |role|
              expect(orig_contrib.first[:role].include?(role)).to be(true)
              r = Api::V2::DeserializationService.translate_role(role: role)
              expect(contrib.send(:"#{r}?")).to be(true)
            end
          end

          # Project verification
          # There is no Project model so the project->title and project->description should be
          # the same as the Plan's
          project = created.fetch(:project, [{}]).first
          expect(created[:title]).to eql(project[:title])
          expect(created[:description]).to eql(project[:description])
          expect(Time.zone.parse(project[:start])).to eql(Time.zone.parse(original.fetch(:project, [{}]).first[:start]))
          expect(Time.zone.parse(project[:end])).to eql(Time.zone.parse(original.fetch(:project, [{}]).first[:end]))
          expect(project[:start]).to eql(dmp.start_date.to_formatted_s(:iso8601))
          expect(project[:end]).to eql(dmp.end_date.to_formatted_s(:iso8601))

          # Funding verification
          funding = project.fetch(:funding, [{}]).first
          orig_funding = original.fetch(:project, [{}]).first.fetch(:funding, [{}]).first
          expect(funding[:name]).to eql(orig_funding[:name])
          expect(funding[:funding_status]).to eql(orig_funding[:funding_status])
          expect(funding[:grant_id][:identifier]).to eql(orig_funding[:grant_id][:identifier])
          opp_id = funding[:dmproadmap_funding_opportunity_id][:identifier]
          expect(opp_id).to eql(orig_funding[:dmproadmap_funding_opportunity_id][:identifier])

          # Template verification
          expected_template = Api::V2::Deserialization::Plan.send(:find_template, json: original)
          expect(dmp.template).to eql(expected_template)
        end
      end
    end
    # TODO: Copy over PUT /api/v2/plans/:id specs as a baseline for PUT /api/madmp/dmps/:id
  end
end
