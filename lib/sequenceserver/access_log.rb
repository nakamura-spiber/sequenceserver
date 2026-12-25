require 'json'
require 'time'

module SequenceServer
  # Called with the server's request object, not forwarded headers or Rack claims.
  module AccessLog
    def self.write(io, request, response, now: Time.now)
      io.write(JSON.generate(
        time: now.utc.iso8601(6),
        remote_addr: request.peeraddr[3],
        method: request.request_method,
        path: request.path.to_s.split('?', 2).first,
        status: response.status
      ) + "\n")
      io.flush
    end
  end
end
