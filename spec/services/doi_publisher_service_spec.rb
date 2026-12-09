# frozen_string_literal: true

require 'rails_helper'

RSpec.describe DoiPublisherService, type: :service do
  include_context 'with datacite configuration'

  let(:plan) { create(:plan, :snapshot_ready) }
  let(:snapshot) { create(:plan_snapshot, plan: plan, version: 2, created_at: 1.day.ago) }
  let(:shoulder) { '10.83996' }
  let(:org) do
    create(
      :org,
      name: 'Digital Research Alliance of Canada'
    )
  end

  before do
    Rails.configuration.x.datacite.stubs(:shoulder).returns(shoulder)
    create(:identifier_scheme, :doi)
  end

  describe '.publish_snapshot_doi' do
    context 'when doi IdentifierScheme is missing' do
      before { IdentifierScheme.find_by(name: 'doi')&.destroy }

      it 'raises an ActiveRecord::RecordNotFound error' do
        expect { described_class.publish_snapshot_doi(snapshot) }
          .to raise_error(ActiveRecord::RecordNotFound)
      end
    end

    context 'when the snapshot has already been published' do
      let!(:existing_doi) do
        create(:identifier, identifiable: snapshot, identifier_scheme: IdentifierScheme.doi, value: 'https://doi.org/10.83996/existing-snapshot')
      end

      it 'returns the existing DOI value without making API requests' do
        expect(described_class.publish_snapshot_doi(snapshot)).to eq('https://doi.org/10.83996/existing-snapshot')
      end
    end

    context 'when minting a snapshot DOI' do
      before do
        stub_request(:post, %r{/dois\z})
          .to_return do |req|
            body = JSON.parse(req.body)
            requested_doi = body.dig('data', 'attributes', 'doi')
            { status: 201, body: { data: { id: requested_doi, type: 'dois' } }.to_json }
          end
      end

      it 'mints a snapshot DOI for the snapshot' do
        described_class.publish_snapshot_doi(snapshot)

        expect(snapshot.reload.identifier.value).to eq("https://doi.org/#{shoulder}/dmp.#{plan.id}.v2")
      end
    end

    context 'when DataCite returns 409 Conflict (DOI already minted on previous failed attempt)' do
      before do
        stub_request(:post, %r{/dois\z})
          .to_return(status: 409, body: { errors: [{ title: 'DOI already exists' }] }.to_json)
      end

      it 'rescues the 409 and successfully creates the local Identifier record' do
        described_class.publish_snapshot_doi(snapshot)

        expect(snapshot.reload.identifier.value).to eq("https://doi.org/#{shoulder}/dmp.#{plan.id}.v2")
      end
    end
  end

  describe '.tombstone_snapshot_doi' do
    let(:tombstone_url) { "https://example.org/plans/#{plan.id}/versions/#{snapshot.version}/tombstone" }

    context 'when the snapshot does not have an identifier' do
      it 'returns nil without making API requests' do
        result = described_class.tombstone_snapshot_doi(snapshot, tombstone_url: tombstone_url)

        expect(result).to be_nil
        expect(a_request(:put, %r{/dois})).not_to have_been_made
      end
    end

    context 'when the snapshot has a DOI identifier' do
      let!(:snapshot_doi) do
        create(:identifier,
               identifiable: snapshot,
               identifier_scheme: IdentifierScheme.doi,
               value: 'https://doi.org/10.83996/snapshot-2')
      end

      before do
        stub_request(:put, %r{/dois/10\.83996%2Fsnapshot-2})
          .to_return(status: 200, body: { data: { id: '10.83996/snapshot-2', type: 'dois' } }.to_json)
      end

      it 'sends a PUT request to DataCite with event "hide" and the tombstone URL' do
        described_class.tombstone_snapshot_doi(snapshot, tombstone_url: tombstone_url)

        expect(
          a_request(:put, %r{/dois/10\.83996%2Fsnapshot-2}).with do |req|
            body = JSON.parse(req.body)
            data = body['data']
            attributes = data['attributes']

            data['id'] == '10.83996/snapshot-2' &&
              data['type'] == 'dois' &&
              attributes['event'] == 'hide' &&
              attributes['url'] == tombstone_url
          end
        ).to have_been_made.once
      end

      context 'when DataCite returns an error response' do
        before do
          stub_request(:put, %r{/dois/10\.83996%2Fsnapshot-2})
            .to_return(status: 500, body: { errors: [{ title: 'Internal Server Error' }] }.to_json)
        end

        it 'raises an error so the caller can roll back' do
          expect { described_class.tombstone_snapshot_doi(snapshot, tombstone_url: tombstone_url) }
            .to raise_error(StandardError)
        end
      end
    end
  end

  describe '.update_canonical_and_relationships' do
    context 'when the plan already has a canonical DOI' do
      let!(:canonical_doi) do
        create(:identifier, identifiable: plan, identifier_scheme: IdentifierScheme.doi, value: 'https://doi.org/10.83996/canonical-1')
      end

      before do
        stub_request(:put, %r{/dois/10.83996%2Fcanonical-1})
          .to_return(status: 200, body: { data: { id: '10.83996/canonical-1', type: 'dois' } }.to_json)
      end

      it 'reuses the existing canonical DOI and updates its relationships' do
        expect { described_class.update_canonical_and_relationships(snapshot) }
          .not_to change { plan.identifiers.where(identifier_scheme: IdentifierScheme.doi).count }

        expect(a_request(:put, %r{/dois/10.83996%2Fcanonical-1})).to have_been_made
      end
    end
  end

  describe '.previous_snapshot_doi' do
    let(:doi_scheme) { IdentifierScheme.doi }
    let!(:snapshot_v1) { create(:plan_snapshot, plan: plan, version: 1) }
    let!(:snapshot_v1_doi) do
      create(:identifier, identifiable: snapshot_v1, identifier_scheme: doi_scheme, value: 'https://doi.org/10.83996/v1')
    end
    let!(:snapshot_v2) { create(:plan_snapshot, plan: plan, version: 2) } # Private, no DOI
    let!(:snapshot_v3) { create(:plan_snapshot, plan: plan, version: 3) }

    it 'returns the identifier of the latest preceding snapshot that has a DOI' do
      result = described_class.send(:previous_snapshot_doi, snapshot_v3)
      expect(result).to eq(snapshot_v1_doi)
    end

    it 'returns nil when no prior snapshots have a DOI' do
      result = described_class.send(:previous_snapshot_doi, snapshot_v1)
      expect(result).to be_nil
    end
  end

  describe 'creator naming in DataCite payload' do
    def extract_creator_names(request_body)
      parsed = JSON.parse(request_body)
      creators = parsed.dig('data', 'attributes', 'creators') || []
      creators.map { |creator| creator['name'] }
    end

    it 'falls back to user email when creator name is generic' do
      captured_bodies = []
      stub_request(:post, %r{/dois\z}).to_return do |req|
        captured_bodies << req.body
        body = JSON.parse(req.body)
        requested_doi = body.dig('data', 'attributes', 'doi')
        { status: 201, body: { data: { id: requested_doi, type: 'dois' } }.to_json }
      end

      user = create(:user, org: org, firstname: 'First name', surname: 'Last name', email: 'placeholder@example.org')
      create(:role, :creator, plan: plan, user: user)

      described_class.publish_snapshot_doi(snapshot)

      creator_names = captured_bodies.flat_map { |body| extract_creator_names(body) }

      expect(creator_names).to include('placeholder@example.org')
      expect(creator_names).not_to include(false, 'Last name, First name')
    end

    it 'uses formatted name when creator name is not generic' do
      captured_bodies = []
      stub_request(:post, %r{/dois\z}).to_return do |req|
        captured_bodies << req.body
        body = JSON.parse(req.body)
        requested_doi = body.dig('data', 'attributes', 'doi')
        { status: 201, body: { data: { id: requested_doi, type: 'dois' } }.to_json }
      end

      generic_user = create(:user, org: org, firstname: 'First name', surname: 'Last name',
                                   email: 'creator1@example.org')
      real_user = create(:user, org: org, firstname: 'Jane', surname: 'Doe', email: 'creator2@example.org')
      create(:role, :creator, plan: plan, user: generic_user)
      create(:role, :creator, plan: plan, user: real_user)

      described_class.publish_snapshot_doi(snapshot)

      creator_names = captured_bodies.flat_map { |body| extract_creator_names(body) }

      expect(creator_names).to include('creator1@example.org', 'Doe, Jane')
      expect(creator_names).not_to include(false, 'Last name, First name')
    end
  end
end
