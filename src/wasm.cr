# Dedicated worker entrypoint. The host mounts both trees before boot.
require "./opal/wasm/bridge"

module Opal::Wasm::ABI
  class_getter bridge = Opal::Wasm::Bridge.new("/workspace", "/stdlib")
  class_property response = ""
end

fun opal_boot : Void
  GC.init
  arg0 = "opal".to_unsafe
  Crystal.main_user_code(1, pointerof(arg0))
end

fun opal_request(ptr : UInt8*, len : Int32) : UInt8*
  Opal::Wasm::ABI.response = Opal::Wasm::ABI.bridge.request(String.new(ptr, len))
  Opal::Wasm::ABI.response.to_unsafe
end

fun opal_response_size : Int32
  Opal::Wasm::ABI.response.bytesize
end
