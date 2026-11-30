# frozen_string_literal: true

require "digest"
require "json"
require "net/http"
require "rbconfig"
require "securerandom"
require "timeout"
require "tmpdir"
require "uri"
require_relative "credit_evidence"

module RollCredits
  extend self

  FRAME = %r{frames/[0-9]{2,}-[0-5][0-9]-[0-5][0-9]\.[0-9]{3}\.png}
  FRAME_KEY = %r{\A(roll-credits/v1/[0-9a-f]{32})/(#{FRAME})\z}
  DOWNLOAD_LIMIT = 180 * 1024 * 1024
  REQUIRED = %w[
    EXA_CONNECTOR_BASE_URL
    RESEARCH_EVIDENCE_BUCKET
    TIGRIS_CONNECTOR_BASE_URL
  ]
    .freeze

  def video_id(url)
    uri = URI.parse(url) if url.is_a?(String)
    id = case url
    when %r{\Ahttps://(?:www\.|m\.)?youtube\.com/}
      URI.decode_www_form(uri.query.to_s).find { |k, v| k == "v" && !v.empty? }&.last if uri.path == "/watch"
    when %r{\Ahttps://youtu\.be/}
      uri.path.delete_prefix("/")
    end

    return id if id&.match?(/\A[A-Za-z0-9_-]{11}\z/)

    raise ArgumentError, "Enter a YouTube watch or youtu.be link."
  rescue URI::InvalidURIError
    raise ArgumentError, "Enter a YouTube watch or youtu.be link."
  end

  def read_frame(key)
    match = FRAME_KEY.match(key) if key.is_a?(String)
    raise ArgumentError, "Unexpected frame key" unless match

    manifest_key = "#{match[1]}/result.json"
    result = JSON.parse(tigris(manifest_key))
    name = match[2]
    entry = result.dig("evidence", name)
    unless result["evidence_key"] == manifest_key &&
        entry.is_a?(Hash) &&
        entry["key"] == key &&
        Array(result["frames"]).any? { |row| row.is_a?(Hash) && row["frame"] == name }
      raise IOError, "Frame is not cited by this run."
    end

    data = tigris(key)
    raise IOError, "Frame checksum mismatch." unless Digest::SHA256.hexdigest(data) == entry["sha256"]
    data
  end

  def research(url, video: nil)
    id = video_id(url)
    unless REQUIRED.all? { |k| !ENV[k].to_s.empty? }
      raise ArgumentError, "This server needs its Sprite Exa connector and private Tigris bucket configured."
    end

    Dir.mktmpdir("roll-credits-") do |tmp|
      result = publisher(id, tmp)
      output = File.join(tmp, "scan")
      if !video && !ENV["CONTEST_MEDIA_DIR"].to_s.empty?
        copy = File.join(ENV.fetch("CONTEST_MEDIA_DIR"), "#{id}.mp4")
        video = copy if File.file?(copy)
      end

      begin
        if video
          path = File.absolute_path(video)
        else
          path = File.join(tmp, "video")
          command(
            "yt-dlp",
            "--ignore-config",
            "--no-playlist",
            "--max-filesize",
            "180M",
            "--match-filter",
            "duration<=600 & !is_live",
            "-f",
            "best[height<=720][filesize<180M]/best[height<=720][filesize_approx<180M]",
            "-o",
            path,
            result.fetch("url"),
            tmp: tmp,
            seconds: 120,
            rlimit_fsize: DOWNLOAD_LIMIT
          )
          raise IOError, "No eligible video file" unless File.file?(path) && File.size(path).between?(1, DOWNLOAD_LIMIT)
        end

        result["frames"] = scan_video(path, output, tmp)
        result["footage_source"] = video ? "operator_copy" : "youtube"
      rescue IOError, SystemCallError, Timeout::Error, JSON::ParserError, KeyError, TypeError
        result["scan_note"] = "Footage could not be scanned here. The publisher findings are still available."
      end

      if Array(result["frames"]).any? && !ENV["ARCHAEOLOGIST_LLM_MODEL"].to_s.empty?
        require_relative "rubyllm_vision"
        raise ArgumentError, "Contest vision requires local Ollama." unless ENV.fetch("ARCHAEOLOGIST_LLM_PROVIDER", "ollama") == "ollama"
        reader = VideoArchaeologist::RubyLLMVision.new
        frames = result.fetch("frames").sort_by { |f| f.fetch("uncertain") ? 0 : 1 }.map { |f| f.fetch("frame") }.uniq.first(4)
        result["vision"] = frames.to_h do |frame|
          [frame, reader.read(File.join(output, frame)).merge("model" => reader.model)]
        end
      end
      result["web_search"] = search(result)
      CreditEvidence.attach(result)
      save_evidence(result, output)
      result
    end
  end

  private

  # Kill the whole group on timeout: the reader starts FFmpeg and Tesseract.
  def command(*args, tmp:, seconds:, out: File::NULL, **limits)
    pid = Process.spawn(
      {"TMPDIR" => tmp},
      *args,
      chdir: tmp,
      pgroup: true,
      in: File::NULL,
      out: out,
      err: File::NULL,
      **limits
    )
    _, status = Timeout.timeout(seconds) { Process.wait2(pid) }
    raise IOError, "#{File.basename(args.first)} failed" unless status.success?
  rescue Timeout::Error
    begin
      Process.kill("KILL", -pid)
    rescue Errno::ESRCH
      # The process exited at the deadline.
    end

    begin
      Process.wait(pid)
    rescue Errno::ECHILD
      # wait2 already reaped the process.
    end

    raise
  end

  def publisher(id, tmp)
    url = "https://www.youtube.com/watch?v=#{id}"
    info_path = File.join(tmp, "publisher.json")
    command(
      "yt-dlp",
      "--ignore-config",
      "--no-playlist",
      "--skip-download",
      "--ignore-no-formats-error",
      "--write-pages",
      "-J",
      url,
      tmp: tmp,
      seconds: 60,
      out: info_path,
      rlimit_fsize: 64 * 1024 * 1024
    )
    info = JSON.parse(File.binread(info_path))
    raise IOError unless info.is_a?(Hash) && info["id"] == id && info["title"].is_a?(String)

    description = info["description"].to_s
    credits = description.lines.filter_map do |line|
      match = line
        .chomp
        .match(/\A\s*(edited by|filmed by|filmed (?:and|&) edited by|directed by)\s*:?\s+(.{2,160})\s*\z/i)
      {"role" => match[1], "name" => match[2].strip, "quote" => line.strip} if match
    end

    {
      "schema_version" => 1,
      "id" => id,
      "url" => url,
      "title" => info.fetch("title"),
      "channel" => info["channel"],
      "description" => description,
      "credits" => credits,
      "music" => music(tmp),
      "frames" => nil,
      "footage_source" => nil
    }
  rescue SystemCallError, IOError, Timeout::Error, JSON::ParserError
    raise IOError, "YouTube metadata unavailable. Try again later."
  end

  # Parse only the first JS object after the assignment, not the rest of the watch page.
  def initial_data(html)
    start = html.match(/\bytInitialData\s*=\s*(?=\{)/)&.end(0)
    return unless start

    depth = 0
    quoted = escaped = false
    (start...html.bytesize).each do |i|
      byte = html.getbyte(i)
      if quoted
        quoted = false if byte == 34 && !escaped
        escaped = byte == 92 && !escaped
      elsif byte == 34
        quoted = true
      elsif byte == 123
        depth += 1
      elsif byte == 125
        depth -= 1
        return JSON.parse(html.byteslice(start..i)) if depth.zero?
      end
    end

    raise JSON::ParserError, "Incomplete watch page metadata"
  end

  def boxes(tree, key, &block)
    case tree
    when Hash
      yield tree[key] if tree.key?(key)
      tree.each_value { |v| boxes(v, key, &block) }
    when Array
      tree.each { |v| boxes(v, key, &block) }
    end
  end

  def music(tmp)
    songs = []
    Dir.glob("*.dump", base: tmp).each do |name|
      path = File.join(tmp, name)
      tree = if name.include?("youtubei_v1_next")
        JSON.parse(File.binread(path))
      elsif name.include?("_www.youtube.com_watch")
        initial_data(File.binread(path))
      end

      next unless tree.is_a?(Hash)

      boxes(tree["engagementPanels"], "videoAttributeViewModel") do |card|
        next unless card.is_a?(Hash) && %w[title subtitle].all? { |k| card[k].is_a?(String) && !card[k].empty? }
        marked = enum_for(:boxes, card, "runs").any? { |runs|
          Array === runs && runs.any? { |r| Hash === r && r["text"] == "Song credits" }
        }
        songs << {"song" => card["title"], "artist" => card["subtitle"]} if marked
      end
    end

    songs.uniq
  end

  def scan_video(path, output, tmp)
    command(RbConfig.ruby, File.join(__dir__, "scan_video.rb"), path, output, tmp: tmp, seconds: 900)
    claims = JSON.parse(File.binread(File.join(output, "claims.json")))
    (claims.fetch("credits") + claims.fetch("soundtrack")).map do |item|
      item.fetch("evidence").slice("seconds", "quote", "frame").merge(
        item.slice("song", "artist"),
        "label" => item.fetch("role", "Music"),
        "value" => item["name"] || "#{item.fetch("song")} · #{item.fetch("artist")}",
        "uncertain" => item.fetch("uncertain", false)
      )
    end
  end

  def search(result)
    query = %(#{result.fetch("title")} "Filmed by" "Edited by")
    uri = URI.parse("#{ENV.fetch("EXA_CONNECTOR_BASE_URL").sub(%r{/+\z}, "")}/search")
    request = Net::HTTP::Post.new(uri, "Content-Type" => "application/json")
    request.body = JSON.generate(query: query, numResults: 8, excludeDomains: %w[skatevideosite.com youtube.com youtu.be],
      contents: {highlights: {query: "Filmed by, edited by, photography, songs and artists", maxCharacters: 2000}})
    response = Net::HTTP
      .start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 35, read_timeout: 35, write_timeout: 35) { |
          http
        |
        http.request(request)
      }
    response.value
    payload = JSON.parse(response.body)
    hits = payload["results"] if payload.is_a?(Hash)
    raise TypeError unless hits.is_a?(Array)
    sources = hits.filter_map do |hit|
      next unless hit.is_a?(Hash) && hit["url"].is_a?(String) && hit["url"].start_with?("https://", "http://")
      {
        "title" => hit["title"].to_s.empty? ? hit["url"] : hit["title"],
        "url" => hit["url"],
        "highlights" => hit.fetch("highlights", [])
      }
    end

    {"query" => query, "status" => "searched", "sources" => sources}
  rescue URI::InvalidURIError,
    IOError,
    SocketError,
    SystemCallError,
    Timeout::Error,
    OpenSSL::SSL::SSLError,
    Net::ProtocolError,
    Net::HTTPBadResponse,
    JSON::ParserError,
    KeyError,
    TypeError
    {"query" => query, "status" => "unavailable", "sources" => []}
  end

  def tigris(key, body: nil, type: nil)
    base = ENV.fetch("TIGRIS_CONNECTOR_BASE_URL").delete_suffix("/")
    uri = URI("#{base}/#{ENV.fetch("RESEARCH_EVIDENCE_BUCKET")}/#{key}")
    request = if body
      # Evidence must fit in one gateway read. Never publish an unreadable link.
      raise IOError, "Evidence object exceeds 8 MiB." if body.bytesize > 8 * 1024 * 1024
      Net::HTTP::Put.new(uri, "Content-Type" => type, "Cache-Control" => "private, no-store")
    else
      Net::HTTP::Get.new(uri)
    end
    response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 10, read_timeout: 35, write_timeout: 35) { |http| http.request(request, body) }
    raise IOError, "Tigris returned HTTP #{response.code}." unless response.is_a?(Net::HTTPSuccess) && (body || response.code == "200")
    response.body
  end

  def save_evidence(result, output)
    prefix = "roll-credits/v1/#{SecureRandom.hex(16)}"
    result["evidence"] = Array(result["frames"]).map { |r| r.fetch("frame") }.uniq.sort.to_h do |name|
      raise ArgumentError, "Unexpected frame path" unless %r{\A#{FRAME}\z}o.match?(name)
      data = File.binread(File.join(output, name))
      key = "#{prefix}/#{name}"
      tigris(key, body: data, type: "image/png")
      [name, {"key" => key, "sha256" => Digest::SHA256.hexdigest(data)}]
    end
    result["evidence_key"] = "#{prefix}/result.json"
    tigris(result["evidence_key"], body: JSON.generate(result), type: "application/json")
  end
end
