# frozen_string_literal: true

require 'rails_helper'
require 'rake'

RSpec.describe 'plan_snapshots:repair_http_identifiers' do
  let(:task) { Rake::Task['plan_snapshots:repair_http_identifiers'] }
  let(:plan) { create(:plan, :snapshot_ready) }
  let(:url) { Rails.application.routes.url_helpers.api_v2_plan_url(plan).sub(/\Ahttps:/, 'http:') }

  before(:all) do
    Rails.application.load_tasks unless Rake::Task.task_defined?('plan_snapshots:repair_http_identifiers')
  end

  before { task.reenable }

  def snapshot_with_identifier(identifier, type: 'url', version: 1)
    json = PlanSnapshotValues.mock_rda_json(type: type, identifier: identifier)
    create(:plan_snapshot, :calculated_checksum, plan: plan, version: version, rda_json: json)
  end

  it 'repairs an HTTP URL identifier and refreshes its checksum' do
    snapshot = snapshot_with_identifier(url)
    snapshot.update_column(:fixity_checked_at, Time.current)
    old_json = snapshot.rda_json.deep_dup
    old_extension = snapshot.extension_json.deep_dup
    old_updated_at = snapshot.updated_at

    expect { task.invoke }.to output(/Updated 1 snapshot/).to_stdout
    snapshot.reload
    old_json['dmp']['dmp_id']['identifier'] = url.sub('http:', 'https:')
    expect(snapshot.rda_json).to eq(old_json)
    expect(snapshot.extension_json).to eq(old_extension)
    expect(snapshot.updated_at).to eq(old_updated_at)
    expect(snapshot.fixity_checked_at).to be_nil
    expect(snapshot.fixity_check_passed?).to be(true)
  end

  it 'repairs HTTP URL identifiers with a different host and path' do
    host = URI.parse(url).host
    other_url = url.sub(host, "other.#{host}").sub('/api/v2/plans/', '/other-path/')
    snapshot = snapshot_with_identifier(other_url)

    expect { task.invoke }.to output(/Updated 1 snapshot/).to_stdout
    expect(snapshot.reload.dmp_id.identifier).to eq(other_url.sub('http:', 'https:'))
  end

  it 'leaves non-URL and already-HTTPS identifiers unchanged' do
    doi = snapshot_with_identifier(url, type: 'doi')
    already_https = snapshot_with_identifier(url.sub('http:', 'https:'), version: 2)

    expect { task.invoke }.to output(/Updated 0 snapshot/).to_stdout
    expect(doi.reload.dmp_id.identifier).to eq(url)
    expect(already_https.reload.dmp_id.identifier).to eq(url.sub('http:', 'https:'))
  end

  it 'previews without changing records' do
    snapshot = snapshot_with_identifier(url)
    original_dry_run = ENV.fetch('DRY_RUN', nil)
    ENV['DRY_RUN'] = '1'

    expect { task.invoke }.to output(/Would update 1 snapshot/).to_stdout
    expect(snapshot.reload.dmp_id.identifier).to eq(url)
    expect(snapshot.fixity_check_passed?).to be(true)
  ensure
    ENV['DRY_RUN'] = original_dry_run
  end

  it 'reports and leaves snapshots with failed fixity checks unchanged' do
    snapshot = snapshot_with_identifier(url)
    snapshot.update_column(:checksum, 'a' * 32)

    expect { task.invoke }
      .to output(/Updated 0 snapshot/).to_stdout
      .and raise_error(RuntimeError, /#{snapshot.id}/)
    expect(snapshot.reload.dmp_id.identifier).to eq(url)
    expect(snapshot.checksum).to eq('a' * 32)
  end
end
