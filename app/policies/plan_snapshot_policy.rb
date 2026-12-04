# frozen_string_literal: true

# Security rules for plan_snapshots
class PlanSnapshotPolicy < ApplicationPolicy
  # Guests are allowed only when the record is a snapshot, so that
  # show? can grant access to publicly visible or tombstoned ones.
  def initialize(user, record)
    if record.is_a?(PlanSnapshot)
      @user = user
      @record = record
    else
      super
    end
  end

  def index?
    plan_readable?(record)
  end

  def show?
    return plan_readable?(record) unless record.is_a?(PlanSnapshot)
    return true if record.tombstoned? || public_snapshot_accessible?(record)

    plan_readable?(record.plan)
  end

  # @record is the underlying plan
  def create?
    record.administerable_by?(user&.id)
  end

  def tombstone?
    return false unless user&.can_super_admin?
    return true unless record.is_a?(PlanSnapshot)

    record.publicly_visible? && !record.tombstoned?
  end

  private

  def plan_readable?(plan)
    user.present? && plan.readable_by?(user.id)
  end

  def public_snapshot_accessible?(snapshot)
    snapshot.publicly_visible? && snapshot.identifier.present?
  end
end
