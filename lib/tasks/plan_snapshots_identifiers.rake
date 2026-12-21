# frozen_string_literal: true

module PlanSnapshots
  # Repairs immutable snapshot identifiers only when their existing fixity check passes.
  module HttpIdentifierRepair
    module_function

    def http_url_identifier?(snapshot)
      identifier = snapshot.dmp_id
      value = identifier.identifier
      identifier.type == 'url' && value.is_a?(String) && value.start_with?('http://')
    end

    def repair_snapshot(snapshot_id, dry_run:)
      PlanSnapshot.transaction do
        # Re-read and recheck under a lock: the initial scan was unlocked and
        # its snapshot's dmp_id reader is memoized.
        snapshot = PlanSnapshot.lock.find(snapshot_id)
        next :skipped unless http_url_identifier?(snapshot)
        next :failed unless snapshot.fixity_check_passed?

        update_identifier!(snapshot) unless dry_run
        :updated
      end
    end

    def update_identifier!(snapshot)
      json = snapshot.rda_json.deep_dup
      json['dmp']['dmp_id']['identifier'].sub!(/\Ahttp:/, 'https:')
      # Bypass snapshot immutability validation for this repair, updating the
      # checksum with the content and scheduling a fresh fixity check.
      saved = snapshot.update_columns(
        rda_json: json,
        checksum: PlanSnapshotChecksum.calculate(json, snapshot.extension_json),
        fixity_checked_at: nil
      )
      raise "Could not update snapshot #{snapshot.id}" unless saved
    end
  end
end

namespace :plan_snapshots do
  # Preview: DRY_RUN=1 bundle exec rake plan_snapshots:repair_http_identifiers
  # Apply:   bundle exec rake plan_snapshots:repair_http_identifiers
  # All HTTP DMP identifiers of type 'url' are updated, regardless of host or path;
  # other types and HTTPS URLs are untouched.
  # This changes immutable snapshot content and recalculates checksums.\
  # Snapshots that already fail their fixity check are skipped and reported for investigation.
  desc 'Repair HTTP URL identifiers in snapshots'
  task repair_http_identifiers: :environment do
    dry_run = ENV['DRY_RUN'] == '1'
    updated = 0
    failed_ids = []
    PlanSnapshot.find_each do |snapshot|
      next unless PlanSnapshots::HttpIdentifierRepair.http_url_identifier?(snapshot)

      case PlanSnapshots::HttpIdentifierRepair.repair_snapshot(snapshot.id, dry_run: dry_run)
      when :updated
        updated += 1
      when :failed
        failed_ids << snapshot.id
      end
    end

    puts "#{dry_run ? 'Would update' : 'Updated'} #{updated} snapshot(s)."
    raise "Skipped snapshots with failed fixity checks: #{failed_ids.join(', ')}" if failed_ids.any?
  end
end
