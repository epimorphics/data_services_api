# frozen_string_literal: true

require 'socket'
require 'timeout'

module DataServicesApi
  # Sends the shared upstream API events, which any app can record without
  # knowing which client made the call (the `epimetrics_rails` gem records the
  # `api_*` metrics from them). By default they're sent alongside this gem's own
  # `*.data_services_api` events, through the same instrumenter.
  #
  # Each call sends one `request.upstream_api`, a `retry.upstream_api` before
  # each retry, then exactly one of `response`, `connection_failure` or
  # `service_exception` (`.upstream_api`), after retries.
  #
  # Every payload has upstream (String, the API's short name), method (String,
  # upcased) and path (String, no scheme, host or query). Durations are Float
  # seconds. Extra keys by event:
  #
  # - request: query_string (String or nil)
  # - response: query_string, status (Integer), duration, and row_count, this
  #   gem's own key (Integer, the number of `items`, or nil when the body has
  #   none, such as an explain response)
  # - service_exception: query_string, status (Integer or nil), exception
  #   (ServiceException), duration. A status below 400 means the API answered
  #   but the body couldn't be used
  # - connection_failure: query_string, exception (Faraday::TimeoutError,
  #   ConnectionFailed or SSLError), reason (String), duration
  # - retry: exception, reason, retry_count (Integer, 1-indexed), will_retry_in (Float
  #   seconds)
  #
  # query_string and row_count are for logs: they're unbounded, so never use
  # them as metric labels. Subscribers that serve every client must treat
  # row_count as optional: other clients don't send it.
  class UpstreamApiEvents
    NAMESPACE = 'upstream_api'

    def initialize(instrumenter, upstream)
      @instrumenter = instrumenter
      @upstream = upstream
    end

    def request(call)
      send_event(:request, call)
    end

    def response(call, status:, duration:, row_count:)
      send_event(:response, call, status:, duration:, row_count:)
    end

    def service_exception(call, exception:, duration:)
      send_event(:service_exception, call, status: exception.status, exception:, duration:)
    end

    def connection_failure(call, exception:, duration:)
      reason = connection_reason(exception)
      send_event(:connection_failure, call, exception:, duration:, reason:)
    end

    def retry(method:, path:, exception:, retry_count:, will_retry_in:)
      reason = connection_reason(exception)
      send_event(:retry, { method:, path: }, exception:, retry_count:, will_retry_in:, reason:)
    end

    private

    # Faraday's Net::HTTP adapter wraps open timeouts as ConnectionFailed,
    # whereas read timeouts are TimeoutError. Never rely on the error text.
    def connection_reason(exception)
      return 'timeout' if exception.is_a?(Faraday::TimeoutError)
      return 'tls' if exception.is_a?(Faraday::SSLError)
      return 'other' unless exception.is_a?(Faraday::ConnectionFailed)

      transport_reason(exception.wrapped_exception || exception.cause)
    end

    def transport_reason(error)
      case error
      when Timeout::Error then 'timeout'
      when Errno::ECONNREFUSED then 'refused'
      when SocketError then 'dns'
      when Errno::ECONNRESET, Errno::EPIPE, EOFError then 'reset'
      else 'other'
      end
    end

    def send_event(event, call, **details)
      @instrumenter&.instrument("#{event}.#{NAMESPACE}", { upstream: @upstream, **call, **details })
    end
  end
end
