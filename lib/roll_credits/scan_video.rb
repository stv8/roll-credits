# frozen_string_literal: true

require_relative "reader"

abort "Expected input video and new output directory" unless ARGV.size == 2
input, output = ARGV.map { |path| File.expand_path(path) }
abort "Expected a readable local video" unless File.file?(input) && File.readable?(input)
Dir.mkdir(output)
scan = RollCredits::Reader.scan(input, output)
claims = RollCredits::Reader.findings(scan).slice("credits", "soundtrack")
File.write(File.join(output, "claims.json"), JSON.generate(claims))
