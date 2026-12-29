require "./platform/barrier"
require "./platform/memory"
require "./platform/parallel"

module Opal::Platform
  # Fallback target triple for the compiled host/target when no compiler
  # metadata is supplied.
  def self.default_triple : String
    {% if flag?(:wasm32) %}
      {% if flag?(:wasi) %}
        "wasm32-unknown-wasi"
      {% else %}
        "wasm32-unknown-emscripten"
      {% end %}
    {% elsif flag?(:darwin) %}
      {% if flag?(:aarch64) %} "aarch64-apple-darwin" {% else %} "x86_64-apple-darwin" {% end %}
    {% elsif flag?(:win32) %}
      "x86_64-pc-windows-msvc"
    {% elsif flag?(:aarch64) %}
      "aarch64-unknown-linux-gnu"
    {% else %}
      "x86_64-unknown-linux-gnu"
    {% end %}
  end
end
