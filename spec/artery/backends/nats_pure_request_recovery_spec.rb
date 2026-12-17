# frozen_string_literal: true

require 'timeout'

describe Artery::Backends::NATSPure do
  subject(:backend) { described_class.new(reconnect_timeout: 2) }

  let(:connection) { backend.client }
  let(:replacement) { NATS::Client.new }
  let(:attempts) { Queue.new }
  let(:resume) { Queue.new }

  before do
    # Exercise a real close without bringing down the server shared by the suite.
    allow(connection).to receive_messages(last_error: NATS::IO::NoServersError.new, server_pool: [])
    allow(replacement).to receive(:connected?) { !replacement.closed? }
    allow(replacement).to receive(:request).and_return(NATS::Msg.new(data: 'reply'))
    allow(NATS).to receive(:connect) do
      attempts << Thread.current
      raise NATS::IO::AuthError, 'secret' unless resume.pop == :connected

      replacement
    end
  end

  after do
    resume.close
    backend.stop
    attempts.pop.join until attempts.empty?
  end

  def request
    backend.request('test.get', '{}', timeout: 0.5) { |data| data }
  end

  def expect_unavailable
    expect { request }.to raise_error(NATS::IO::ConnectionClosedError)
  end

  def finish_attempt(result = :connected)
    resume << result
    Timeout.timeout(2) { attempts.pop.value }
  end

  it 'propagates an initial connection error and does not open a connection on stop' do
    fresh = described_class.new
    allow(NATS).to receive(:connect).and_raise(NATS::IO::AuthError)
    expect { fresh.request('test.get', '{}') }.to raise_error(NATS::IO::AuthError)
    fresh.stop
    expect { fresh.request('test.get', '{}') }.to raise_error(NATS::IO::ConnectionClosedError)
    expect(NATS).to have_received(:connect).once
  end

  it 'recovers on publish alone without replaying the failed message', :aggregate_failures do
    allow(replacement).to receive(:publish)
    connection.close

    expect { backend.publish('test.events', 'lost') }.to raise_error(NATS::IO::ConnectionClosedError)
    finish_attempt
    backend.publish('test.events', 'next')

    expect(replacement).to have_received(:publish).once.with('test.events', 'next')
  end

  it 'starts one background connection and sends only the next request' do
    connection.close
    Timeout.timeout(2) do
      Array.new(8) { Thread.new { expect_unavailable } }.each(&:value)
      finish_attempt
    end

    expect(request).to eq('reply')
    expect(replacement).to have_received(:request).once.with('test.get', '{}', timeout: 0.5)
    expect(NATS).to have_received(:connect).once
  end

  it 'keeps an outstanding request on the old connection until its timeout' do
    pending = Queue.new
    # Let nats-pure create its real reply inbox and wait for a response that never arrives.
    allow(connection).to receive(:publish) { pending << true }

    Timeout.timeout(2) do
      waiting = Thread.new { request }
      pending.pop
      connection.close
      expect_unavailable
      finish_attempt
      expect(waiting.value).to be_a(Artery::TimeoutError)
    end
    expect(replacement).not_to have_received(:request)
  end

  it 'shares the replacement with an explicit connect during recovery' do
    connection.close
    expect_unavailable
    Timeout.timeout(2) do
      attempt = attempts.pop
      explicit = Thread.new { backend.connect }
      resume << :connected
      expect(explicit.value).to equal(replacement)
      attempt.value
    end
    expect(NATS).to have_received(:connect).once
  end

  it 'discards an initial connection that finishes after stop' do
    fresh = described_class.new
    Timeout.timeout(2) do
      opening = Thread.new { expect { fresh.client }.to raise_error(NATS::IO::ConnectionClosedError) }
      attempts.pop
      fresh.stop
      resume << :connected
      opening.value
    end
    expect(replacement).to be_closed
  end

  it 'delays the next attempt after a failed connection until another request arrives' do
    connection.close
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { now }
    expect_unavailable
    finish_attempt(:failed)
    now += 1
    expect_unavailable
    expect(NATS).to have_received(:connect).once

    now += 1
    expect_unavailable
    finish_attempt
    expect(request).to eq('reply')
  end

  it 'stops without waiting for the network and discards a late connection' do
    connection.close
    expect_unavailable
    Timeout.timeout(2) do
      attempt = attempts.pop
      backend.stop
      resume << :connected
      attempt.value
    end

    expect(replacement).to be_closed
    expect_unavailable
    expect(NATS).to have_received(:connect).once
  end

  it 'leaves native reconnects to NATS' do
    allow(connection).to receive(:connected?).and_return(false)
    allow(connection).to receive(:request).and_raise(NATS::IO::Timeout)
    expect(request).to be_a(Artery::TimeoutError)
    expect(NATS).not_to have_received(:connect)
  end

  it 'recovers when flushing queued messages overwrote the last error', :aggregate_failures do
    connection.close
    allow(connection).to receive(:last_error).and_return(Errno::EPIPE.new)

    expect_unavailable
    finish_attempt
    expect(request).to eq('reply')
  end

  it 'respects a manual close while the last server is being retried', :aggregate_failures do
    allow(connection).to receive(:last_error).and_return(nil)
    connection.close
    expect_unavailable
    expect(NATS).not_to have_received(:connect)
  end

  it 'respects a deliberate close' do
    allow(connection).to receive(:server_pool).and_call_original
    allow(connection).to receive(:last_error).and_call_original
    connection.close
    expect_unavailable
    expect(NATS).not_to have_received(:connect)
  end

  it 'respects disabled retries' do
    connection.options[:max_reconnect_attempts] = 0
    connection.close
    expect_unavailable
    expect(NATS).not_to have_received(:connect)
  end

  it 'leaves clients with application subscriptions alone' do
    backend.subscribe('test.events') { nil }
    connection.close
    expect_unavailable
    expect(NATS).not_to have_received(:connect)
  end

  it 'leaves workers and publishers started as services alone', :aggregate_failures do
    backend.start do
      connection.close
      expect_unavailable
      expect { backend.publish('test.events', '{}') }.to raise_error(NATS::IO::ConnectionClosedError)
      backend.stop
    end
    expect(NATS).not_to have_received(:connect)
  end
end
