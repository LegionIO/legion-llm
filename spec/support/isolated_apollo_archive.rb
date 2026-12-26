# frozen_string_literal: true

require 'legion/apollo'
require 'legion/data/local'
require 'sequel/extensions/migration'

RSpec.shared_context 'isolated Apollo archive' do
  let(:db) { Sequel.sqlite }
  let(:archive_rows) { Legion::Data::Model::Local::Apollo::Knowledge.on(database: db) }

  before do
    Legion::Settings.register_library(:apollo, Legion::Apollo::Settings.default)
    allow(Legion::Data::Local).to receive(:connection).and_return(db)
    allow(Legion::Apollo::Local).to receive(:started?).and_return(true)
    allow(Legion::Apollo::Local).to receive(:generate_embedding).and_return([nil, nil])
    Sequel::Migrator.run(db, Legion::Apollo::Local::MIGRATION_PATH, table: :schema_migrations_apollo_local)
    require 'legion/apollo/local/models'
  end

  after { db.disconnect }
end
