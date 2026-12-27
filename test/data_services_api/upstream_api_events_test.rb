# frozen_string_literal: true

require './test/minitest_helper'

# Records every event sent to it, like ActiveSupport::Notifications would
class UpstreamEventRecorder
  attr_reader :events

  def initialize
    @events = []
  end

  def instrument(name, payload = {})
    @events << [name, payload]
    yield if block_given?
  end

  def upstream_events
    events.select { |name, _| name.end_with?('.upstream_api') }
  end

  def upstream_event_names
    upstream_events.map(&:first)
  end

  def payload(name)
    payloads(name).first
  end

  def payloads(name)
    events.filter_map { |event_name, payload| payload if event_name == name }
  end
end

describe 'the upstream API events' do
  include WebMock::API

  let(:api_url) { 'http://stubbed-api.test' }
  let(:data_api) { "#{api_url}/landregistry/id/ukhpi" }
  let(:recorder) { UpstreamEventRecorder.new }
  let(:config) { {} }
  let(:service) { DataServicesApi::Service.new(url: api_url, instrumenter: recorder, **config) }

  def get
    service.api_get_json(data_api, { '_limit' => 1 })
  end

  def stub_api(**response)
    stub_request(:get, /\A#{Regexp.escape(data_api)}/).to_return(**response)
  end

  after { WebMock.reset! }

  describe 'a call that succeeds' do
    before { stub_api(status: 200, body: { items: [{ '@id' => 'x' }] }.to_json) }

    it 'sends a request event, then a response event' do
      get

      _(recorder.upstream_event_names).must_equal %w[request.upstream_api response.upstream_api]
    end

    it 'names the upstream, method and path, and keeps the query string for logs' do
      get

      %w[request.upstream_api response.upstream_api].each do |name|
        payload = recorder.payload(name)

        _(payload[:upstream]).must_equal 'data-api'
        _(payload[:method]).must_equal 'GET'
        _(payload[:path]).must_equal '/landregistry/id/ukhpi'
        _(payload[:query_string]).must_equal '_limit=1'
      end
    end

    it 'reports the status, and the duration as Float seconds' do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      get
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      payload = recorder.payload('response.upstream_api')

      _(payload[:status]).must_equal 200
      _(payload[:duration]).must_be_kind_of Float
      _(payload[:duration]).must_be :>=, 0
      _(payload[:duration]).must_be :<=, elapsed
    end

    it 'still sends the data_services_api events' do
      get

      _(recorder.events.map(&:first)).must_include 'requests.data_services_api'
      _(recorder.events.map(&:first)).must_include 'response.data_services_api'
    end

    it "adds this gem's row_count: the number of items returned" do
      get

      _(recorder.payload('response.upstream_api')[:row_count]).must_equal 1
    end

    describe 'with a configured upstream' do
      let(:config) { { upstream: 'ppd-data-api' } }

      it 'names that upstream' do
        get

        _(recorder.payload('response.upstream_api')[:upstream]).must_equal 'ppd-data-api'
      end
    end
  end

  describe 'an explain call, whose body has no items' do
    before { stub_api(status: 200, body: { meta: {}, sparql: 'SELECT ...' }.to_json) }

    it 'sends a nil row_count rather than claiming 0 rows' do
      service.api_get_explain_json(data_api, {})

      payload = recorder.payload('response.upstream_api')

      _(payload).must_include :row_count
      _(payload[:row_count]).must_be_nil
    end
  end

  # The API's 90 second query limit
  describe 'a call that gets an error status' do
    before { stub_api(status: 503, body: 'Internal server error') }

    it 'sends a service_exception event with the status' do
      _ { get }.must_raise DataServicesApi::ServiceException

      payload = recorder.payload('service_exception.upstream_api')

      _(recorder.upstream_event_names).must_equal %w[request.upstream_api service_exception.upstream_api]
      _(payload[:status]).must_equal 503
      _(payload[:exception]).must_be_kind_of DataServicesApi::ServiceException
      _(payload[:duration]).must_be_kind_of Float
      _(payload[:upstream]).must_equal 'data-api'
    end
  end

  # The API's 120 second query limit: a 200 with the body cut off
  describe 'a call whose body is cut off' do
    before { stub_api(status: 200, body: '{"items": [{"@id": "x"},') }

    it 'sends a service_exception event with the 200 status, so it reads as unusable' do
      _ { get }.must_raise DataServicesApi::ServiceException

      _(recorder.upstream_event_names).must_equal %w[request.upstream_api service_exception.upstream_api]
      _(recorder.payload('service_exception.upstream_api')[:status]).must_equal 200
    end
  end

  describe 'a call that keeps timing out' do
    let(:config) { { timeout_retry_options: { max: 2, interval: 0 } } }

    before { stub_request(:get, /\A#{Regexp.escape(data_api)}/).to_raise(Faraday::TimeoutError) }

    it 'sends a retry event before each retry, then one connection_failure' do
      _ { get }.must_raise Faraday::TimeoutError

      _(recorder.upstream_event_names).must_equal %w[
        request.upstream_api retry.upstream_api retry.upstream_api connection_failure.upstream_api
      ]
    end

    it 'numbers the retries, with the exception and the wait in seconds' do
      _ { get }.must_raise Faraday::TimeoutError

      retries = recorder.payloads('retry.upstream_api')

      _(retries.map { |payload| payload[:retry_count] }).must_equal [1, 2]
      retries.each do |payload|
        _(payload[:upstream]).must_equal 'data-api'
        _(payload[:method]).must_equal 'GET'
        _(payload[:path]).must_equal '/landregistry/id/ukhpi'
        _(payload[:exception]).must_be_kind_of Faraday::TimeoutError
        _(payload[:will_retry_in]).must_be_kind_of Numeric
      end
    end

    it 'reports the exception and duration on the connection_failure event, and no status' do
      _ { get }.must_raise Faraday::TimeoutError

      payload = recorder.payload('connection_failure.upstream_api')

      _(payload[:exception]).must_be_kind_of Faraday::TimeoutError
      _(payload[:duration]).must_be_kind_of Float
      _(payload).wont_include :status
    end
  end

  # Faraday::SSLError isn't a ConnectionFailed, but no response arrived either
  describe 'a call that fails the TLS handshake' do
    before do
      stub_request(:get, /\A#{Regexp.escape(data_api)}/)
        .to_raise(Faraday::SSLError.new(OpenSSL::SSL::SSLError.new('certificate verify failed')))
    end

    it 'sends a connection_failure event, not a service_exception' do
      _ { get }.must_raise DataServicesApi::ServiceException

      _(recorder.upstream_event_names).must_equal %w[request.upstream_api connection_failure.upstream_api]
    end

    it 'reports the Faraday::SSLError, and no status' do
      _ { get }.must_raise DataServicesApi::ServiceException

      payload = recorder.payload('connection_failure.upstream_api')

      _(payload[:exception]).must_be_kind_of Faraday::SSLError
      _(payload[:duration]).must_be_kind_of Float
      _(payload).wont_include :status
    end

    it 'still sends the data_services_api service_exception event' do
      _ { get }.must_raise DataServicesApi::ServiceException

      _(recorder.payloads('service_exception.data_services_api').size).must_equal 1
    end
  end

  describe 'the reason no response arrived' do
    # Include TLS in the retry policy here so we can check both events for it.
    let(:config) do
      {
        connection_failed_retry_options: {
          max: 1, interval: 0, exceptions: [Faraday::ConnectionFailed, Faraday::SSLError]
        },
        timeout_retry_options: { max: 1, interval: 0 }
      }
    end

    [
      [Net::ReadTimeout, Faraday::TimeoutError, 'timeout'],
      [Net::OpenTimeout, Faraday::ConnectionFailed, 'timeout'],
      [Errno::ECONNREFUSED, Faraday::ConnectionFailed, 'refused'],
      [SocketError, Faraday::ConnectionFailed, 'dns'],
      [Errno::ECONNRESET, Faraday::ConnectionFailed, 'reset'],
      [OpenSSL::SSL::SSLError, DataServicesApi::ServiceException, 'tls'],
      [Errno::EHOSTUNREACH, Faraday::ConnectionFailed, 'other']
    ].each do |failure, raised, reason|
      it "reports #{reason} on retry and connection failure for #{failure}" do
        stub_request(:get, /\A#{Regexp.escape(data_api)}/).to_raise(failure)

        _ { get }.must_raise raised

        _(recorder.payload('retry.upstream_api')[:reason]).must_equal reason
        _(recorder.payload('connection_failure.upstream_api')[:reason]).must_equal reason
      end
    end
  end

  describe 'with legacy_events: false' do
    let(:config) { { legacy_events: false, connection_failed_retry_options: { max: 1, interval: 0 } } }

    it 'sends only the shared events, retaining the row count' do
      stub_api(status: 200, body: { items: [{}] }.to_json)
      get

      _(recorder.events.map(&:first)).must_equal %w[request.upstream_api response.upstream_api]
      _(recorder.payload('response.upstream_api')[:row_count]).must_equal 1
    end

    it 'sends only the shared events on a service error' do
      stub_api(status: 503, body: 'Unavailable')

      _ { get }.must_raise DataServicesApi::ServiceException

      _(recorder.events.map(&:first)).must_equal %w[request.upstream_api service_exception.upstream_api]
    end

    it 'still sends shared retry and failure events' do
      stub_request(:get, /\A#{Regexp.escape(data_api)}/).to_raise(Errno::ECONNREFUSED)

      _ { get }.must_raise Faraday::ConnectionFailed

      _(recorder.events.map(&:first)).must_equal %w[request.upstream_api retry.upstream_api connection_failure.upstream_api]
      _(recorder.payload('retry.upstream_api')[:reason]).must_equal 'refused'
    end
  end

  describe 'without an instrumenter' do
    before { stub_api(status: 200, body: { items: [] }.to_json) }

    it 'sends nothing and still returns the response' do
      result = DataServicesApi::Service.new(url: api_url, instrumenter: nil).api_get_json(data_api, {})

      _(result['items']).must_equal []
    end
  end
end
