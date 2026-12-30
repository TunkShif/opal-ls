require "./server"

module Opal::LSP
  # `opal/expandMacro {textDocument, position}` → native macro expansion
  # preview at the position via `Opal::IDE::Session#expand_macro`.
  #
  # Works on unsaved buffers, uncompilable projects, declaration macros,
  # hooks (`inherited`, `included`, `extended`, `method_added`, `finished`),
  # inline macros, built-in accessors, and value-position macros without
  # spawning the Crystal compiler.
  #
  # Result:
  #
  # ```json
  # {"status": "ok" | "failed", "message": "...",
  #  "expansions": [{"original": "getter size : Int32 = 1",
  #                  "steps": [{"source": "...", "macros": [{"name", "location"}]}]}]}
  # ```
  class Server
    struct ExpandMacroRefJSON
      include JSON::Serializable

      getter name : String
      @[JSON::Field(emit_null: false)]
      getter location : Location?

      def initialize(@name : String, @location : Location? = nil)
      end
    end

    struct ExpandMacroStepJSON
      include JSON::Serializable

      getter source : String
      getter macros : Array(ExpandMacroRefJSON)

      def initialize(@source : String, @macros : Array(ExpandMacroRefJSON))
      end
    end

    struct ExpandMacroEntryJSON
      include JSON::Serializable

      getter original : String
      getter steps : Array(ExpandMacroStepJSON)

      def initialize(@original : String, @steps : Array(ExpandMacroStepJSON))
      end
    end

    struct ExpandMacroResultJSON
      include JSON::Serializable

      getter status : String
      getter message : String
      getter expansions : Array(ExpandMacroEntryJSON)

      def initialize(@status : String, @message : String, @expansions : Array(ExpandMacroEntryJSON))
      end
    end

    private def expand_macro(params : JSON::Any) : ExpandMacroResultJSON
      state = document(params)
      off = offset(state, params["position"])
      res = @session.expand_macro(state, off)
      entries = res.expansions.map do |e|
        steps = e.steps.map do |s|
          macros = s.macros.map do |m|
            loc = m.location.try { |l| location_json(l) }
            ExpandMacroRefJSON.new(m.name, loc)
          end
          ExpandMacroStepJSON.new(s.source, macros)
        end
        ExpandMacroEntryJSON.new(e.original, steps)
      end
      ExpandMacroResultJSON.new(res.status, res.message, entries)
    end
  end
end
