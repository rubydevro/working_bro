# frozen_string_literal: true

require "rails/generators"
require "rails/generators/active_record"

module WorkingBro
  module Generators
    class InstallGenerator < Rails::Generators::Base
      include Rails::Generators::Migration

      source_root File.expand_path("templates", __dir__)

      def create_outbox_migration
        migration_template(
          "create_working_bro_outbox_entries.rb.tt",
          "db/migrate/create_working_bro_outbox_entries.rb"
        )
      end

      def self.next_migration_number(dirname)
        ActiveRecord::Generators::Base.next_migration_number(dirname)
      end
    end
  end
end
