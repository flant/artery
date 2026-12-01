# frozen_string_literal: true

describe 'artery-sync' do # rubocop:disable RSpec/DescribeClass
  subject(:execute) { load File.expand_path('../../exe/artery-sync', __dir__) }

  let(:result) { true }

  around do |example|
    env = ENV.to_h
    ENV['APP_PATH'] = Rails.root.join('config/application').to_s
    example.run
  ensure
    ENV.replace(env)
  end

  before do
    stub_const('ARGV', [' sources '])
    allow(Rails.application).to receive(:initialize!)
    allow(Rails.application).to receive(:eager_load!)
    allow(Artery::Sync).to receive(:run).and_return(result)
  end

  it 'synchronizes the given services and exits with status 0', :aggregate_failures do
    expect { execute }.to raise_error(SystemExit) { |error| expect(error.status).to eq(0) }
    expect(Artery::Sync).to have_received(:run).with(['sources'])
  end

  context 'when a synchronization fails' do
    let(:result) { false }

    it 'exits with status 1' do
      expect { execute }.to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
    end
  end
end
