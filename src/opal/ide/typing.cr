require "../types/engine"
require "./locals"

module Opal::IDE
  alias Typing = Types::Engine
  alias ConstantStager = Types::ConstantStager
  alias MacroTypeRef = Types::MacroTypeRef
  alias MacroMetaVarRef = Types::MacroMetaVarRef
  alias MacroHost = Types::MacroHost
end
