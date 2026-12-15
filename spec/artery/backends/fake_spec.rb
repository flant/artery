# frozen_string_literal: true

require 'open3'
require 'rspec/core/sandbox'

describe Artery::Backends::Fake do
  subject(:backend) { described_class.new(config) }

  let(:config) { {} }

  # The examples use the permissions file of the dummy application and enable the strict mode themselves.
  around do |example|
    saved = %w[ARTERY_STRICT_PERMISSIONS ARTERY_PERMISSIONS_FILE].to_h { |name| [name, ENV.delete(name)] }
    example.run
  ensure
    saved.each { |name, value| ENV[name] = value if value }
  end

  before do
    allow(Artery).to receive(:backend) { backend }
  end

  context 'without a prepared reply' do
    subject { make_request('bush.permission.effective_permissions') }

    it { is_expected.to eq({}) }
  end

  context 'with a prepared reply' do
    subject { make_request('bush.permission.effective_permissions') }

    before do
      backend.reply('bush.permission.effective_permissions', permissions: %w[read])
    end

    it { is_expected.to eq('permissions' => %w[read]) }
  end

  context 'with a reply prepared for a route given by its parts' do
    subject { make_request('bush.permission.effective_permissions') }

    before do
      backend.reply({ service: :bush, model: :permission, action: :effective_permissions }, permissions: %w[read])
    end

    it { is_expected.to eq('permissions' => %w[read]) }
  end

  context 'with an empty prepared reply' do
    subject { make_request('bush.permission.effective_permissions') }

    before do
      backend.reply('bush.permission.effective_permissions', nil)
    end

    it { is_expected.to eq({}) }
  end

  context 'with a prepared timeout' do
    before do
      backend.time_out('bush.permission.effective_permissions')
    end

    it 'times the request out' do
      expect { make_request('bush.permission.effective_permissions') }.to raise_error(Artery::TimeoutError)
    end
  end

  context 'when the replies are cleared' do
    subject { make_request('bush.permission.effective_permissions') }

    before do
      backend.reply('bush.permission.effective_permissions', permissions: %w[read])
      backend.clear_replies
    end

    it { is_expected.to eq({}) }
  end

  context 'when the service publishes to a subject without permission' do
    it 'does not check it' do
      expect { Artery.publish('the_new_run.issues.new', {}) }.not_to raise_error
    end
  end

  context 'with strict permissions', :artery_denials do
    let(:config) { { strict_permissions: true } }

    context 'when it requests a route it has not declared' do
      before do
        backend.reply('bush.permission.effective_permissions', permissions: %w[read])
      end

      it 'fails before the prepared reply is returned' do
        expect { make_request('bush.permission.effective_permissions') }.to raise_error(
          Artery::PermissionDenied,
          'test has no permission to publish to bush.permission.effective_permissions: declare the routes it ' \
          'requests or publishes directly with Artery.add_outgoing_routes, then rake artery:permissions:dump'
        )
      end
    end

    context 'when it requests a route of the permissions file' do
      subject { make_request('test.sources.get_all') }

      before do
        backend.reply('test.sources.get_all', sources: [])
      end

      it { is_expected.to eq('sources' => []) }
    end

    context 'when the test allows the route' do
      subject { make_request('bush.permission.effective_permissions') }

      before do
        allow_artery('bush.permission.*')
        backend.reply('bush.permission.effective_permissions', permissions: %w[read])
      end

      it { is_expected.to eq('permissions' => %w[read]) }
    end

    context 'when the test allows every call' do
      before do
        allow_artery(:all)
      end

      it 'publishes and subscribes anywhere' do
        expect { [Artery.publish('the_new_run.issues.new', {}), backend.subscribe('bush.users.*')] }.not_to raise_error
      end
    end

    context 'when the allowed routes are cleared' do
      before do
        allow_artery(:all)
        backend.clear_allowed
      end

      it 'checks the calls again' do
        expect { Artery.publish('the_new_run.issues.new', {}) }.to raise_error(Artery::PermissionDenied)
      end
    end

    context 'when the test allows a route the service subscribes to' do
      before do
        allow_artery('bush.users.*')
      end

      it 'still checks the subscription' do
        expect { backend.subscribe('bush.users.*') }.to raise_error(Artery::PermissionDenied, /subscribe/)
      end
    end

    # An example run in a sandbox allows every call, publishes, and then replaces `Artery.backend`.
    context 'when an example that allowed every call ends' do
      let(:example_passed) do
        allowed = backend
        replacement = described_class.new
        RSpec::Mocks.with_temporary_scope do
          RSpec::Core::Sandbox.sandboxed do |config|
            Artery::RSpecHelpers.configure(config)
            RSpec.describe('an example') do
              before do
                allow(Artery).to receive(:backend).and_return(allowed)
                allow_artery(:all)
              end

              after do
                allow(Artery).to receive(:backend).and_return(replacement)
              end

              it('publishes anywhere') do
                expect { Artery.publish('the_new_run.issues.new', {}) }.not_to raise_error # rubocop:disable RSpec/ExpectInLet -- in the sandboxed example
              end
            end.run
          end
        end
      end

      it 'checks the calls of its backend again', :aggregate_failures do
        expect(example_passed).to be(true)
        expect { backend.publish('the_new_run.issues.new') }.to raise_error(Artery::PermissionDenied)
      end
    end

    context 'when a subclass denies a call' do
      subject(:backend) { Class.new(described_class).new(config) }

      before do
        described_class.take_denials
      end

      it 'records the denial for the hook of artery/rspec', :aggregate_failures do
        expect { Artery.publish('the_new_run.issues.new', {}) }.to raise_error(Artery::PermissionDenied)
        expect(described_class.take_denials).to contain_exactly(a_string_including('the_new_run.issues.new'))
      end
    end

    context 'when it publishes to a route it has not declared' do
      it 'fails' do
        expect { Artery.publish('the_new_run.issues.new', {}) }.to raise_error(Artery::PermissionDenied, /publish/)
      end
    end

    context 'when it answers a request' do
      it 'publishes to the inbox of the requester' do
        expect { Artery.publish('_INBOX.bush.abc.1', {}) }.not_to raise_error
      end
    end

    context 'when it subscribes to a route of a model subscription' do
      it 'subscribes' do
        expect { backend.subscribe('test.source.*') }.not_to raise_error
      end
    end

    context 'when it subscribes to a new route of its own service' do
      it 'subscribes' do
        expect { backend.subscribe('test.teams.archive') }.not_to raise_error
      end
    end

    context 'when it subscribes to a route of another service of no subscription' do
      it 'fails with a hint' do
        expect { backend.subscribe('bush.users.*') }.to raise_error(Artery::PermissionDenied, /artery_watch_model/)
      end
    end

    context 'when the permissions are being generated' do
      before do
        allow(Artery::Permissions).to receive(:load_application)
      end

      it 'checks nothing' do
        expect { Artery::Permissions.generate { backend.publish('the_new_run.issues.new') } }.not_to raise_error
      end
    end

    context 'when the permissions have been generated' do
      before do
        allow(Artery::Permissions).to receive(:load_application)
        Artery::Permissions.generate { backend }
      end

      it 'checks the calls again' do
        expect { backend.publish('the_new_run.issues.new') }.to raise_error(Artery::PermissionDenied)
      end
    end

    context 'when it checks a call' do
      before do
        allow(Artery::Permissions).to receive(:load_application)
        backend.publish('test.healthz.check')
      end

      it 'does not load the application' do
        expect(Artery::Permissions).not_to have_received(:load_application)
      end
    end

    context 'with a permissions file without rules' do
      let(:file) { Tempfile.create(%w[permissions .json]).path }

      before do
        File.write(file, '{}')
        allow(Artery::Permissions).to receive(:file).and_return(Pathname(file))
      end

      after do
        File.delete(file)
      end

      it 'fails when the backend is set up' do
        expect { backend }.to raise_error(Artery::Error, /no service with publish and subscribe lists/)
      end
    end

    context 'with a permissions file listing something else than routes' do
      let(:file) { Tempfile.create(%w[permissions .json]).path }

      before do
        File.write(file, '{"service": "test", "publish": [true], "subscribe": []}')
        allow(Artery::Permissions).to receive(:file).and_return(Pathname(file))
      end

      after do
        File.delete(file)
      end

      it 'fails when the backend is set up' do
        expect { backend }.to raise_error(Artery::Error, /lists of routes/)
      end
    end

    context 'without the permissions file' do
      before do
        allow(Artery::Permissions).to receive(:file).and_return(Rails.root.join('config/missing.json'))
      end

      it 'fails when the backend is set up' do
        expect { backend }.to raise_error(Artery::Error, /missing.json, written by rake artery:permissions:dump/)
      end
    end
  end

  # A separate process with its own environment.
  context 'with ARTERY_STRICT_PERMISSIONS=1 and the strict mode turned off in the configuration' do
    subject do
      Open3.capture2({ 'RAILS_ENV' => 'test', 'ARTERY_STRICT_PERMISSIONS' => '1', 'ARTERY_PERMISSIONS_FILE' => nil },
                     RbConfig.ruby, '-e', script,
                     chdir: Rails.root.to_s)
    end

    let(:script) do
      <<~RUBY
        require './config/environment'
        Artery.backend_config[:strict_permissions] = false
        Artery.use_backend :fake
        Artery.backend.subscribe('test.source.*')
        begin
          Artery.backend.publish('the_new_run.issues.new')
        rescue Artery::PermissionDenied
          print 'publish denied'
        end
      RUBY
    end

    it { is_expected.to match(['publish denied', be_success]) }
  end
end
