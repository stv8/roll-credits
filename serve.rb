require "json"
require "webrick"

require_relative "lib/roll_credits/roll_credits"

class OperatorServer < WEBrick::HTTPServer
  CSP = "default-src 'none'; img-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'"

  class Response < WEBrick::HTTPResponse
    # WEBrick can reject malformed headers before service is called.
    def create_error_page
      self["Content-Type"] = "application/json"
      self.body = JSON.generate(error: "HTTP request failed.")
    end
  end

  def initialize(port:, backend: RollCredits)
    @backend = backend
    @run = Mutex.new
    super(
      BindAddress: "127.0.0.1",
      Port: port,
      MaxClients: 8,
      RequestTimeout: 10,
      AccessLog: [],
      Logger: WEBrick::Log.new($stderr, WEBrick::Log::WARN)
    )
    port = listeners.first.local_address.ip_port
    @hosts = ["localhost:#{port}", "127.0.0.1:#{port}"]
    @hosts.concat(%w[localhost 127.0.0.1]) if port == 80
  end

  def create_response(config)
    res = Response.new(config)
    res["Cache-Control"] = "no-store"
    res["X-Content-Type-Options"] = "nosniff"
    res["Referrer-Policy"] = "no-referrer"
    res["Content-Security-Policy"] = CSP
    res["Content-Type"] = "application/json"
    res
  end

  def service(req, res)
    # Do not let WEBrick drain a rejected request body to reuse its connection.
    res.keep_alive = false
    host = req["host"]
    unless @hosts.include?(host) &&
        (!req["origin"] || req["origin"] == "http://#{host}") &&
        !req.header["sec-fetch-site"].include?("cross-site")
      return error(res, 403, "Local operator access only.")
    end

    path = req.unparsed_uri
    if req.request_method == "POST" && path == "/research"
      research(req, res)
    elsif req.request_method == "GET" && path == "/"
      res.body = File.binread(File.join(__dir__, "screen.html"))
      res["Content-Type"] = "text/html; charset=utf-8"
    elsif req.request_method == "GET" &&
        path.start_with?("/") &&
        RollCredits::FRAME_KEY.match?(key = path.delete_prefix("/"))
      res.body = @backend.read_frame(key)
      res["Content-Type"] = "image/png"
    else
      error(res, 404, "Not found.")
    end

  rescue StandardError
    error(res, 502, key ? "Frame unavailable." : "Research failed. Check the video and Sprite connections.")
  end

  private

  def research(req, res)
    unless req["content-type"].to_s.split(";", 2).first.to_s.strip.casecmp?("application/json")
      return error(res, 415, "Send application/json.")
    end

    length = req["content-length"]
    if req["transfer-encoding"] || !/\A[0-9]{1,18}\z/.match?(length)
      return error(res, 400, "Send one valid Content-Length.")
    end

    return error(res, 413, "Request exceeds 4096 bytes.") if length.to_i > 4096

    begin
      body = req.body.to_s.force_encoding("UTF-8")
      raise ArgumentError unless body.valid_encoding? && body.bytesize == length.to_i
      data = JSON.parse(body)
      raise ArgumentError unless data.is_a?(Hash) && data.keys == ["url"] && data["url"].is_a?(String)
      RollCredits.video_id(data["url"])
    rescue ArgumentError, JSON::ParserError, WEBrick::HTTPStatus::Error
      return error(res, 400, "Send a JSON object with one YouTube video URL.")
    end

    return error(res, 429, "A run is active. Try again after it finishes.") unless @run.try_lock
    begin
      res.body = JSON.generate(@backend.research(data["url"]))
    ensure
      @run.unlock
    end
  end

  def error(res, status, message)
    res.status = status
    res.body = JSON.generate(error: message)
  end
end

if $PROGRAM_NAME == __FILE__
  server = OperatorServer.new(port: Integer(ENV.fetch("PORT", "8176")))
  %w[INT TERM].each { |signal| trap(signal) { server.shutdown } }
  server.start
end
