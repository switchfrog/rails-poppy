# frozen_string_literal: true

require_relative "configuration"

module RailsPoppy
  class Middleware
    DISCOVERY = "/.well-known/poppy.json"
    RESOURCE = "/.well-known/oauth-protected-resource"
    NOT_FOUND = '{"error":"not_found"}'
    METHOD_ERROR = '{"error":"method_not_allowed"}'

    def initialize(app, options, env: ENV)
      @app = app
      config = options.is_a?(Configuration) ? options : Configuration.new(options, env: env)
      @routes = { DISCOVERY => config.discovery }
      @routes[RESOURCE] = config.resources if config.manage_oauth_route
    end

    def call(env)
      documents = @routes[env["PATH_INFO"]]
      return @app.call(env) unless documents

      method = env["REQUEST_METHOD"]
      head = method == "HEAD"
      return response(405, METHOD_ERROR, head) unless head || method == "GET"

      # Rack::Request#host drops ports and can trust forwarding headers.
      body = documents[env["HTTP_HOST"]&.downcase(:ascii)]
      body ? response(200, body, head) : response(404, NOT_FOUND, head)
    end

    private

    def response(status, body, head)
      # Rack::Deflater can otherwise turn an empty HEAD into a gzip stream.
      headers = {
        "content-type" => "application/json; charset=utf-8",
        "x-content-type-options" => "nosniff",
        "content-length" => body.bytesize.to_s,
        "cache-control" => status == 200 ? "public, max-age=3600, no-transform" : "no-store, no-transform"
      }
      headers["vary"] = "Host" if status == 200
      headers["allow"] = "GET, HEAD" if status == 405
      [status, headers, head ? [] : [body]]
    end
  end
end
