# frozen_string_literal: true

require "rails/generators"
require "rails/generators/active_record"

module WorkingBro
  module Generators
    class OutboxUniquenessGenerator < Rails::Generators::Base
      include Rails::Generators::Migration

      source_root File.expand_path("templates", __dir__)

      def add_outbox_uniqueness
        migration_template(
          "add_working_bro_outbox_uniqueness.rb.tt",
          "db/migrate/add_working_bro_outbox_uniqueness.rb"
        )
      end

      def self.next_migration_number(dirname)
        ActiveRecord::Generators::Base.next_migration_number(dirname)
      end
    end
  end
end
