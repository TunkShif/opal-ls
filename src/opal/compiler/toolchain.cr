require "./job"

module Opal::Compiler
  # The `crystal` executable as used for one workspace.
  class Toolchain
    getter crystal : String
    getter root : String

    def initialize(@crystal : String, @root : String)
    end

    # `crystal tool format -`: formatted *text* on stdout; a syntax error
    # exits 1 with the message on stderr.
    def format(text : String) : Job
      Job.new(@crystal, ["tool", "format", "-"], chdir: @root, input: text, timeout: 10.seconds)
    end
  end
end
