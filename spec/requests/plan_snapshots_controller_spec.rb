# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'PlanSnapshotsController', type: :request do
  let(:plan) { create(:plan, :snapshot_ready) }
  let(:user) { create(:user) }

  let(:visibility) { PlanSnapshot.visibilities.keys.first }
  let(:post_params) { { plan_snapshot: { visibility: visibility } } }

  before { sign_in(user) }

  def json
    JSON.parse(response.body)
  end

  def authorize_as(role)
    create(:role, role, plan: plan, user: user)
  end

  def assert_redirected_to_landing_or_tombstone
    return unless response.redirect?

    raise "Redirected to #{response.location} | flash: #{flash.to_h.inspect}"
  end

  shared_examples 'an authorized request' do
    it 'returns 200 OK' do
      subject
      expect(response).to have_http_status(:ok)
    end
  end

  shared_examples 'an unauthorized request' do
    it 'redirects as unauthorized' do
      subject

      expect(response).to redirect_to(plans_url)
      follow_redirect!

      expect(flash[:alert]).to eq('You are not authorized to perform this action.')
    end
  end

  shared_examples 'returns snapshot json' do
    it 'includes snapshot data' do
      subject

      expect(json).to include(snapshot.rda_json)
    end
  end

  describe 'GET /plans/:plan_id/versions' do
    let(:snapshot) { create(:plan_snapshot, plan: plan) }
    let(:request_path) { plan_snapshots_path(plan) }
    subject { get request_path }

    before { create(:plan_snapshot, plan: plan) }

    context 'when authorized' do
      before { authorize_as(:commenter) }

      include_examples 'an authorized request'
    end

    context 'when unauthorized' do
      include_examples 'an unauthorized request'
    end
  end

  describe 'GET /plans/:plan_id/versions/:version' do
    let(:snapshot) { create(:plan_snapshot, plan: plan) }
    let(:request_path) { plan_snapshot_path(plan, snapshot) }
    subject { get request_path }

    context 'when authorized' do
      before do
        authorize_as(:commenter)
        PlanSnapshots::FixityCheckService.stubs(:new).returns(stub(call: { status: :ok }))
      end

      it 'renders the HTML landing page by default' do
        subject

        assert_redirected_to_landing_or_tombstone
        expect(response).to have_http_status(:ok)
        expect(response.media_type).to eq('text/html')
      end

      context 'when requesting JSON explicitly' do
        let(:request_path) { plan_snapshot_path(plan, snapshot, format: :json) }

        include_examples 'an authorized request'
        include_examples 'returns snapshot json'
      end

      context 'when requesting PDF explicitly' do
        let(:request_path) { plan_snapshot_path(plan, snapshot, format: :pdf) }

        it 'renders the PDF response path' do
          subject

          expect(response).to have_http_status(:ok)
          expect(response.media_type).to eq('application/pdf')
          expect(response.body).to be_present
          expect(response.headers['Content-Disposition']).to include(snapshot.version.to_s)
          expect(response.headers['Content-Disposition']).to include('_v')
        end
      end
    end

    context 'when snapshot is publicly_visible and user is unauthenticated' do
      let(:snapshot) { create(:plan_snapshot, plan: plan, visibility: 'publicly_visible') }

      before do
        sign_out(:user)
        create(:identifier, identifiable: snapshot, value: 'https://doi.org/10.83996/snapshot-1')
        PlanSnapshots::FixityCheckService.stubs(:new).returns(stub(call: { status: :ok }))
      end

      it 'allows viewing the HTML landing page without signing in' do
        subject

        assert_redirected_to_landing_or_tombstone
        expect(response).to have_http_status(:ok)
        expect(response.media_type).to eq('text/html')
      end
    end

    context 'when snapshot is tombstoned' do
      let(:snapshot) do
        create(:plan_snapshot, plan: plan, tombstoned_at: Time.current, removal_reason: 'Sensitive data issue')
      end

      before { sign_out(:user) }

      it 'renders the HTML tombstone page without running fixity checks' do
        PlanSnapshots::FixityCheckService.expects(:new).never

        subject

        assert_redirected_to_landing_or_tombstone
        expected_contributor = snapshot.contributors.first.name

        expect(response).to have_http_status(:ok)
        expect(response.media_type).to eq('text/html')
        expect(response.body).to include('This version is no longer available')
        expect(response.body).to include('Sensitive data issue')
        expect(response.body).to include(snapshot.title.presence || plan.title)
        expect(response.body).to include(expected_contributor)
        expect(response.body).to include(plan.org.name)
      end
    end

    context 'when fixity check fails' do
      let(:snapshot) { create(:plan_snapshot, plan: plan) }

      before do
        authorize_as(:commenter)
        PlanSnapshots::FixityCheckService
          .stubs(:new)
          .returns(stub(call: { status: :failed, error: 'corrupt' }))
      end

      it 'returns unprocessable entity' do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json['error']).to be_present
      end
    end

    context 'when unauthorized' do
      include_examples 'an unauthorized request'
    end
  end

  describe 'POST /plans/:plan_id/versions' do
    let(:request_path) { plan_snapshots_path(plan) }
    subject { post request_path, params: post_params }

    context 'when authorized' do
      before { authorize_as(:administrator) }

      it 'creates a snapshot' do
        expect { subject }.to change(plan.snapshots, :count).by(1)

        expect(response).to redirect_to(plan_snapshots_path(plan))

        expect(plan.snapshots.order(:version).last.visibility).to eq(visibility)
      end
    end

    context 'when the plan snapshot is publicly_visible' do
      let(:visibility) { 'publicly_visible' }

      before do
        clear_enqueued_jobs
        authorize_as(:administrator)
        DoiPublisherService.stubs(:publish_snapshot_doi).returns('https://doi.org/10.83996/snapshot-1')
      end

      it 'enqueues PublishDoiJob and sets the queued notice' do
        expect do
          subject
        end.to change { ActiveJob::Base.queue_adapter.enqueued_jobs.size }.by(1)

        enqueued_job = ActiveJob::Base.queue_adapter.enqueued_jobs.last
        expect(enqueued_job[:job]).to eq(PublishDoiJob)

        expect(response).to redirect_to(plan_snapshots_path(plan))
        expect(flash[:notice]).to eq('New version published. DOI minting has been queued and will complete shortly.')
      end

      context 'when DOI minting fails with an exception' do
        before do
          authorize_as(:administrator)
          DoiPublisherService.stubs(:publish_snapshot_doi).raises(StandardError, 'DataCite API error')
        end

        it 'logs the error and redirects with an alert' do
          Rails.logger.expects(:error).with(
            "Version publishing cancelled — DOI minting failed for Plan ##{plan.id}: DataCite API error"
          )

          subject

          expect(response).to redirect_to(plan_snapshots_path(plan))
          expect(flash[:alert]).to eq('Unable to publish version because DOI minting failed.')
        end
      end
    end

    context 'when the plan snapshot is privately_visible' do
      let(:visibility) { 'privately_visible' }

      before do
        authorize_as(:administrator)
      end

      it 'does not mint a DOI and sets the standard notice' do
        DoiPublisherService.expects(:publish_snapshot_doi).never

        subject

        expect(response).to redirect_to(plan_snapshots_path(plan))
        expect(flash[:notice]).to eq('New version published.')
      end
    end

    context 'when the plan is not ready for snapshot creation' do
      let(:invalid_snapshot) do
        snapshot = PlanSnapshot.new
        snapshot.errors.add(:plan, 'is not ready for snapshot creation')
        snapshot
      end

      before do
        authorize_as(:administrator)
        PlanSnapshot
          .stubs(:create_from_plan)
          .returns(invalid_snapshot)
      end

      it 'does not create a snapshot and redirects with an alert' do
        expect { subject }.not_to change(plan.snapshots, :count)

        expect(response).to redirect_to(plan_snapshots_path(plan))
        expect(flash[:alert]).to include('Unable to create the version.')
        expect(flash[:alert]).to include('Plan is not ready for snapshot creation')
      end
    end

    context 'when the plan has not changed since the previous snapshot' do
      let(:invalid_snapshot) do
        snapshot = PlanSnapshot.new
        snapshot.errors.add(:base,
                            'A new version cannot be published because the plan has not changed since the last version')
        snapshot
      end

      before do
        authorize_as(:administrator)
        PlanSnapshot
          .stubs(:create_from_plan)
          .returns(invalid_snapshot)
      end

      it 'does not create a snapshot and redirects with an alert' do
        expect { subject }.not_to change(plan.snapshots, :count)

        expect(response).to redirect_to(plan_snapshots_path(plan))
        expect(flash[:alert]).to include('Unable to create the version.')
        expect(flash[:alert]).to include(
          'A new version cannot be published because the plan has not changed since the last version'
        )
      end
    end

    context 'when generated snapshot JSON is missing required fields' do
      let(:invalid_snapshot) do
        snapshot = PlanSnapshot.new
        snapshot.errors.add(:rda_json, 'Required fields are missing from the generated JSON')
        snapshot
      end

      before do
        authorize_as(:administrator)
        PlanSnapshot
          .stubs(:create_from_plan)
          .returns(invalid_snapshot)
      end

      it 'does not create a snapshot and redirects with a generic alert' do
        ActionMailer::Base.deliveries.clear

        expect do
          subject
        end.to change(ActionMailer::Base.deliveries, :count).by(1)
                                                            .and change(plan.snapshots, :count).by(0)

        expect(response).to redirect_to(plan_snapshots_path(plan))
        expect(flash[:alert]).to eq(
          'An error was detected and a new version cannot be published at this time. ' \
          'The administrators of the repository have been alerted.'
        )
      end
    end

    context 'when plan_snapshot params are missing' do
      let(:post_params) { {} }

      before { authorize_as(:administrator) }

      it 'creates a privately visible snapshot and redirects with a notice' do
        expect { subject }.to change(plan.snapshots, :count).by(1)

        expect(response).to redirect_to(plan_snapshots_path(plan))
        expect(flash[:notice]).to eq('New version published.')
        expect(plan.snapshots.order(:version).last.visibility).to eq('privately_visible')
      end
    end

    context 'when unauthorized' do
      it 'does not create a snapshot' do
        expect { subject }.not_to change(plan.snapshots, :count)

        expect(response).to redirect_to(plans_url)
      end
    end
  end

  describe 'PATCH /plans/:plan_id/versions/:version/tombstone' do
    let(:snapshot) { create(:plan_snapshot, plan: plan, visibility: 'publicly_visible') }
    let(:request_path) { tombstone_plan_snapshot_path(plan, snapshot) }
    let(:removal_reason) { 'Formal retraction' }
    let(:patch_params) { { removal_reason: removal_reason } }

    subject { patch request_path, params: patch_params }

    context 'when user is a super admin' do
      let(:user) { create(:user, :super_admin) }

      before do
        @scheme = create(:identifier_scheme, :datacite)
        create(:identifier, identifiable: snapshot, value: 'https://doi.org/10.83996/snapshot-1',
                            identifier_scheme: @scheme)
      end

      it 'tombstones the snapshot and redirects with a notice' do
        DoiPublisherService.stubs(:tombstone_snapshot_doi)

        subject

        snapshot.reload
        expect(snapshot.tombstoned_at).to be_present
        expect(snapshot.removal_reason).to eq('Formal retraction')
        expect(response).to redirect_to(plan_snapshots_path(plan))
        expect(flash[:notice]).to eq(
          "Version #{snapshot.version} has been tombstoned and its DOI status has been updated to registered."
        )
      end

      it 'enqueues PublishDoiJob when snapshot has an identifier and plan has a dmp_id' do
        clear_enqueued_jobs
        create(:identifier, identifiable: snapshot, value: 'https://doi.org/10.83996/snapshot-1')
        Plan.any_instance.stubs(:dmp_id).returns('https://doi.org/10.83996/plan-1')
        DoiPublisherService.stubs(:tombstone_snapshot_doi)

        expect do
          subject
        end.to have_enqueued_job(PublishDoiJob)

        enqueued_job = ActiveJob::Base.queue_adapter.enqueued_jobs.last
        expect(enqueued_job[:args].first['_aj_globalid']).to include("PlanSnapshot/#{snapshot.id}")
      end

      it 'rolls back and redirects without exposing DataCite errors when the DOI update fails' do
        create(:identifier, identifiable: snapshot, value: 'https://doi.org/10.83996/snapshot-1')
        ExternalApis::DataciteService.expects(:update_doi)
                                     .raises(ExternalApis::DataciteService::Error, 'DataCite response details')
        clear_enqueued_jobs

        expect { subject }.not_to have_enqueued_job(PublishDoiJob)

        expect(snapshot.reload.tombstoned_at).to be_nil
        expect(snapshot.removal_reason).to be_nil
        expect(response).to redirect_to(plan_snapshots_path(plan))
        expect(flash[:alert]).to eq('Something went wrong. Unable to remove version. Please try again later.')
      end

      context 'when removal_reason is missing' do
        let(:patch_params) { {} }

        it 'does not tombstone the snapshot and redirects with an alert' do
          DoiPublisherService.stubs(:tombstone_snapshot_doi)

          subject

          snapshot.reload
          expect(snapshot.tombstoned_at).to be_nil
          expect(response).to redirect_to(plan_snapshots_path(plan))
          expect(flash[:alert]).to eq('Something went wrong. Unable to remove version. Please try again later.')
        end
      end

      context 'when removal_reason is invalid' do
        let(:removal_reason) { 'Invalid reason' }

        it 'shows the removal reason validation message' do
          subject

          expect(snapshot.reload.tombstoned_at).to be_nil
          expect(response).to redirect_to(plan_snapshots_path(plan))
          expect(flash[:alert]).to include('Removal reason must be a valid reason for removal.')
        end
      end

      it 'shows other validation errors using the standard failure message' do
        snapshot.errors.add(:checksum, :invalid, message: 'internal validation details')
        PlanSnapshot.any_instance.stubs(:update!).raises(ActiveRecord::RecordInvalid.new(snapshot))

        subject

        expect(snapshot.reload.tombstoned_at).to be_nil
        expect(response).to redirect_to(plan_snapshots_path(plan))
        expect(flash[:alert]).to include('Checksum internal validation details')
      end
    end

    context 'when user is a plan administrator but not a super admin' do
      before { authorize_as(:administrator) }

      it 'does not tombstone the snapshot' do
        subject

        expect(snapshot.reload.tombstoned_at).to be_nil
      end

      include_examples 'an unauthorized request'
    end

    context 'when unauthorized' do
      it 'does not tombstone the snapshot' do
        subject

        expect(snapshot.reload.tombstoned_at).to be_nil
      end

      include_examples 'an unauthorized request'
    end
  end
end
