# frozen_string_literal: true

# View helpers for rendering PlanSnapshot metadata on landing and tombstone pages
module PlanSnapshotsHelper
  def snapshot_display_title(snapshot)
    snapshot.title.presence
  end

  def snapshot_contributor_names(snapshot)
    names = snapshot.contributors.filter_map { |contributor| contributor.name.presence }
    names.present? ? names.join(', ') : _('Not specified')
  end

  def snapshot_organization_names(snapshot, plan)
    org_names = snapshot.contributors.filter_map do |contributor|
      contributor.affiliation&.name.presence
    end

    names = ([plan&.org&.name.presence] + org_names).compact.uniq
    names.present? ? names.join(', ') : _('Not specified')
  end
end
