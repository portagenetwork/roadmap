# frozen_string_literal: true

# Represents a version/snapshot of a Plan, capturing its state and metadata at a specific point in time.
# == Schema Information
#
# Table name: plan_snapshots
#
#  id                :bigint(8)        not null, primary key
#  checksum          :string(32)       not null
#  extension_json    :jsonb            not null
#  fixity_checked_at :datetime
#  rda_json          :jsonb            not null
#  removal_reason    :integer
#  tombstoned_at     :datetime
#  version           :integer          not null
#  visibility        :integer          default(0), not null
#  created_at        :datetime         not null
#  updated_at        :datetime         not null
#  plan_id           :bigint(8)        not null
#
# Indexes
#
#  index_plan_snapshots_on_fixity_checked_at    (fixity_checked_at)
#  index_plan_snapshots_on_plan_id              (plan_id)
#  index_plan_snapshots_on_plan_id_and_version  (plan_id,version) UNIQUE
#
# Foreign Keys
#
#  fk_rails_...  (plan_id => plans.id)
#
class PlanSnapshot < ApplicationRecord
  FIXITY_CHECK_INTERVAL = 1.month
  MISSING_REQUIRED_JSON_FIELDS_MESSAGE = 'Required fields are missing from the generated JSON'
  IMMUTABLE_SNAPSHOT_FIELDS = %w[plan_id version visibility rda_json extension_json checksum].freeze
  VISIBILITY_MESSAGE = {
    publicly_visible: _('public'),
    privately_visible: _('private')
  }.freeze

  REMOVAL_REASON_MESSAGES = {
    'formal_retraction' => N_('Formal retraction'),
    'erroneous_registration' => N_('Erroneous registration'),
    'sensitive_data_issue' => N_('Sensitive data issue'),
    'copyright_or_licensing_issue' => N_('Copyright or licensing issue')
  }.freeze

  # ==============
  # = Attributes =
  # ==============

  enum :visibility, %i[privately_visible publicly_visible]
  enum :removal_reason, {
    formal_retraction: 0,
    erroneous_registration: 1,
    sensitive_data_issue: 2,
    copyright_or_licensing_issue: 3
  }, prefix: true

  # ================
  # = Associations =
  # ================

  belongs_to :plan
  has_one :identifier, as: :identifiable, dependent: :destroy

  # =============
  # = Callbacks =
  # =============

  before_destroy :prevent_deletion

  # ===============
  # = Validations =
  # ===============

  validates :visibility, inclusion: { in: visibilities.keys }
  validates :version, presence: true, numericality: { only_integer: true, greater_than: 0 }
  validates :rda_json, presence: true
  validates :extension_json, presence: true
  validates :checksum, presence: true, format: { with: /\A[a-f0-9]{32}\z/i, message: 'must be a valid MD5 hex string' }
  validates :plan_id, uniqueness: { scope: :version }
  validate :plan_ready_for_snapshot, on: :create
  validate :checksum_differs_from_last_snapshot, on: :create
  validate :rda_json_has_required_fields, on: :create, if: -> { plan&.snapshot_ready? }
  validate :extension_json_has_required_fields, on: :create, if: -> { plan&.snapshot_ready? }
  validate :snapshot_fields_immutable_after_create, on: :update
  validates :removal_reason,
            presence: { message: _('must be present when tombstoned.') },
            if: :tombstoned?

  # ==========
  # = Scopes =
  # ==========

  scope :due_for_fixity_check, lambda {
                                 where(fixity_checked_at: nil)
                                   .or(where('fixity_checked_at < ?', FIXITY_CHECK_INTERVAL.ago))
                               }

  scope :for_plan, lambda { |plan|
    where(plan: plan).order(version: :desc)
  }

  # =================
  # = Class Methods =
  # =================

  # Create a new snapshot from the given plan.
  def self.create_from_plan(plan:, visibility:)
    rda_json = Api::V2::Serialization::PlanSnapshots::RdaSerializer.call(plan: plan)
    extension_json = Api::V2::Serialization::PlanSnapshots::ExtensionSerializer.call(plan: plan)

    plan.with_lock do
      create(
        plan: plan,
        visibility: visibility,
        version: next_version_for_plan(plan),
        rda_json: rda_json,
        extension_json: extension_json,
        checksum: PlanSnapshotChecksum.calculate(rda_json, extension_json)
      )
    end
  end

  def self.next_version_for_plan(plan)
    (where(plan_id: plan.id).maximum(:version) || 0) + 1
  end

  private_class_method :next_version_for_plan

  # ===========================
  # = Public Instance Methods =
  # ===========================

  def doi
    identifier&.value
  end

  def tombstoned?
    tombstoned_at.present?
  end

  def removal_reason_message
    return nil if removal_reason.blank?

    _(REMOVAL_REASON_MESSAGES[removal_reason])
  end

  def recalculated_checksum
    PlanSnapshotChecksum.calculate(rda_json, extension_json)
  end

  def fixity_check_passed?
    return false if checksum.blank?

    # Compare recalculated and stored digest values for snapshot integrity.
    ActiveSupport::SecurityUtils.secure_compare(recalculated_checksum, checksum)
  rescue JSON::ParserError, TypeError
    false
  end

  # Returns true if a fixity check has never been performed,
  # or if the previous check is older than the configured interval.
  def fixity_check_due?
    fixity_checked_at.nil? || fixity_checked_at.before?(FIXITY_CHECK_INTERVAL.ago)
  end

  # Human-readable label for user display
  def visibility_label
    VISIBILITY_MESSAGE[visibility.to_sym]
  end

  # Use version in nested snapshot routes: /plans/:plan_id/versions/:version
  def to_param
    version.to_s
  end

  delegate :contact, :contributors, :description, :dmp_id, :project, :title,
           to: :rda_json_reader

  delegate :template,
           to: :extension_json_reader

  private

  def plan_ready_for_snapshot
    return if plan&.snapshot_ready?

    errors.add(:plan, _('is not ready for snapshot creation'))
  end

  def checksum_differs_from_last_snapshot
    return unless checksum.present?

    last_snapshot = self.class.for_plan(plan).first
    return unless last_snapshot.present? && last_snapshot.checksum == checksum

    # Allow publishing a public version if the previous version was private even if unchanged
    return if last_snapshot.privately_visible? && publicly_visible?

    errors.add(:base, _('A new version cannot be published because the plan has not changed since the last version'))
  end

  def rda_json_has_required_fields
    return if PlanSnapshots::RdaJsonValidator.new(rda_json).valid?

    errors.add(:rda_json, _(MISSING_REQUIRED_JSON_FIELDS_MESSAGE))
  end

  def extension_json_has_required_fields
    return if PlanSnapshots::ExtensionJsonValidator.new(extension_json).valid?

    errors.add(:extension_json, _(MISSING_REQUIRED_JSON_FIELDS_MESSAGE))
  end

  def snapshot_fields_immutable_after_create
    changed_immutable_fields = changed & IMMUTABLE_SNAPSHOT_FIELDS
    return if changed_immutable_fields.empty?

    errors.add(:base, _('Snapshot content cannot be modified after creation'))
  end

  def prevent_deletion
    errors.add(:base, _('Snapshots cannot be deleted once created'))
    throw :abort
  end

  def rda_json_reader
    @rda_json_reader ||= PlanSnapshots::RdaJson.new(rda_json: rda_json)
  end

  def extension_json_reader
    @extension_json_reader ||= PlanSnapshots::ExtensionJson.new(extension_json: extension_json)
  end
end
