require "./text_range"

module Opal
  # A text replacement in byte offsets of the old text.
  record TextEdit, range : TextRange, new_text : String do
    def self.insert(offset : UInt32, text : String) : self
      new(TextRange.empty(offset), text)
    end

    def self.delete(range : TextRange) : self
      new(range, "")
    end

    def apply(text : String) : String
      bytes = text.to_slice
      String.build(text.bytesize - range.size + new_text.bytesize) do |io|
        io.write(bytes[0, range.start])
        io << new_text
        io.write(bytes[range.end..])
      end
    end
  end

  module Syntax
    alias TextEdit = Opal::TextEdit
  end
end
