# frozen_string_literal: true

require 'faraday'

module DataServicesApi
  # Denotes the encapsulated DataServicesAPI service
  class Service # rubocop:disable Metrics/ClassLength
    attr_reader :instrumenter, :url

    DEFAULT_CONNECTION_FAILED_RETRY_OPTIONS = {
      max: 4,
      interval: 0.5,
      interval_randomness: 0.25,
      backoff_factor: 2,
      exceptions: [Faraday::ConnectionFailed]
    }.freeze

    DEFAULT_TIMEOUT_RETRY_OPTIONS = {
      max: 2,
      interval: 0.25,
      interval_randomness: 0.5,
      backoff_factor: 2,
      exceptions: [Faraday::TimeoutError]
    }.freeze

    DEFAULT_FARADAY_LOGGER_OPTIONS = {
      headers: false,
      bodies: false,
      errors: false,
      log_level: :debug
    }.freeze

    # Faraday applies this to opening the connection and to each read and write,
    # not to the whole response: it's the longest the API may go without sending
    # anything. The API sends nothing until a query has run, so in practice it
    # caps how long a query may take before the response starts. Per attempt,
    # and timeouts are retried (see DEFAULT_TIMEOUT_RETRY_OPTIONS), so a call
    # that keeps timing out takes about three times this long. Applications
    # should set connection_timeout above the time their slowest query takes to
    # start responding.
    DEFAULT_CONNECTION_TIMEOUT_SECONDS = 120

    # The API's short name in the upstream API events (see UpstreamApiEvents)
    DEFAULT_UPSTREAM = 'data-api'

    def initialize(config = {}) # rubocop:disable Metrics/MethodLength
      configure_instrumentation(config)
      @faraday_logger = config[:faraday_logger]
      @faraday_logger_options = DEFAULT_FARADAY_LOGGER_OPTIONS.merge(
        config[:faraday_logger_options] || {}
      )
      @url = config[:url]
      @connection_timeout = config[:connection_timeout] || DEFAULT_CONNECTION_TIMEOUT_SECONDS
      @connection_failed_retry_options = DEFAULT_CONNECTION_FAILED_RETRY_OPTIONS.merge(
        config[:connection_failed_retry_options] || {}
      )
      @timeout_retry_options = DEFAULT_TIMEOUT_RETRY_OPTIONS.merge(
        config[:timeout_retry_options] || {}
      )
    end

    def dataset(name)
      raise 'Dataset name is required' unless name

      data_api = "#{@url}/landregistry/id/#{name}"
      endpoint = {
        'data-api' => data_api,
        'dataset' => name,
        'structure-api' => "#{data_api}/structure"
      }
      Dataset.new(endpoint, self)
    end

    # Get parsed JSON from the given API. options are sent as query params, like
    # params. A body that isn't an object with an `items` array, which every
    # list and item endpoint returns, raises ServiceException, as for a body
    # that isn't JSON.
    def api_get_json(api, params, options = {})
      get_json(as_http_api(api), params, options, require_items: true)
    end

    # Get parsed JSON from the given explain API, which returns an object with
    # the generated `sparql` rather than `items`. A body that isn't a JSON object
    # or array still raises ServiceException.
    def api_get_explain_json(api, params, options = {})
      get_json(as_http_api(api), params, options, require_items: false)
    end

    private

    def configure_instrumentation(config)
      @instrumenter = config[:instrumenter] || (in_rails? && ActiveSupport::Notifications)
      @legacy_instrumenter = @instrumenter if config.fetch(:legacy_events, true)
      @upstream_api_events = UpstreamApiEvents.new(
        @instrumenter, config.fetch(:upstream, DEFAULT_UPSTREAM)
      )
    end

    # Get parsed JSON from the given URL
    def get_json(http_url, params, options, require_items:)
      get_from_api(http_url, 'application/json', params, options, require_items:).body
    end

    def get_from_api(http_url, accept_headers, params, options, require_items:)
      query_params = params.merge(options)

      perform_request(http_url, query_params, require_items:) do |conn|
        conn.get do |req|
          req.headers['X-Request-Id'] = Thread.current[:request_id] if Thread.current[:request_id]
          req.headers['Accept'] = accept_headers
          req.options.params_encoder = Faraday::FlatParamsEncoder
          req.params = query_params
        end
      end
    end

    # Perform an HTTP GET request against http_url, timing and instrumenting it
    # consistently regardless of whether it succeeds, times out, fails to connect,
    # or the remote API returns an error status or unparseable body. query_params
    # is only used to report the query string on connection/service failures (a
    # successful response reports its own resolved query string from the Faraday
    # response itself)
    def perform_request(http_url, query_params, require_items:) # rubocop:disable Metrics/MethodLength, Metrics/AbcSize
      call = upstream_call(http_url, query_params)
      instrument_request(http_url, query_params)
      @upstream_api_events.request(call)

      start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC, :microsecond)
      conn = create_http_connection(http_url)

      response = yield(conn)
      check_body(response, require_items)
      instrument_response(response, start_time)
      @upstream_api_events.response(
        call,
        status: response.status,
        duration: elapsed_seconds(start_time),
        row_count: row_count(response.body)
      )
      response
    rescue Faraday::TimeoutError, Faraday::ConnectionFailed => e
      instrument_connection_failure(http_url, query_params, e, start_time)
      @upstream_api_events.connection_failure(
        call, exception: e, duration: elapsed_seconds(start_time)
      )
      raise e
    rescue Faraday::Error => e
      service_exception = ServiceException.new(
        e.message, e.response_status, http_url, e.response_body
      )
      instrument_service_exception(http_url, query_params, service_exception, start_time)
      upstream_api_failure(call, e, service_exception, elapsed_seconds(start_time))
      raise service_exception
    end

    # A Faraday::SSLError means no response arrived, so in the upstream API events
    # it's a connection failure, though this gem still raises it as a ServiceException
    def upstream_api_failure(call, error, service_exception, duration)
      if error.is_a?(Faraday::SSLError)
        @upstream_api_events.connection_failure(call, exception: error, duration:)
      else
        @upstream_api_events.service_exception(call, exception: service_exception, duration:)
      end
    end

    # The method, path and query string of a call, for the upstream API events.
    # Every call this gem makes is a GET
    def upstream_call(http_url, query_params)
      {
        method: 'GET',
        path: URI.parse(http_url).path,
        query_string: query_params && URI.encode_www_form(query_params)
      }
    end

    def create_http_connection(http_url) # rubocop:disable Metrics/MethodLength
      Faraday.new(url: http_url) do |config|
        config.options.timeout = @connection_timeout
        config.use Faraday::Request::UrlEncoded
        config.use Faraday::FollowRedirects::Middleware

        # `requests.data_services_api`, emitted by Faraday's own instrumentation
        # middleware, is the one hook whose payload is NOT a plain Hash: it's the
        # raw Faraday::Env for the request (method, url, request_headers, etc, via
        # Faraday::Env's own accessors), unlike every other event below.
        if @legacy_instrumenter
          config.request :instrumentation, name: 'requests.data_services_api', instrumenter:
        end
        # Faraday::ResourceNotFound (404) is not transient and is deliberately not retried.
        # Inner middleware exhausts its own budget before the exception reaches the next layer,
        # so stack the more conservative timeout retry inside the more generous connection retry.
        config.request :retry, with_retry_instrumentation(@connection_failed_retry_options)
        config.request :retry, with_retry_instrumentation(@timeout_retry_options)

        # Parse every body as JSON whatever its content type, so that an HTML page
        # served with a 200 raises Faraday::ParsingError instead of reaching the
        # caller as a string. Keep the raw body so #check_body can report it.
        config.response :json, content_type: [], preserve_raw: true
        # ! Since responses are processed by the middleware stack in reverse order
        config.response :raise_error
        # ! Passing the logger in last ensures that errors are logged before the exception is raised.
        config.response :logger, @faraday_logger, @faraday_logger_options if @faraday_logger
      end
    end

    # Raise Faraday::ParsingError, which #perform_request wraps as a
    # ServiceException, for a parsed body that the caller can't use: anything
    # other than a JSON object or array (an empty body parses to nil), or, with
    # require_items, anything other than an object with an `items` array. The
    # messages are fixed strings, so they're safe to use as metric labels.
    def check_body(response, require_items)
      body = response.body
      problem = if !body.is_a?(Hash) && !body.is_a?(Array)
                  'Response body is not a JSON object or array'
                elsif require_items && !(body.is_a?(Hash) && body['items'].is_a?(Array))
                  'Response body has no items array'
                end
      return unless problem

      raw = { status: response.status, headers: response.headers, body: response.env[:raw_body] }
      raise Faraday::ParsingError.new(problem, raw)
    end

    # Add a retry_block to the given faraday-retry options that fires the
    # retry notifications before each retry attempt, preserving any
    # retry_block the caller already configured
    def with_retry_instrumentation(options)
      return options unless instrumenter

      original_retry_block = options[:retry_block]

      options.merge(
        retry_block: lambda do |env:, options:, retry_count:, exception:, will_retry_in:|
          original_retry_block&.call(env:, options:, retry_count:, exception:, will_retry_in:)
          instrument_retry(env, retry_count, exception, will_retry_in)
        end
      )
    end

    # Fires 'retry.data_services_api' immediately before a retry attempt, with
    # path (String), method (String, upcased), retry_count (Integer),
    # exception, and will_retry_in (Float seconds until the retry fires - note
    # this is seconds, not the milliseconds :duration uses on the other events
    # below). exception is normally Faraday::TimeoutError or ConnectionFailed;
    # it would be the synthetic Faraday::RetriableResponse if a status-code-based
    # retry_statuses: were ever configured, which this gem doesn't set today.
    def instrument_retry(env, retry_count, exception, will_retry_in) # rubocop:disable Metrics/MethodLength
      @legacy_instrumenter&.instrument(
        'retry.data_services_api',
        path: env.url.path,
        method: env.method.to_s.upcase,
        retry_count: retry_count + 1,
        exception:,
        will_retry_in:
      )
      @upstream_api_events.retry(
        method: env.method.to_s.upcase, path: env.url.path,
        exception:, retry_count: retry_count + 1, will_retry_in:
      )
    end

    def as_http_api(api)
      return api if api.start_with?('http://', 'https://')

      # if the API is a relative path, append to the base URL
      URI.join(@url, api).to_s
    end

    # Fires 'response.data_services_api' for every response that doesn't raise,
    # with response (the raw Faraday::Response - path/query_string/method are
    # all derivable from response.env.url/.method rather than duplicated as
    # separate payload keys) and duration (Integer milliseconds, floor-divided
    # by #elapsed_ms - sub-millisecond requests report 0, not a fractional value),
    # and row_count (Integer, the length of the body's `items` array, or nil
    # when there isn't one, such as for an explain response).
    def instrument_response(response, start_time)
      elapsed_time = elapsed_ms(start_time)
      @legacy_instrumenter&.instrument(
        'response.data_services_api',
        response:,
        duration: elapsed_time,
        row_count: row_count(response.body)
      )
    end

    def row_count(body)
      items = body['items'] if body.is_a?(Hash)
      items.length if items.is_a?(Array)
    end

    # Fires 'request.data_services_api' immediately before a request is sent.
    # Payload: path (String, no scheme/host/query) and query_string (String or
    # nil - nil for GET requests with no params).
    def instrument_request(http_url, query_params)
      @legacy_instrumenter&.instrument(
        'request.data_services_api',
        path: URI.parse(http_url).path,
        query_string: query_params && URI.encode_www_form(query_params)
      )
    end

    # Fires 'connection_failure.data_services_api' on a network-level failure
    # (after retries are exhausted): the request never got a response at all.
    # Payload: exception (Faraday::TimeoutError or ConnectionFailed), path
    # (String, no scheme/host/query), query_string (String or nil - nil for
    # GET requests with no params), and duration (Integer milliseconds, see
    # #instrument_response). There's no status, since no response was received.
    def instrument_connection_failure(http_url, query_params, exception, start_time)
      @legacy_instrumenter&.instrument(
        'connection_failure.data_services_api',
        exception:,
        path: URI.parse(http_url).path,
        query_string: query_params && URI.encode_www_form(query_params),
        duration: elapsed_ms(start_time)
      )
    end

    # Fires 'service_exception.data_services_api' when the remote API responded
    # but with an error status or an unparseable body. exception is always a
    # ServiceException here: perform_request wraps every Faraday::Error (bad
    # status, unparseable body, etc) into one before raising, so subscribers
    # never see a raw Faraday::ResourceNotFound/ClientError/ServerError/ParsingError.
    # Payload also has path and query_string (same shape/nilability as
    # #instrument_connection_failure), duration (Integer milliseconds), and
    # status (Integer or nil - nil if Faraday never associated a response with
    # the error; see Faraday::Error#response_status, which can happen for some
    # Faraday::ParsingError cases).
    def instrument_service_exception(http_url, query_params, exception, start_time)
      @legacy_instrumenter&.instrument(
        'service_exception.data_services_api',
        exception:,
        path: URI.parse(http_url).path,
        query_string: query_params && URI.encode_www_form(query_params),
        duration: elapsed_ms(start_time),
        status: exception.status
      )
    end

    # Return true if we're currently running in a Rails environment
    def in_rails?
      defined?(Rails)
    end

    # The elapsed time in milliseconds since the given CLOCK_MONOTONIC microsecond timestamp
    def elapsed_ms(start_time)
      (Process.clock_gettime(Process::CLOCK_MONOTONIC, :microsecond) - start_time) / 1000
    end

    # The elapsed time in seconds (Float) since the given CLOCK_MONOTONIC microsecond
    # timestamp, for the upstream API events
    def elapsed_seconds(start_time)
      (Process.clock_gettime(Process::CLOCK_MONOTONIC, :microsecond) - start_time).fdiv(1_000_000)
    end
  end
end
