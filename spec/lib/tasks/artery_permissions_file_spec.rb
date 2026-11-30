# frozen_string_literal: true

require 'open3'

# Separate processes, so the models are loaded only by the eager loading of the tasks themselves.
describe 'artery:permissions file tasks', type: :task do
  let(:env) { { 'RAILS_ENV' => 'test', 'ARTERY_INBOX_PREFIX' => nil, 'ARTERY_PERMISSIONS_FILE' => file } }

  describe 'artery:permissions:check' do
    subject { Open3.capture3(env, RbConfig.ruby, '-S', 'rake', 'artery:permissions:check', chdir: Rails.root.to_s) }

    context 'with the permissions file of the application' do
      let(:file) { nil }

      it { is_expected.to match(['', anything, be_success]) }
    end

    context 'with an outdated permissions file' do
      let(:file) { Tempfile.create(%w[permissions .json]).path }
      let(:report) { a_string_including('out of date', '+ publish test.source.*') }

      before do
        File.write(file, Rails.root.join(Artery::Permissions::FILE).read.sub('"test.source.*"', '"test.old.*"'))
      end

      after do
        File.delete(file)
      end

      it { is_expected.to match(['', report, have_attributes(success?: false)]) }
    end
  end

  describe 'artery:permissions:dump' do
    subject { File.read(file) }

    let(:file) { Tempfile.create(%w[permissions .json]).path }

    before do
      Open3.capture3(env, RbConfig.ruby, '-S', 'rake', 'artery:permissions:dump', chdir: Rails.root.to_s)
    end

    after do
      File.delete(file)
    end

    it { is_expected.to eq(Rails.root.join(Artery::Permissions::FILE).read) }
  end
end
