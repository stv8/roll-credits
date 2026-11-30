require "json"
require "optparse"

require_relative "lib/roll_credits/roll_credits"

video = nil
options = OptionParser.new do |parser|
  parser.banner = "Usage: ruby cli.rb [--video FILE] YOUTUBE_URL"
  parser.on("--video FILE", "Scan a local copy of the video.") { |file| video = file }
end

begin
  options.parse!
  abort(options.to_s) unless ARGV.size == 1
  abort("Supply a YouTube video URL.") unless RollCredits.video_id(ARGV.first)
rescue OptionParser::ParseError, ArgumentError
  abort(options.to_s)
end

begin
  puts(JSON.pretty_generate(RollCredits.research(ARGV.first, video: video)))
rescue StandardError
  abort("Research failed. Check the video and Sprite connections.")
end
