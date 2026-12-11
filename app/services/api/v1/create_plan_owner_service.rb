# frozen_string_literal: true

module Api
  module V1
    # Resolves and attaches the owner when creating a plan through API v1.
    class CreatePlanOwnerService
      def initialize(caller:)
        @caller = caller
      end

      def determine_owner(plan:)
        contact = plan.contributors.find(&:data_curation?)
        # Use the contact if it was sent in and has an affiliation defined
        return contact if contact.present? && contact.org.present?

        # If the contact has no affiliation defined, see if they are already a User
        user = lookup_user(contributor: contact)
        return user if user.present?

        # Otherwise just return the client
        @caller
      end

      def attach_owner(plan:, owner:)
        owner = invite_contributor(contributor: owner) if owner.is_a?(Contributor)
        plan.add_user!(owner.id, :creator)
      end

      private

      def lookup_user(contributor:)
        return nil unless contributor.present?

        identifiers = contributor.identifiers.map do |id|
          { name: id.identifier_scheme&.name, value: id.value }
        end
        user = User.from_identifiers(array: identifiers) if identifiers.any?
        user = User.find_by(email: contributor.email) unless user.present?
        user
      end

      def invite_contributor(contributor:)
        return nil unless contributor.present?

        # Invite the contributor and attach any known identifiers
        user = invite_user(contributor: contributor)
        contributor.identifiers.each do |id|
          user.identifiers << Identifier.new(
            identifier_scheme: id.identifier_scheme, value: id.value
          )
        end
        user
      end

      def invite_user(contributor:)
        names = contributor.name&.split || ['']
        firstname = names.length > 1 ? names.first : nil
        surname = names.length > 1 ? names.last : names.first
        User.invite!({ email: contributor.email,
                       firstname: firstname,
                       surname: surname,
                       org: contributor.org }, @caller)
      end
    end
  end
end
