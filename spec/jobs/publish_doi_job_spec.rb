# frozen_string_literal: true

require 'rails_helper'

RSpec.describe PublishDoiJob, type: :job do
  let(:snapshot) { create(:plan_snapshot, visibility: :publicly_visible) }
  let(:datacite) { ExternalApis::DataciteService }

  around do |example|
    original_adapter = described_class.queue_adapter
    described_class.queue_adapter = :test
    example.run
  ensure
    described_class.queue_adapter = original_adapter
  end

  before do
    datacite.stubs(:active?).returns(true)
    datacite.stubs(:minting_base_url).returns('https://datacite.example')
  end

  def stub_failed_update
    datacite.update_doi(doi_id: '10.1234/example', payload: {})
    raise 'Expected DataCite request to fail'
  rescue ExternalApis::DataciteService::Error => e
    DoiPublisherService.stubs(:update_canonical_and_relationships).raises(e)
  end

  [Net::ReadTimeout, Net::WriteTimeout].each do |timeout_class|
    it "retries wrapped #{timeout_class} and stops after three attempts" do
      HTTParty.stubs(:put).raises(timeout_class)
      # Let the service wrap the timeout, then make the publisher raise that error in the job.
      stub_failed_update
      job = described_class.new(snapshot)

      # The test adapter records retries but does not execute them, so run each attempt directly.
      2.times { job.perform_now }
      expect(described_class.queue_adapter.enqueued_jobs.size).to eq(2)
      expect { job.perform_now }.to raise_error(datacite::TransientError) { |error|
        expect(error.cause).to be_a(timeout_class)
      }
      expect(described_class.queue_adapter.enqueued_jobs.size).to eq(2)
    end
  end

  [408, 429, 500, 503].each do |status|
    it "retries a DataCite #{status} response" do
      stub_request(:put, 'https://datacite.example/dois/10.1234%2Fexample')
        .to_return(status: status, body: 'DataCite error')
      stub_failed_update

      expect { described_class.perform_now(snapshot) }
        .to change { described_class.queue_adapter.enqueued_jobs.size }.by(1)
    end
  end

  it 'does not retry a non-transient DataCite response' do
    stub_request(:put, 'https://datacite.example/dois/10.1234%2Fexample')
      .to_return(status: 422, body: 'Invalid metadata')
    stub_failed_update

    expect { described_class.perform_now(snapshot) }
      .to raise_error(datacite::Error) { |error| expect(error.status).to eq(422) }
    expect(described_class.queue_adapter.enqueued_jobs).to be_empty
  end

  it 'does not retry when DataCite is disabled' do
    datacite.stubs(:active?).returns(false)
    stub_failed_update

    expect { described_class.perform_now(snapshot) }
      .to raise_error(datacite::Error, /disabled/)
    expect(described_class.queue_adapter.enqueued_jobs).to be_empty
  end

  it 'does not retry an invalid DataCite response body' do
    stub_request(:put, 'https://datacite.example/dois/10.1234%2Fexample')
      .to_return(status: 200, body: 'invalid JSON')
    stub_failed_update

    expect { described_class.perform_now(snapshot) }
      .to raise_error(datacite::Error, /JSON::ParserError/)
    expect(described_class.queue_adapter.enqueued_jobs).to be_empty
  end
end
