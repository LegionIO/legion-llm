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
    allow(Legion::Data::Local).to receive(:connected?).and_return(true)
    allow(Legion::Data::Local).to receive(:register_migrations) do |name:, path:|
      Sequel::Migrator.run(db, path, table: :"schema_migrations_#{name}")
    end
    allow(Legion::Apollo::Local).to receive(:generate_embedding).and_return([nil, nil])
    # Recent Apollo versions bind their query model to the connection captured at start.
    Legion::Apollo::Local.start
    expect(Legion::Apollo::Local).to be_started
  end

  after do
    Legion::Apollo::Local.shutdown
    db.disconnect
  end
end
