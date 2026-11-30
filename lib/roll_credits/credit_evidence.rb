# frozen_string_literal: true

require "uri"

module RollCredits
  module CreditEvidence
    extend self

    LABELS = {"filmed by" => "camera", "additional filming" => "additional filming", "edited by" => "editor",
              "directed by" => "director", "photo by" => "still photography", "skaters" => "skater",
              "filmed and edited by" => "camera and editor", "filmed & edited by" => "camera and editor"}.freeze
    PERSON = /\A\p{Lu}[\p{L}\p{M}’'.-]*(?: (?:\p{Lu}[\p{L}\p{M}’'.-]*|van|von|de|del|da|la)){1,5}\z/u

    def attach(result)
      search = result.fetch("web_search")
      return unless search["status"] == "searched"

      claims = {}
      search.fetch("sources").each do |source|
        host = external_host(source["url"])
        next unless host && same_video?(result.fetch("title"), source["title"], host)

        Array(source["highlights"]).grep(String).each do |passage|
          in_video = true
          passage.each_line do |raw|
            line = raw.strip
            if line.start_with?("#")
              in_video = same_video?(result.fetch("title"), line.sub(/\A#+\s*/, ""), host)
            elsif in_video
              credits_on(line).each do |role, name|
                key = [role, fold(name)]
                claim = claims[key] ||= {"role" => role, "name" => name, "web_evidence" => []}
                refs = claim.fetch("web_evidence")
                refs << {"url" => source.fetch("url"), "quote" => line} unless refs.any? { |r| r["url"] == source["url"] }
              end
            end
          end
        end
      end

      remaining = claims.dup
      (Array(result["frames"]) + result.fetch("credits") + result.fetch("music")).each do |row|
        label = row["label"] || row["role"]
        role = LABELS.fetch(label.to_s.downcase, label)
        role = "additional filming" if role == "camera" && row["quote"].to_s.match?(/\Aadditional filming\b/i)
        role = "Music" if row["song"] && row["artist"]
        next unless LABELS.value?(role) || role == "Music"

        name = row["value"] || row["name"] || "#{row.fetch("song")} · #{row.fetch("artist")}"
        key = [role, fold(name)]
        row["web_evidence"] = claims.dig(key, "web_evidence") || []
        remaining.delete(key)
      end
      result["web_credits"] = remaining.values
    end

    private

    def fold(value)
      value.unicode_normalize(:nfc).downcase.tr("’", "'").split.join(" ")
    end

    def external_host(url)
      uri = URI.parse(url)
      host = uri.host&.downcase&.delete_suffix(".")
      host if uri.is_a?(URI::HTTP) && !uri.userinfo && host && !host.match?(/(?:\A|\.)(?:skatevideosite\.com|youtube\.com|youtu\.be)\z/)
    rescue URI::InvalidURIError
      false
    end

    # Accept a dedicated page title, not a name anywhere in the search excerpt.
    # Possessive part titles can be reordered: Artist's "Work" → Artist - Work for Brand.
    def same_video?(title, candidate, host)
      words = ->(s) { fold(s).gsub(/'s\b/, "").scan(/[[:alnum:]]+/) }
      original = words.call(title)
      page = candidate.to_s.split(/\s+[-|·–—]\s+/).map(&words).reject { |part| host.split(".").include?(part.join) }.flatten
      return true if original.size >= 2 && page == original

      match = title.match(/\A(.+?)[’']s\s+["“]([^"”]+)["”]/i)
      return false unless match

      [match[1], match[2]].map(&words).all? { |phrase| !phrase.empty? && page.each_cons(phrase.size).include?(phrase) } &&
        (page - original - %w[for by skateboards skateboarding skateboard video]).empty?
    end

    def credits_on(line)
      if (song = line.match(/\A(?:music|song|track)\s*:\s*[“"]([^”"]+)[”"]\s+(?:performed\s+)?by\s+(.+?)\.?\z/i))
        return [["Music", "#{song[1]} · #{song[2]}"]] if PERSON.match?(song[2])
      end
      match = line.match(/\A(#{Regexp.union(LABELS.keys).source})\s*:?\s+(.+?)\.?\z/i)
      return [] unless match

      names = match[2].split(/\s*,\s*(?:(?:and|&)\s+)?|\s+(?:and|&)\s+/i)
      return [] unless names.all? { |name| PERSON.match?(name) }

      names.map { |name| [LABELS.fetch(match[1].downcase), name] }
    end
  end
end
