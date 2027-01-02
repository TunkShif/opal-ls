# Native reference for the production WASM dispatcher.
require "../../../src/opal/wasm/bridge"

bridge = Opal::Wasm::Bridge.new(ARGV[0], ARGV[1])
STDIN.each_line { |line| puts "REPLY " + bridge.request(line) }
