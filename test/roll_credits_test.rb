# frozen_string_literal: true

require "minitest/autorun"
require "webrick"

require_relative "../lib/roll_credits/roll_credits"

class RollCreditsTest < Minitest::Test
  ID = "Ab_12-Cd345"
  URL = "https://youtu.be/#{ID}"
  FRAME = "frames/00-00-01.250.png"

  def setup
    vision = %w[ARCHAEOLOGIST_LLM_MODEL ARCHAEOLOGIST_LLM_PROVIDER ARCHAEOLOGIST_LLM_BASE_URL]
    @env = (RollCredits::REQUIRED + ["CONTEST_MEDIA_DIR"] + vision).to_h { |k| [k, ENV[k]] }
    vision.each { |k| ENV.delete(k) }
    RollCredits::REQUIRED.each { |k| ENV[k] = "test" }
    ENV.delete("CONTEST_MEDIA_DIR")
    ready = Queue.new
    @server = WEBrick::HTTPServer.new(
      BindAddress: "127.0.0.1",
      Port: 0,
      Logger: WEBrick::Log.new(File::NULL),
      AccessLog: [],
      StartCallback: -> { ready << true }
    )
    ENV["EXA_CONNECTOR_BASE_URL"] = "http://127.0.0.1:#{@server.config[:Port]}/gateway/"
    @server.mount_proc("/gateway/search") do |req, res|
      @request = JSON.parse(req.body) if req.request_method == "POST"
      res.status = @status || 200
      res.body = JSON.generate(results: @hits || [{url: "https://source.test", highlights: ["Passage"]}, {url: "file:///no"}])
    end

    @objects = {}
    @requests = []
    ENV["TIGRIS_CONNECTOR_BASE_URL"] = "http://127.0.0.1:#{@server.config[:Port]}/tigris/"
    @server.mount_proc("/tigris/test") do |req, res|
      key = req.path_info.delete_prefix("/")
      @requests << req
      if @storage_failure
        res.status = 403
      elsif req.request_method == "PUT"
        @objects[key] = req.body.b
      elsif @objects.key?(key)
        res.body = @objects.fetch(key)
      else
        res.status = 404
      end
    end
    @thread = Thread.new { @server.start }
    ready.pop
    @backend = Object.new.extend(RollCredits)
    @calls = []
    commands = method(:fixture_command)
    @backend.define_singleton_method(:command, &commands)
  end

  def teardown
    @server.shutdown
    @thread.join
    @env.each { |k, v| ENV[k] = v }
  end

  def fixture_command(*args, tmp:, seconds:, out: nil, **limits)
    @calls << args
    @tmp = tmp
    if args.include?("--write-pages")
      assert_equal(60, seconds)
      assert_equal("https://www.youtube.com/watch?v=#{ID}", args.last)
      File.write(
        out,
        JSON.generate(
          id: ID,
          title: @title || "Film",
          channel: "Channel",
          description: "Filmed & edited by: A. Lee\nRead the notes"
        )
      )
      song = {title: "A } \"song\"", subtitle: "Artist", more: {runs: [{text: "Song credits"}]}}
      unrelated = {title: "Ignore", subtitle: "Me", runs: [{text: "Other"}]}
      tree = {engagementPanels: [song, unrelated].map { |card| {videoAttributeViewModel: card} }}
      File.write(
        File.join(tmp, "a_www.youtube.com_watch.dump"),
        "é<script>var ytInitialData = #{tree.to_json}; next();</script>"
      )
      song[:title] = "Second"
      File.write(File.join(tmp, "b_youtubei_v1_next.dump"), tree.to_json)
    elsif args.first == "yt-dlp"
      assert_equal(120, seconds)
      assert_equal(RollCredits::DOWNLOAD_LIMIT, limits[:rlimit_fsize])
      assert_includes(args, "duration<=600 & !is_live")
      File.write(args[args.index("-o") + 1], "download") if @download
    else
      assert_equal(900, seconds)
      assert_equal([RbConfig.ruby, File.expand_path("../lib/roll_credits/scan_video.rb", __dir__)], args.first(2))
      raise IOError, "Private operator file details" if @scan_failed
      output = args.last
      FileUtils.mkdir_p(File.join(output, "frames"))
      e = {frame: FRAME, quote: "OCR", seconds: 1.25}
      dossier = {
        credits: [{name: "OCR Name", role: "editor", evidence: e, uncertain: true}],
        soundtrack: [{song: "Title", artist: "Artist", evidence: e}]
      }
      File.write(File.join(output, "claims.json"), JSON.generate(@empty ? {credits: [], soundtrack: []} : dossier))
      File.binwrite(File.join(output, FRAME), @frame_bytes || "\xff".b)
    end
  end

  def test_vision_adds_a_separate_frame_reading_without_replacing_ocr
    ENV["ARCHAEOLOGIST_LLM_MODEL"] = "local-model"
    ENV["ARCHAEOLOGIST_LLM_BASE_URL"] = "http://127.0.0.1:#{@server.config[:Port]}/v1"
    @frame_bytes = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/l34AAAAASUVORK5CYII=".unpack1("m0")
    @server.mount_proc("/v1/chat/completions") do |req, res|
      @model_request = JSON.parse(req.body)
      res.content_type = "application/json"
      res.body = JSON.generate(model: "local-model", choices: [{finish_reason: "stop", message: {role: "assistant",
        content: JSON.generate(lines: ["Edited by Someone Else"], uncertain: true)}}])
    end
    result = @backend.research(URL, video: "copy.mp4")
    assert_equal({FRAME => {"status" => "ok", "model" => "local-model", "lines" => ["Edited by Someone Else"], "uncertain" => true}}, result.fetch("vision"))
    assert_equal("OCR Name", result.dig("frames", 0, "value"))
    refute_includes(@model_request.to_json, "OCR Name")
    assert_equal(result, JSON.parse(@objects.fetch(result.fetch("evidence_key"))))
  end

  def test_rejects_untrusted_urls_and_storage_keys
    assert_equal(ID, RollCredits.video_id(URL))
    assert_equal(ID, RollCredits.video_id("https://m.youtube.com/watch?t=30&v=#{ID}"))
    [
      "https://youtu.be.example/#{ID}",
      "https://u@youtu.be/#{ID}",
      "http://youtu.be/#{ID}",
      "#{URL}/",
      "https://youtube.com/watch?v=short"
    ].each do |url|
      assert_raises(ArgumentError) { RollCredits.video_id(url) }
    end

    prefix = "roll-credits/v1/#{"0" * 32}"
    ["result.json", "frames/../result.png", "frames/00-99-00.000.png"].each do |name|
      assert_raises(ArgumentError) { @backend.read_frame("#{prefix}/#{name}") }
    end

    assert_empty(@requests)
  end

  def test_operator_copy_search_and_private_evidence_contract
    Dir.mktmpdir do |media|
      ENV["CONTEST_MEDIA_DIR"] = media
      File.write(File.join(media, "#{ID}.mp4"), "operator")
      result = @backend.research(URL)
      assert_equal(File.join(media, "#{ID}.mp4"), @calls.last[-2])
      assert_equal("operator_copy", result.fetch("footage_source"))
      assert_equal(1, result.fetch("schema_version"))
      assert_equal(
        [{"role" => "Filmed & edited by", "name" => "A. Lee", "quote" => "Filmed & edited by: A. Lee", "web_evidence" => []}],
        result.fetch("credits")
      )
      assert_equal(["A } \"song\"", "Second"], result.fetch("music").map { |m| m.fetch("song") })
      assert_equal([true, false], result.fetch("frames").map { |r| r.fetch("uncertain") })
      assert_equal(
        ["Title", "Artist", "Title · Artist"],
        result.fetch("frames").last.values_at("song", "artist", "value")
      )
      assert_equal(
        {
          "query" => 'Film "Filmed by" "Edited by"',
          "numResults" => 8,
          "excludeDomains" => %w[skatevideosite.com youtube.com youtu.be],
          "contents" => {"highlights" => {"query" => "Filmed by, edited by, photography, songs and artists", "maxCharacters" => 2000}}
        },
        @request
      )
      assert_equal(
        [{"url" => "https://source.test", "title" => "https://source.test", "highlights" => ["Passage"]}],
        result.dig("web_search", "sources")
      )
      assert_equal(["image/png", "application/json"], @requests.map { |r| r["content-type"] })
      assert(@requests.all? { |r| r["cache-control"] == "private, no-store" && !r["x-amz-acl"] })
      frame_key, manifest_key = @objects.keys
      assert_equal(
        {"key" => frame_key, "sha256" => Digest::SHA256.hexdigest("\xff".b)},
        result.dig("evidence", FRAME)
      )
      assert_equal(result.fetch("evidence_key"), manifest_key)
      assert_equal(result, JSON.parse(@objects.fetch(manifest_key)))
      assert_equal("\xff".b, @backend.read_frame(frame_key))
      assert_equal([manifest_key, frame_key], @requests.last(2).map { |r| r.path_info.delete_prefix("/") })
      assert(@requests.none? { |r| r["authorization"] || r["x-amz-security-token"] })
      refute(File.exist?(@tmp))
    end
  end

  def test_sources_link_only_to_explicit_credits_on_pages_for_this_video
    @title = 'Ada Vale’s "Night Ride" part'
    source = "https://press.example/night-ride"
    quote = "Edited by: OCR Name & Bea Fox."
    song = 'Music: “Title” by Lake Band'
    # The same name in another role is a separate finding, not support for the edit.
    passage = [quote, "Filmed by OCR Name", "Filmed & edited by A. Lee", song,
               "## Other film", "Edited by Other Person"].join("\n")
    @hits = [
      {title: "Press - Ada Vale - Night Ride", url: source, highlights: [passage, quote]},
      {title: "Ada Vale - Night Ride II", url: "https://other.example/sequel", highlights: [quote]},
      {title: @title, url: "https://www.skatevideosite.com/videos/night", highlights: [quote]},
      {title: @title, url: "https://shop.example/night", highlights: ["A review by OCR Name."]}
    ]
    result = @backend.research(URL, video: "copy.mp4")
    edit, track = result.fetch("frames")
    assert_equal([{"url" => source, "quote" => quote}], edit.fetch("web_evidence"))
    assert(edit.fetch("uncertain"))
    assert_empty(track.fetch("web_evidence")) # right song, wrong artist
    assert_equal("Filmed & edited by A. Lee", result.dig("credits", 0, "web_evidence", 0, "quote"))
    assert_equal([["editor", "Bea Fox"], ["camera", "OCR Name"], ["Music", "Title · Lake Band"]],
      result.fetch("web_credits").map { |row| row.values_at("role", "name") })
    assert_equal(result, JSON.parse(@objects.fetch(result.fetch("evidence_key"))))
    refute_includes(@request.fetch("query"), "OCR Name")
  end

  def test_read_refuses_dangling_uncited_cross_run_and_corrupt_objects
    prefix = "roll-credits/v1/#{"a" * 32}"
    frame = "#{prefix}/#{FRAME}"
    manifest_key = "#{prefix}/result.json"
    entry = {"key" => frame, "sha256" => Digest::SHA256.hexdigest("original")}
    manifest = {"frames" => [{"frame" => FRAME}], "evidence" => {FRAME => entry}, "evidence_key" => manifest_key}
    assert_raises(IOError) { @backend.read_frame(frame) }
    [
      manifest.merge("frames" => []),
      manifest.merge("evidence" => {}),
      manifest.merge("evidence_key" => manifest_key.sub("a" * 32, "b" * 32)),
      manifest.merge("evidence" => {FRAME => entry.merge("key" => frame.sub("a" * 32, "b" * 32))})
    ].each do |bad|
      count = @requests.size
      @objects[manifest_key] = JSON.generate(bad)
      assert_raises(IOError) { @backend.read_frame(frame) }
      assert_equal([manifest_key], @requests.drop(count).map { |r| r.path_info.delete_prefix("/") })
    end

    @objects[manifest_key] = JSON.generate(manifest)
    @objects[frame] = "changed"
    assert_raises(IOError) { @backend.read_frame(frame) }
  end

  def test_operator_scan_failure_keeps_publisher_metadata
    @scan_failed = true
    result = @backend.research(URL, video: "supplied.mp4")
    assert_nil(result.fetch("frames"))
    assert_nil(result.fetch("footage_source"))
    assert_equal(
      "Footage could not be scanned here. The publisher findings are still available.",
      result.fetch("scan_note")
    )
    assert_equal("A. Lee", result.fetch("credits").first.fetch("name"))
    assert_equal("searched", result.dig("web_search", "status"))
    assert_equal(result, JSON.parse(@objects.fetch(result.fetch("evidence_key"))))
  end

  def test_unavailable_upload_and_exa_still_save_publisher_findings
    @status = 503
    result = @backend.research(URL)
    assert_nil(result.fetch("frames"))
    assert_nil(result.fetch("footage_source"))
    assert_includes(result.fetch("scan_note"), "publisher findings")
    assert_equal(
      {"query" => 'Film "Filmed by" "Edited by"', "status" => "unavailable", "sources" => []},
      result.fetch("web_search")
    )
    assert_equal(1, @objects.length)
    refute(File.exist?(@tmp))
  end

  def test_empty_download_scan_is_not_a_failed_scan
    @empty = @download = true
    result = @backend.research(URL)
    assert_equal("youtube", result.fetch("footage_source"))
    assert_equal([], result.fetch("frames"))
    refute(result.key?("scan_note"))
    assert_equal('Film "Filmed by" "Edited by"', @request.fetch("query"))
  end

  def test_storage_failure_is_fatal_and_cleans_workspace
    @storage_failure = true
    assert_raises(IOError) { @backend.research(URL, video: "supplied.mp4") }
    assert_empty(@objects)
    assert_equal(["image/png"], @requests.map { |r| r["content-type"] })
    refute(File.exist?(@tmp))
  end

  def test_external_command_timeout_reaps_child
    Dir.mktmpdir do |tmp|
      assert_raises(Timeout::Error) do
        RollCredits.send(
          :command,
          RbConfig.ruby,
          "-e",
          "File.write(\"pid\", Process.pid); sleep 10",
          tmp: tmp,
          seconds: 0.5
        )
      end

      pid = Integer(File.read(File.join(tmp, "pid")))
      assert_raises(Errno::ESRCH) { Process.kill(0, pid) }
    end
  end
end
