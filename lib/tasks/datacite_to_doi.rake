# frozen_string_literal: true

namespace :doi do
  desc 'Rename the DataCite IdentifierScheme to DOI'
  task migrate_from_datacite: :environment do
    scheme = IdentifierScheme.find_by!(name: 'datacite')

    scheme.update!(
      name: 'doi',
      description: 'DOI service'
    )

    puts "DOI IdentifierScheme updated (ID: #{scheme.id})"
  end
end
