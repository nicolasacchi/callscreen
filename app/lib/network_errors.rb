require "net/http"
require "openssl"

# Connection-level failures that are worth another attempt: a sidecar
# restarting mid-request, a reset, a route that is briefly gone. Callers map
# these to their own retryable error instead of failing a call's screening on
# the first blip.
module NetworkErrors
  TRANSIENT = [
    Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout,
    SocketError, EOFError,
    Errno::ECONNREFUSED, Errno::ECONNRESET, Errno::EPIPE,
    Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::ETIMEDOUT,
    OpenSSL::SSL::SSLError
  ].freeze
end
