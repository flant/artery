# frozen_string_literal: true

require 'open3'

# Separate processes, so the models are loaded only by the eager loading of the tasks themselves.
describe 'artery:permissions file tasks', type: :task do
  let(:env) do
    { 'RAILS_ENV' => 'test', 'ARTERY_INBOX_PREFIX' => nil, 'ARTERY_CHECK_ESSENTIAL_SERVICES' => nil,
      'ARTERY_PERMISSIONS_FILE' => file }
  end
  let(:committed) { Rails.root.join(Artery::Permissions::FILE).read }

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
        File.write(file, committed.sub('"test.source.*"', '"test.old.*"'))
      end

      after do
        File.delete(file)
      end

      it { is_expected.to match(['', report, have_attributes(success?: false)]) }
    end

    context 'with a route written twice' do
      let(:file) { Tempfile.create(%w[permissions .json]).path }
      let(:report) { a_string_including('out of date', 'line ') }

      before do
        File.write(file, committed.sub('"test.source.*",', '"test.source.*", "test.source.*",'))
      end

      after do
        File.delete(file)
      end

      it { is_expected.to match(['', report, have_attributes(success?: false)]) }
    end
  end

  describe 'artery:permissions:dump' do
    subject { File.read(file) }

    let(:file) { Dir::Tmpname.create(%w[permissions .json]) { nil } }

    after do
      File.delete(file)
    end

    context 'with the default backend' do
      before do
        Open3.capture3(env, RbConfig.ruby, '-S', 'rake', 'artery:permissions:dump', chdir: Rails.root.to_s)
      end

      it { is_expected.to eq(committed) }
    end

    # The application selects the fake backend and publishes while it boots, before the task itself runs.
    context 'with the strict fake backend called while the application boots' do
      before do
        Open3.capture3(env.merge('ARTERY_STRICT_PERMISSIONS' => '1'), RbConfig.ruby, '-S', 'rake',
                       '-r', File.expand_path('../../fixtures/boot_call.rb', __dir__), 'artery:permissions:dump',
                       chdir: Rails.root.to_s)
      end

      it { is_expected.to eq(committed) }
    end

    # The strict fake backend would read the file the task is about to write, also from a load hook.
    context 'with the strict fake backend selected' do
      let(:script) do
        <<~RUBY
          require './config/environment'
          ActiveSupport.on_load(:before_eager_load) { Artery.publish('test.source.create', {}) }
          Artery.use_backend :fake
          Rails.application.load_tasks
          Rake::Task['artery:permissions:dump'].invoke
          begin
            Artery.publish('the_new_run.issues.new', {})
          rescue Artery::PermissionDenied
            print 'checked again after the task'
          end
        RUBY
      end
      let!(:output) do
        Open3.capture3(env.merge('ARTERY_STRICT_PERMISSIONS' => '1'), RbConfig.ruby, '-e', script,
                       chdir: Rails.root.to_s).first
      end

      it 'writes the file and checks the calls after the task', :aggregate_failures do
        expect(File.read(file)).to eq(committed)
        expect(output).to eq('checked again after the task')
      end
    end
  end
end
