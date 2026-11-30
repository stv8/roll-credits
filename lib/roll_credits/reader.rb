# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "tmpdir"

module RollCredits
  module Reader
    CLOCK = "settb=AVTB,setpts=PTS-STARTPTS"
    LOWER_SAMPLES = 900
    LOWER_CARDS = 60
    CREDIT_LABELS = {
      "director" => /direct(?:ed\s+by|or)/i,
      "camera and editor" => /filmed (?:and|&) edited(?: by)?/i,
      "camera" => /filmed\s*by|additional filming|cinematography(?:\s+by)?|camera(?:\s+by)?|director of photography/i,
      "still photography" => /still\s*photography/i,
      "video by" => /video by/i,
      "editor" => /edited\s*by|editing(?:\s+by)?|editor/i,
      "writer and producer" => /written and produced by/i,
      "writer" => /(?:film )?written\s+by|screenplay by|screenwriter|writer/i,
      "producer" => /produced\s+by|producer/i,
      "production company" => /production company/i,
      "cast" => /starring|featuring|cast|guest appearance/i,
      "skater" => /skaters?|skating\s+by/i,
      "sound design" => /sound design(?:\s+by)?/i,
      "music" => /music(?:\s*by)?|original score(?:\s+by)?/i
    }.freeze
    METADATA_LABELS = {
      "title" => /(?:film )?title/i,
      "release year" => /(?:release )?year/i,
      "release date" => /release date/i,
      "country" => /country(?: of origin)?/i
    }.freeze
    TRACK_LABELS = {
      "song" => /(?:song|track) title|song|track/i,
      "artist" => /(?:recording )?artist|performer|performed by|sung by/i,
      "songwriter" => /(?:song )?written and composed by|(?:song )?composed by|(?:song|music) written by|lyrics (?:written )?by|(?:music and lyrics|lyrics and music) by|song\s*writers?|composers?|lyricists?/i
    }.freeze
    MUSIC_HEADING = /\A(?:(?:featured )?music|(?:original )?soundtrack|songs|tracks)\s*:?\z/i
    INLINE_MUSIC = /\A(?:(?:featured )?music|(?:original )?soundtrack|song|track)\s*:\s*(?=["“])/i
    QUOTED_TRACK = /\A(?:"([^"\r\n]+)"|“([^”\r\n]+)”)(?:\s+(?:performed\s+)?by\s+(.+))?\z/i
    LICENSE = /\A(?:courtesy of|by arrangement with)\b/i
    ARTIST_TITLE = /\A([^"“”]+?)\s+["“]([^"“”]+?)["”]?\z/

    extend self

    def run(*command)
      stdout, stderr, status = Open3.capture3({"OMP_THREAD_LIMIT" => "1"}, *command)
      return [stdout, stderr] if status.success?

      raise "#{command.first} exited with #{status.exitstatus || status.termsig}: #{stderr.lines.last(8).join.strip}"
    end

    def samples(input, scratch)
      # Select decoded frames, not synthetic FPS timestamps. Record their PTS in microseconds.
      filter = "select='isnan(prev_selected_t)+gte(t-prev_selected_t,0.32)'," \
        "scale=w='trunc(max(960,min(1280,iw*sar))/2)*2':h='trunc(ow/dar/2)*2',setsar=1"
      extract(input, filter, File.join(scratch, "scan-%09d.jpg"))
    end

    def extract(input, filter, pattern, limit: nil)
      _, log = run(
        "ffmpeg",
        "-hide_banner",
        "-nostdin",
        "-nostats",
        "-filter_threads",
        "1",
        "-i",
        input,
        "-map",
        "0:V:0",
        "-vf",
        "#{CLOCK},#{filter},showinfo",
        "-fps_mode",
        "passthrough",
        *(limit ? ["-frames:v", limit.to_s] : []),
        "-q:v",
        "2",
        pattern
      )
      timestamps = log.scan(/Parsed_showinfo[^\n]*?\bn:\s*\d+\s+pts:\s*(\d+)\s+pts_time:/).flatten
      frames = Dir[pattern.sub("%09d", "*")].sort
      if frames.empty? || frames.size != timestamps.size
        raise "FFmpeg did not return a timestamp for each sampled frame"
      end

      frames.zip(timestamps.map(&:to_i))
    end

    def text_key(text)
      text.downcase.scan(/[[:alnum:]]+/)
    end

    def read_lines(frame, psm, lower: false, boxes: false)
      tsv, = run("tesseract", frame, "stdout", "-l", "eng", "--psm", psm, "tsv")
      page_lines(tsv.lines.drop(1), lower:, boxes:)
    end

    def scan_pages(samples, scratch, lower: false)
      list = File.join(scratch, "ocr-images.txt")
      samples.each_slice(100).flat_map do |batch|
        File.write(list, batch.map(&:first).join("\n") + "\n")
        tsv, = run("tesseract", list, "stdout", "-l", "eng", "--psm", "11", "tsv")
        pages = tsv.lines.drop(1).slice_before { |row| row.start_with?("1\t") }.to_a
        raise "Missing OCR page" unless pages.size == batch.size

        batch.zip(pages).map { |(_, pts), page| [pts, page_lines(page, lower:)] }
      end
    end

    def page_lines(rows, lower:, boxes: false)
      width, height = rows.first.split("\t")[8, 2].map(&:to_f)
      words = rows.filter_map do |row|
        fields = row.chomp.split("\t", 12)
        fields if fields[0] == "5" && fields[11]&.match?(/[[:alnum:]]/) && fields[10].to_f >= 30
      end

      words.group_by { |word| word[2, 3] }.values.filter_map do |line|
        text = line.map { |word| word[11].strip }.join(" ")
        confidence = line.sum { |word| word[10].to_f } / line.size
        next unless confidence >= 55 && (text.scan(/[[:alpha:]]/).size >= 3 || text.match?(/\d{3,}/))

        left, top = line.map { |word| word[6].to_i }.min, line.map { |word| word[7].to_i }.min
        right = line.map { |word| word[6].to_i + word[8].to_i }.max
        bottom = line.map { |word| word[7].to_i + word[9].to_i }.max
        x = right <= width * 0.30 ? :left : (:right if left >= width * 0.70)
        # The crop covers the bottom 40% of the frame. Map it back to full-frame coordinates.
        top = height * 0.60 + top * 0.40 if lower
        bottom = height * 0.60 + bottom * 0.40 if lower
        y = bottom <= height * 0.23 ? :top : (:bottom if top >= height * 0.77)
        result = {text: text, confidence: confidence, corner: ([x, y, text_key(text)] if x && y)}
        result[:box] = [right - left, bottom - top, left, top] if boxes
        result
      end
    end

    def reading(lines)
      return if lines.empty?

      {
        "text" => lines.map { |line| line[:text] }.join("\n"),
        "confidence" => (lines.sum { |line| line[:confidence] } / lines.size).round(1)
      }
    end

    def watermarks(scans)
      sightings = Hash.new { |hash, key| hash[key] = [] }
      scans.each do |pts, lines|
        lines.filter_map { |line| line[:corner] }.uniq.each { |corner| sightings[corner] << pts }
      end
      # Do not discard a brief credit just because it sits in a corner.
      sightings.select { |_corner, times| times.size >= 3 && times.last - times.first >= 3_000_000 }
    end

    def cards(scans, overlays)
      found = []
      previous_pts = nil
      best = nil
      count = 0
      scans.each do |pts, lines|
        scan = reading(lines.reject { |line| overlays.key?(line[:corner]) })
        key = text_key(scan.fetch("text")) if scan
        # ponytail: rapid cuts and scrolling text may not repeat in adjacent samples.
        if scan && best && key == best[:key] && pts - previous_pts <= 700_000
          count += 1
        else
          found << best if count >= 2
          best = nil
          count = 1
        end

        if scan && (!best || scan.fetch("confidence") > best[:scan].fetch("confidence"))
          best = {key: key, scan: scan, pts: pts}
        end

        previous_pts = pts
      end

      found << best if count >= 2
      found
    end

    # Scrolling music credits rarely repeat verbatim across consecutive frames.
    def music_tail(input, scratch, scans, overlays)
      tail = scans.last.first - 32_000_000
      times = scans.map(&:first).select { |pts| pts >= tail }.uniq { |pts| pts.div(1_000_000) }
      filter = "select='#{times.map { |pts| "eq(pts,#{pts})" }.join("+")}'"
      extract(input, filter, File.join(scratch, "music-%09d.jpg")).filter_map do |frame, pts|
        scan = reading(read_lines(frame, "6").reject { |line| overlays.key?(line[:corner]) })
        lines = scan&.fetch("text").to_s.lines.map(&:strip)
        unless lines.any? { |line| MUSIC_HEADING.match?(line) || line.match?(/^(?:music\s*by|performed by)\b/i) } ||
            lines.each_cons(2).any? { |line, license| licensed_track(line, license) }
          # Saturated lettering can be invisible in grayscale over moving footage.
          # Accept the second pass only with an explicit role and an adjacent name.
          mask = File.join(scratch, "color-credit.png")
          run("ffmpeg", "-v", "error", "-y", "-filter_threads", "1", "-i", frame,
            "-vf", "format=yuv444p,geq=lum='if(gt(hypot(cb(X,Y)-128,cr(X,Y)-128),55),0,255)':cb=128:cr=128,format=gray",
            "-frames:v", "1", mask)
          lines = read_lines(mask, "11", boxes: true)
          index = lines.index { |line| CREDIT_LABELS.values.any? { |label| line[:text].match?(/\A(?:#{label}):?\z/i) } }
          next unless index

          names = lines.drop(index + 1).take_while { |line| !labeled_line(line[:text]) && (person_name_line?(line[:text]) || line[:text].match?(/\A[[:upper:]]{3,}\z/)) }
          next if names.empty?

          original = reading([lines[index], *names])
          names = names.map { |line| read_weight_change(line, mask, scratch) }
          scan = reading([lines[index], *names])
          next({key: text_key(scan.fetch("text")), pts: pts, scan: scan, color: original})
        end

        {key: text_key(scan.fetch("text")), pts: pts, scan: scan, music: true}
      end.uniq { |card| card.fetch(:key) }
    end

    # Some titles separate words by font weight instead of a space. Preserve the
    # original unless a second OCR pass can read the bold part of that same line.
    def read_weight_change(line, mask, scratch)
      word = line.fetch(:text)
      return line unless word.match?(/\A[[:upper:]]{6,}\z/)

      w, h, x, y = line.fetch(:box)
      passes = (h / 12).clamp(1, 4)
      filters = ["crop=#{w}:#{h}:#{x}:#{y}", "pad=iw+20:ih+20:10:10:white", *(["dilation"] * passes), *(["erosion"] * passes)]
      image = File.join(scratch, "bold.png")
      run("ffmpeg", "-v", "error", "-y", "-filter_threads", "1", "-i", mask, "-vf", filters.join(","), "-frames:v", "1", image)
      bold = read_lines(image, "7").map { |row| row[:text] }.join
      return line unless bold.match?(/\A[[:upper:]]{3,}\z/) && word.size - bold.size >= 2

      if word.end_with?(bold)
        line.merge(text: "#{word.delete_suffix(bold)} #{bold}")
      elsif word.start_with?(bold)
        line.merge(text: "#{bold} #{word.delete_prefix(bold)}")
      else
        line
      end
    end

    def lower_thirds(input, scratch, scans, overlays, existing)
      # One extra decode, at most 900 OCR samples and 60 additional native rereads.
      # Spread the budget across the film rather than stopping at the first 900 samples.
      period = (scans.last.first / 1_000_000.0 + 0.35) / (LOWER_SAMPLES / 3 - 1)
      window = period <= 0.44 ? "1" : "lt(mod(t,#{period}),0.44)"
      filter = "select='#{window}*(isnan(prev_selected_t)+gte(t-prev_selected_t,0.16))'," \
        "crop=iw:trunc(ih*0.4/2)*2:0:ih-oh,scale=1280:-2,setsar=1,format=gray"
      samples = extract(input, filter, File.join(scratch, "lower-%09d.jpg"), limit: LOWER_SAMPLES)
      lower = scan_pages(samples, scratch, lower: true)
      blocked = overlays.merge(watermarks(lower))
      groups = Hash.new { |hash, key| hash[key] = [] }
      lower.each do |pts, lines|
        lines.each do |line|
          key = text_key(line.fetch(:text))
          next if key.size < 2 || line.fetch(:confidence) < 85 || blocked.key?(line[:corner])

          groups[key] << [pts, line]
        end
      end

      hits = groups.flat_map do |key, sightings|
        sightings.slice_when { |(first, _), (last, _)| last - first > 550_000 }.filter_map do |group|
          next if group.map(&:first).uniq.size < 2
          if existing.any? do |card|
              card.fetch(:pts).between?(group.first.first - 700_000, group.last.first + 700_000) &&
                card.fetch(:key).each_cons(key.size).include?(key)
            end

            next
          end

          pts, line = group.max_by { |_, entry| entry.fetch(:confidence) }
          {key: key, scan: reading([line]), pts: pts, lower: true}
        end
      end
      # Keep one hypothesis per frame so evidence paths remain unique.
      used = existing.to_h { |card| [card.fetch(:pts), true] }
      hits
        .sort_by { |hit| [-hit.fetch(:scan).fetch("confidence"), hit.fetch(:pts)] }
        .reject { |hit| used[hit.fetch(:pts)] }
        .uniq { |hit| hit.fetch(:pts) }
        .first(LOWER_CARDS)
    end

    def reread(frame, overlays, scratch, sparse_rows)
      contrast = File.join(scratch, "contrast.png")
      run(
        "ffmpeg",
        "-v",
        "error",
        "-y",
        "-filter_threads",
        "1",
        "-i",
        frame,
        "-vf",
        "format=rgb24,normalize=independence=0,format=gray",
        "-frames:v",
        "1",
        "-update",
        "1",
        contrast
      )
      {
        "native_sparse" => reading(page_lines(sparse_rows, lower: false).reject { |line| overlays.key?(line[:corner]) }),
        "native_contrast_auto" => reading(read_lines(contrast, "3").reject { |line| overlays.key?(line[:corner]) })
      }
    end

    # Retry a weak word only within a name under an explicit credit heading.
    # Match the entire native line before using its word coordinates.
    def reread_names(text, rows, frame, scratch)
      lines = text.split("\n")
      native = rows.grep(/^5\t/).map { |row| row.chomp.split("\t", 12) }.group_by { |word| word[2, 3] }.values
      lines.each_cons(2).with_index do |(heading, name), i|
        role, value = labeled_line(heading)
        next unless CREDIT_LABELS.key?(role) && value == "" && person_name_line?(name)

        matches = native.select { |line| line.map(&:last).join(" ").casecmp?(name) }
        next unless matches.one?

        lines[i + 1] = matches.first.map do |word|
          original = word.last
          next original unless word[10].to_f < 60

          x, y, w, h = word[6, 4].map(&:to_i)
          image = File.join(scratch, "name-word.png")
          run("ffmpeg", "-v", "error", "-y", "-filter_threads", "1", "-i", frame, "-vf",
            "format=gray,crop=#{w}:#{h}:#{x}:#{y},pad=iw+16:ih+16:8:8,scale=iw*2:-1", "-frames:v", "1", image)
          retry_lines = read_lines(image, "7")
          replacement = retry_lines.first if retry_lines.one?
          replacement && replacement[:confidence] >= 90 && replacement[:text].match?(/\A\p{L}[\p{L}’'.-]*\z/) ? replacement[:text] : original
        end.join(" ")
      end
      lines.join("\n")
    end

    def preferred_reading(scan, native)
      # Prefer a native reading that extends the scan without dropping its words.
      # Otherwise require both native modes to agree before replacing the scan.
      anchor = text_key(scan.fetch("text"))
      extensions = native.select do |result|
        remaining = anchor.dup
        text_key(result.fetch("text")).each { |word| remaining.shift if word == remaining.first }
        remaining.empty?
      end

      if extensions.any?
        extensions.max_by { |result| [text_key(result.fetch("text")).size, result.fetch("confidence")] }
      elsif native.size == 2 &&
          native.map { |result| text_key(result.fetch("text")) }.uniq.size == 1 &&
          text_key(native.first.fetch("text")).size >= anchor.size
        native.max_by { |result| result.fetch("confidence") }
      else
        scan
      end
    end

    def timestamp(seconds, separator = ":")
      minutes, millis = (seconds * 1000).round.divmod(60_000)
      hours, minutes = minutes.divmod(60)
      format("%02d%s%02d%s%02d.%03d", hours, separator, minutes, separator, millis / 1000, millis % 1000)
    end

    def labeled_line(line)
      [TRACK_LABELS, CREDIT_LABELS, METADATA_LABELS].each do |labels|
        labels.each do |field, label|
          match = /\A(#{label})(?=\z|[\s:–—-])(.*)\z/.match(line)
          next unless match
          # Bare headings may span a line. Require a separator for inline labels unless they end in "by".
          rest = match[2].strip
          next unless rest.empty? || rest.match?(/\A[:–—-]/) || match[1].match?(/\bby\z/i)

          return [field, rest.sub(/\A[:–—-]\s*/, "")]
        end
      end

      nil
    end

    def track_label(line, music:, title:)
      label = labeled_line(line)
      return label if label && TRACK_LABELS.key?(label.first)
      return ["song", label.last] if title && label&.first == "title" && line.match?(/\Atitle\b/i)
      if music && label && ["writer", "writer and producer"].include?(label.first) && line.match?(/\A(?:written|writer)\b/i)
        return ["songwriter", label.last]
      end
    end

    def licensed_track(line, license)
      return unless LICENSE.match?(license.to_s) && license.match?(/\b(?:music|records|recordings)\b/i) && !labeled_line(line)
      ARTIST_TITLE.match(line)
    end

    def finish_track(track, soundtrack, unresolved, cite)
      return if track.empty?

      quote = track.filter_map(&:last).join("\n")
      pair = track.reject { |field, _, _| %w[heading songwriter].include?(field) }
      if pair.map(&:first).sort == %w[artist song] && pair.none? { |_, value, _| value.empty? }
        soundtrack << pair.to_h { |field, value, _| [field, value] }.merge(cite.call(quote))
      else
        unresolved << {"field" => "soundtrack", "reason" => "Cannot pair one song with one artist in this block."}.merge(cite.call(quote))
      end
      track.clear
    end

    def findings(dossier, cards: dossier.fetch("cards"))
      credits = []
      soundtrack = []
      metadata = Hash.new { |hash, field| hash[field] = [] }
      unresolved = []
      previous_music_time = nil

      cards.sort_by { |card| card.fetch("seconds") }.each do |card|
        frame = card.fetch("frame")
        text = card.fetch("text")
        evidence = card.fetch("evidence") { card.slice("seconds", "frame").merge("reading" => "preferred OCR") }
        source = evidence.fetch("reading")
        strip = evidence["strip"]
        uncertain = card.fetch("uncertain") { dossier.fetch("ocr").fetch(frame).fetch("uncertain") }
        cite = -> (quote) {
          {
            "evidence" => evidence.merge("quote" => quote),
            "uncertain" => uncertain,
            "transcription_disagreement" => card.fetch("transcription_disagreement", false)
          }
        }
        lines = text.lines.map(&:strip)
        # A generic "Written by" on a music card is not enough to establish a film role.
        music = lines.any? do |line|
          MUSIC_HEADING.match?(line) || INLINE_MUSIC.match?(line) || QUOTED_TRACK.match?(line) ||
            track_label(line, music: false, title: false)
        end
        track = []
        until lines.empty?
          line = lines.shift
          if (pair = licensed_track(line, lines.first))
            finish_track(track, soundtrack, unresolved, cite)
            soundtrack << {"artist" => pair[1], "song" => pair[2]}.merge(cite.call("#{line}\n#{lines.first}"))
            next
          end
          if LICENSE.match?(line)
            finish_track(track, soundtrack, unresolved, cite)
            next
          end
          if MUSIC_HEADING.match?(line) && !(lines.one? && labeled_line(line)&.first == "music" &&
              person_name_line?(lines.first) && !labeled_line(lines.first))
            finish_track(track, soundtrack, unresolved, cite)
            track << ["heading", "", line]
            artist, title = lines.first(2)
            if artist && !artist.empty? && !labeled_line(artist) && title
              quoted = QUOTED_TRACK.match(title)
              # A second reading can drop the quotation marks that distinguish the title from the artist.
              ocr_quote = card["original_text"]&.lines&.any? { |raw| raw.strip.start_with?("“", '"') && text_key(raw) == text_key(title) }
              if (quoted && !quoted[3]) || ocr_quote
                track << ["artist", artist, lines.shift]
                track << ["song", quoted ? (quoted[1] || quoted[2]) : title, lines.shift]
              end
            end
            next
          end

          if (song = QUOTED_TRACK.match(line.sub(INLINE_MUSIC, "")))
            quoted_title = song[1] || song[2]
            if song[3]
              finish_track(track, soundtrack, unresolved, cite) if track.any? { |field, _, _| %w[song artist].include?(field) }
              track.concat([["song", quoted_title, line], ["artist", song[3], nil]])
            else
              track << ["song", quoted_title, line]
            end
            next
          end

          next_is_artist = lines.first && track_label(lines.first, music: false, title: false)&.first == "artist"
          if (label = track_label(line, music:, title: track.any? || next_is_artist))
            field, value = label
            quote = line
            if value.empty? && lines.first && !lines.first.empty? && !labeled_line(lines.first) &&
                !MUSIC_HEADING.match?(lines.first) && !INLINE_MUSIC.match?(lines.first) &&
                (!(next_track = QUOTED_TRACK.match(lines.first)) || (field == "song" && !next_track[3]))
              value = lines.shift
              quote = "#{line}\n#{value}"
            end
            if field == "song" && (quoted = QUOTED_TRACK.match(value)) && !quoted[3]
              value = quoted[1] || quoted[2]
            end
            track << [field, value, quote]
            next
          end

          if (label = labeled_line(line))
            finish_track(track, soundtrack, unresolved, cite)
            field, value = label
            quote = line
            if value.empty? && lines.first && !lines.first.empty? && !labeled_line(lines.first) &&
                !MUSIC_HEADING.match?(lines.first) && !lines.first.match?(/[:]|\A["“]/)
              value = lines.shift
              quote = "#{line}\n#{value}"
            end

            claim = cite.call(quote)
            if !strip && field == "writer" && line.match?(/\Awritten by\b/i) && previous_music_time &&
                (card.fetch("seconds") - previous_music_time).between?(0, 2) && lines.empty? && quote == text.strip
              unresolved << {"field" => "writer", "reason" => "Writing credit follows music; film or song is unclear."}.merge(claim)
            elsif value.empty?
              unresolved << {"field" => field, "reason" => "Label has no value on this card."}.merge(claim)
            elsif CREDIT_LABELS.key?(field)
              if field == "cast" && source == "preferred OCR" && uncertain && value == value.downcase
                unresolved << {"field" => field, "reason" => "Unclear name below cast heading."}.merge(claim)
                next
              end
              credits << {"role" => field, "name" => value}.merge(claim)
              if label.last.empty? && person_name_line?(value)
                # A color-separated name list can mix spaced and joined names. Preserve
                # the latter verbatim, with its OCR uncertainty, rather than guessing spaces.
                color_names = source == "preferred OCR" && dossier.dig("ocr", frame, "readings", "color_credit_scan", "text").to_s.lines.map(&:strip)
                while lines.first && !labeled_line(lines.first) && !MUSIC_HEADING.match?(lines.first) &&
                    (person_name_line?(lines.first) || (color_names && color_names.include?(lines.first) && lines.first.match?(/\A[[:upper:]]{6,}\z/)))
                  name = lines.shift
                  quote += "\n#{name}"
                  credits << {"role" => field, "name" => name}.merge(cite.call(quote))
                end
              end
            elsif field == "release year" && !value.match?(/\A\d{4}\z/)
              unresolved << {"field" => field, "reason" => "Expected a four-digit release year."}.merge(claim)
            else
              metadata[field] << {"value" => value}.merge(claim)
            end
          elsif line.empty?
            finish_track(track, soundtrack, unresolved, cite)
          elsif track.any?
            track << ["unlabeled", line, line]
          else
            unresolved <<
              {"field" => "unclassified text", "reason" => "No explicit label or track attribution."}.merge(
                cite.call(line)
              )
          end
        end

        finish_track(track, soundtrack, unresolved, cite)
        previous_music_time = music ? card.fetch("seconds") : nil unless strip
      end

      resolved = {}
      METADATA_LABELS.each_key do |field|
        claims = metadata[field]
        if claims.empty?
          unless unresolved.any? { |item| item["field"] == field }
            unresolved << {"field" => field, "reason" => "No labeled value was detected."}
          end
        elsif claims.map { |claim| claim.fetch("value").downcase }.uniq.size == 1
          resolved[field] = claims
        else
          unresolved <<
            {"field" => field, "reason" => "Conflicting values on detected cards.", "alternatives" => claims}
        end
      end

      # On scrolling credits the same heading can appear in several consecutive pictures.
      # Keep conflicting single-name readings for review instead of listing two people.
      credits.select { |c| c.dig("evidence", "panel") }.group_by { |c| c.fetch("role") }.each do |role, claims|
        claims.slice_when { |a, b| b.dig("evidence", "seconds") - a.dig("evidence", "seconds") > 2 }.each do |nearby|
          next unless nearby.size > 1 && nearby.map { |c| c.dig("evidence", "frame") }.uniq.size == nearby.size
          next if nearby.map { |c| text_key(c.fetch("name")).join }.uniq.one?

          credits -= nearby
          nearby.each do |claim|
            unresolved << claim.merge("field" => role, "reason" => "Nearby frames show different names for this role. Check the frames.")
          end
        end
      end

      soundtrack.group_by { |claim| text_key(claim.fetch("song")) }.each_value do |claims|
        claims.slice_when { |a, b| b.dig("evidence", "seconds") - a.dig("evidence", "seconds") > 2 }.each do |nearby|
          next unless nearby.map { |claim| text_key(claim.fetch("artist")) }.uniq.size > 1

          nearby.each do |claim|
            soundtrack.delete(claim)
            unresolved << claim.merge("field" => "soundtrack", "reason" => "Adjacent frames disagree on the performer.")
          end
        end
      end
      {"credits" => credits, "soundtrack" => soundtrack, "metadata" => resolved, "unresolved" => unresolved}
    end

    def person_name_line?(line)
      line.match?(/\A\p{Lu}[\p{L}\p{M}'’.-]*(?:\s+\p{Lu}[\p{L}\p{M}'’.-]*){1,3}\z/) &&
        !line.match?(/\b(thanks|credits|crew|team|footage|rights|reserved|presents|production|soundtrack)\b/i)
    end

    def scan(input, output)
      Dir.mktmpdir("video-archaeologist-") do |scratch|
        sampled = samples(input, scratch)
        scans = scan_pages(sampled, scratch)
        overlays = watermarks(scans)
        candidates = cards(scans, overlays)
        candidates.concat(lower_thirds(input, scratch, scans, overlays, candidates))
        music_tail(input, scratch, scans, overlays).each do |hit|
          next if candidates.any? { |card| card[:key] == hit[:key] && (card[:pts] - hit[:pts]).abs <= 2_000_000 }

          existing = candidates.find { |card| card.fetch(:pts) == hit.fetch(:pts) }
          if !existing
            candidates << hit
          elsif hit[:color] || (hit.fetch(:key).size > existing.fetch(:key).size &&
              hit.fetch(:key).each_cons(existing.fetch(:key).size).include?(existing.fetch(:key)))
            existing.replace(hit)
          end
        end
        candidates.sort_by! { |card| card.fetch(:pts) }
        dossier = {"cards" => [], "ocr" => {}}
        yield(dossier, sampled, scans, overlays, scratch) if block_given?
        FileUtils.mkdir_p(File.join(output, "frames"))
        unless candidates.empty?
          pts = candidates.map { |card| card.fetch(:pts) }
          filter = "select='#{pts.map { |time| "eq(pts,#{time})" }.join("+")}'"
          native = extract(input, filter, File.join(scratch, "native-%09d.png"))
          raise "Native frame timestamps do not match the scan" unless native.map(&:last) == pts

          native.zip(candidates).each do |(frame, time), candidate|
            scan = candidate.fetch(:scan)
            sparse_rows = run("tesseract", frame, "stdout", "-l", "eng", "--psm", "11", "tsv").first.lines.drop(1)
            readings = reread(frame, overlays, scratch, sparse_rows)
            lower = candidate[:lower]
            preferred = lower ? scan : preferred_reading(scan, readings.values.compact)
            scan_source = candidate[:color] ? "color_credit_scan" : (candidate[:music] ? "native_music_scan" : (lower ? "lower_third_scan" : "scaled_scan"))
            readings = {scan_source => scan}.merge(readings)
            readings["color_before_spacing"] = candidate[:color] if candidate[:color]
            uncertain = !!lower || !!candidate[:color] ||
              readings.values.map { |result| text_key(result.fetch("text")) if result }.uniq.size > 1
            text = preferred.fetch("text")
            if uncertain && !lower
              revised = reread_names(text, sparse_rows, frame, scratch)
              readings["name_word_scan"] = {"text" => revised} if revised != text
              text = revised
            end
            seconds = time / 1_000_000.0
            path = "frames/#{timestamp(seconds, "-")}.png"
            FileUtils.cp(frame, File.join(output, path))
            dossier.fetch("cards") << {"text" => text, "seconds" => seconds, "frame" => path}
            dossier.fetch("ocr")[path] = {"uncertain" => uncertain, "readings" => readings}
          end
        end

        dossier
      end
    end
  end
end
