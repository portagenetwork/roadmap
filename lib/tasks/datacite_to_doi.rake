# frozen_string_literal: true

namespace :doi do
  desc 'Migrate Identifier records from the datacite IdentifierScheme to doi and remove datacite'
  task migrate_from_datacite: :environment do
    doi_scheme = IdentifierScheme.find_by!(name: 'doi')

    datacite_scheme = IdentifierScheme.find_by(name: 'datacite')
    if datacite_scheme.nil?
      puts "No 'datacite' IdentifierScheme found. Nothing to migrate (DOI scheme ID: #{doi_scheme.id})."
      next
    end

    if datacite_scheme.id == doi_scheme.id
      puts "'datacite' and 'doi' resolve to the same IdentifierScheme (ID: #{doi_scheme.id}). Skipping."
      next
    end

    moved_count = 0
    conflict_count = 0

    ActiveRecord::Base.transaction do
      Identifier.where(identifier_scheme_id: datacite_scheme.id).find_each do |identifier|
        duplicate = Identifier.find_by(
          identifiable_type: identifier.identifiable_type,
          identifiable_id: identifier.identifiable_id,
          identifier_scheme_id: doi_scheme.id
        )

        if duplicate
          conflict_count += 1
          warn "Conflict for #{identifier.identifiable_type}##{identifier.identifiable_id}: " \
               "already has DOI Identifier ##{duplicate.id} (#{duplicate.value}); " \
               "keeping existing and removing datacite Identifier ##{identifier.id} (#{identifier.value})."
          identifier.destroy!
        else
          identifier.update!(identifier_scheme_id: doi_scheme.id)
          moved_count += 1
        end
      end

      remaining = Identifier.where(identifier_scheme_id: datacite_scheme.id).count
      if remaining.zero?
        datacite_scheme.destroy!
        puts "Removed 'datacite' IdentifierScheme (ID: #{datacite_scheme.id})."
      else
        warn "Skipped destroying 'datacite' IdentifierScheme: #{remaining} identifiers still reference it."
      end
    end

    puts "Migration complete -> moved: #{moved_count}, conflicts resolved: #{conflict_count}, " \
         "target DOI scheme ID: #{doi_scheme.id}."
  end
end
