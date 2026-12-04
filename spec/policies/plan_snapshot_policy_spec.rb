# frozen_string_literal: true

require 'rails_helper'

RSpec.describe PlanSnapshotPolicy, type: :policy do
  subject { described_class.new(user, plan) }

  let(:plan) { create(:plan, :snapshot_ready) }
  let(:user) { create(:user) }

  shared_examples 'permits read access' do |action|
    it "permits #{action}" do
      is_expected.to permit_action(action)
    end
  end

  shared_examples 'forbids read access' do |action|
    it "forbids #{action}" do
      is_expected.to forbid_action(action)
    end
  end

  describe '#index?' do
    context 'when user can read the plan' do
      before do
        create(:role, :commenter, plan: plan, user: user)
      end

      include_examples 'permits read access', :index
    end

    context 'when user cannot read the plan' do
      include_examples 'forbids read access', :index
    end
  end

  describe '#show?' do
    context 'when user can read the plan' do
      before do
        create(:role, :commenter, plan: plan, user: user)
      end

      include_examples 'permits read access', :show
    end

    context 'when user cannot read the plan' do
      include_examples 'forbids read access', :show
    end

    context 'when record is a PlanSnapshot' do
      subject { described_class.new(user, snapshot) }

      context 'when snapshot is tombstoned' do
        let(:snapshot) do
          create(:plan_snapshot, plan: plan, tombstoned_at: Time.current, removal_reason: 'Sensitive data issue')
        end
        let(:user) { nil }

        include_examples 'permits read access', :show
      end

      context 'when snapshot is publicly visible with an identifier' do
        let(:snapshot) { create(:plan_snapshot, plan: plan, visibility: 'publicly_visible') }
        let(:user) { nil }

        before do
          create(:identifier, identifiable: snapshot, value: 'https://doi.org/10.83996/snapshot-1')
        end

        include_examples 'permits read access', :show
      end

      context 'when snapshot is publicly visible without an identifier' do
        let(:snapshot) { create(:plan_snapshot, plan: plan, visibility: 'publicly_visible') }
        let(:user) { nil }

        include_examples 'forbids read access', :show
      end

      context 'when snapshot is privately visible' do
        let(:snapshot) { create(:plan_snapshot, plan: plan, visibility: 'privately_visible') }

        context 'when user can read the plan' do
          before do
            create(:role, :commenter, plan: plan, user: user)
          end

          include_examples 'permits read access', :show
        end

        context 'when user is a guest' do
          let(:user) { nil }

          include_examples 'forbids read access', :show
        end
      end
    end

    context 'when user is a guest on a Plan' do
      let(:user) { nil }

      it 'raises Pundit::NotAuthorizedError on initialize' do
        expect { described_class.new(user, plan) }.to raise_error(Pundit::NotAuthorizedError)
      end
    end
  end

  describe '#create?' do
    context 'when user can administer the plan' do
      before do
        create(:role, :administrator, plan: plan, user: user)
      end

      it 'permits snapshot creation' do
        is_expected.to permit_action(:create)
      end
    end

    context 'when user cannot administer the plan' do
      it 'forbids snapshot creation' do
        is_expected.to forbid_action(:create)
      end
    end
  end

  describe '#tombstone?' do
    subject { described_class.new(user, snapshot) }

    let(:snapshot) { create(:plan_snapshot, plan: plan, visibility: 'publicly_visible') }

    context 'when user is a super admin' do
      let(:user) { create(:user, :super_admin) }

      it 'permits tombstoning an un-tombstoned public snapshot' do
        is_expected.to permit_action(:tombstone)
      end

      context 'when snapshot is already tombstoned' do
        let(:snapshot) do
          create(:plan_snapshot, plan: plan, visibility: 'publicly_visible',
                                 tombstoned_at: Time.current, removal_reason: 'Formal retraction')
        end

        it 'forbids tombstoning' do
          is_expected.to forbid_action(:tombstone)
        end
      end

      context 'when snapshot is privately visible' do
        let(:snapshot) { create(:plan_snapshot, plan: plan, visibility: 'privately_visible') }

        it 'forbids tombstoning' do
          is_expected.to forbid_action(:tombstone)
        end
      end
    end

    context 'when user is not a super admin' do
      before do
        create(:role, :administrator, plan: plan, user: user)
      end

      it 'forbids tombstoning' do
        is_expected.to forbid_action(:tombstone)
      end
    end

    context 'when user is a guest' do
      let(:user) { nil }

      it 'forbids tombstoning' do
        is_expected.to forbid_action(:tombstone)
      end
    end
  end
end
