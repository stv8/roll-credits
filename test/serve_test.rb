require "minitest/autorun"
require "net/http"
require "timeout"

require_relative "../serve"

class OperatorHTTPTest < Minitest::Test
  URL = "https://youtu.be/abcdefghijk"
  RESULT = {"arbitrary" => ["contract"]}

  def setup
    @runs = []
    @frames = []
    @work = -> { RESULT }
    @frame = -> { "frame bytes" }
    @server = OperatorServer.new(port: 0, backend: self)
    @port = @server.listeners.first.local_address.ip_port
    @thread = Thread.new { @server.start }
  end

  def research(url)
    @runs << url
    @work.call
  end

  def read_frame(key)
    @frames << key
    @frame.call
  end

  def teardown
    @server.shutdown
    @thread.join
  end

  def request(method = "POST", path = "/research", headers: {}, body: JSON.generate(url: URL))
    http = Net::HTTP.new("127.0.0.1", @port, nil)
    http.read_timeout = 3
    http.start { |client|
      client.send_request(
        method,
        path,
        method == "POST" ? body : nil,
        {"Content-Type" => "application/json"}.merge(headers)
      )
    }
  end

  def test_only_post_starts_research_and_returns_the_original_contract
    screen = request("GET", "/")
    assert_equal("200", screen.code)
    assert_includes(screen.body, "action=\"/research\"")
    assert_includes(screen["Content-Security-Policy"], "frame-ancestors 'none'")
    ["/research", "/assets/426.jpg", "/?url=#{URL}"].each { |path| assert_equal("404", request("GET", path).code) }
    assert_empty(@runs)
    response = request(headers: {"Origin" => "http://127.0.0.1:#{@port}"})
    assert_equal("200", response.code)
    assert_equal(RESULT, JSON.parse(response.body))
    assert_equal([URL], @runs)
  end

  def test_refused_requests_do_not_start_work
    [{"Host" => "other.test"}, {"Origin" => "http://other.test"}, {"Sec-Fetch-Site" => "cross-site"}].each do |headers|
      assert_equal("403", request(headers: headers).code)
    end

    assert_equal("415", request(headers: {"Content-Type" => "text/plain"}).code)
    ["[]", "{", "{\"url\":\"file:///x\"}", JSON.generate(url: URL, video: "file"), "\xff".b].each do |body|
      assert_equal("400", request(body: body).code)
    end

    assert_empty(@runs)
  end

  def test_invalid_framing_is_rejected_without_waiting_for_a_body
    {
      "Content-Length: 4097" => 413,
      "Transfer-Encoding: chunked" => 400,
      "Content-Length: -1" => 400,
      "Content-Length: 3\r\nContent-Length: 3" => 400,
      "" => 400
    }.each do |header, code|
      TCPSocket.open("127.0.0.1", @port) do |socket|
        socket.write(
          "POST /research HTTP/1.1\r\nHost: localhost:#{@port}\r\nContent-Type: application/json\r\n#{header}\r\n\r\n"
        )
        assert(socket.wait_readable(2), "Expected response before sending a body")
        assert_match(/\AHTTP\/1\.1 #{code} /, socket.gets)
        headers, body = socket.read.split("\r\n\r\n", 2)
        assert_match(/Content-Type: application\/json/i, headers)
        assert_kind_of(String, JSON.parse(body).fetch("error"))
      end
    end

    assert_empty(@runs)
  end

  def test_only_local_cited_frame_paths_read_evidence
    prefix = "/roll-credits/v1/#{"a" * 32}"
    frame = "#{prefix}/frames/00-07-06.667.png"
    assert_equal("403", request("GET", frame, headers: {"Origin" => "https://other.test"}).code)
    ["#{prefix}/result.json", "#{frame}?v=1", "#{prefix}/frames/00-99-06.667.png"].each do |path|
      assert_equal("404", request("GET", path).code)
    end

    assert_empty(@frames)
    response = request("GET", frame)
    assert_equal("200", response.code)
    assert_equal("image/png", response["Content-Type"])
    assert_equal("frame bytes", response.body)
    assert_equal([frame.delete_prefix("/")], @frames)
    @frame = -> { raise "private storage details" }
    response = request("GET", frame)
    assert_equal("502", response.code)
    assert_equal({"error" => "Frame unavailable."}, JSON.parse(response.body))
  end

  def test_busy_failure_and_recovery
    entered = Queue.new
    release = Queue.new
    @work = -> {
      entered << true
      release.pop
      raise "private service details"
    }
    first = Thread.new { request }
    begin
      Timeout.timeout(3) { entered.pop }
      assert_equal("429", request.code)
    ensure
      release << true
    end

    assert_equal("502", first.value.code)
    refute_includes(first.value.body, "private service details")
    @work = -> { RESULT }
    assert_equal("200", request.code)
    assert_equal([URL, URL], @runs)
  end
end
