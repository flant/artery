# frozen_string_literal: true

require 'open3'

describe Artery::Backends::Fake do
  subject(:backend) { described_class.new(config) }

  let(:config) { {} }

  around do |example|
    strict = ENV.delete('ARTERY_STRICT_PERMISSIONS')
    example.run
  ensure
    ENV['ARTERY_STRICT_PERMISSIONS'] = strict if strict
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

  context 'with strict permissions' do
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

    context 'when it subscribes to a route of no subscription' do
      it 'fails with a hint' do
        expect { backend.subscribe('bush.users.*') }.to raise_error(Artery::PermissionDenied, /artery_watch_model/)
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
      Open3.capture2({ 'RAILS_ENV' => 'test', 'ARTERY_STRICT_PERMISSIONS' => '1' }, RbConfig.ruby, '-e', script,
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
