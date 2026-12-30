require "../spec_helper"

include Opal

describe IDE::SyntaxFeatures do
  it "computes folding and selection ranges from a FileState alone" do
    src = <<-CR
      # line 1
      # line 2
      class Demo
        def work(x)
          if x > 0
            x + 1
          end
        end
      end
      CR
    vfs = VFS.new
    state = vfs.open("file:///demo.cr", src, 1)
    sf = IDE::SyntaxFeatures.new(state)

    folds = sf.folding_ranges
    folds.should contain(IDE::FoldInfo.new(0_u32, 1_u32, true))
    folds.should contain(IDE::FoldInfo.new(2_u32, 7_u32, false))
    folds.should contain(IDE::FoldInfo.new(3_u32, 6_u32, false))
    folds.should contain(IDE::FoldInfo.new(4_u32, 5_u32, false))

    off = src.byte_index("x + 1").not_nil!.to_u32
    ranges = sf.selection_ranges(off)
    ranges.size.should be >= 4
    ranges.first.should eq TextRange.new(off, off + 1)
    ranges.last.should eq TextRange.new(0_u32, src.bytesize.to_u32)
  end
end

describe IDE::Bodies do
  it "keeps file_body separate from a single-def file sharing the root range" do
    src = "def solo(x)\n  y = x + 1\n  y\nend"
    vfs = VFS.new
    state = vfs.open("file:///solo.cr", src, 1)
    bodies = IDE::Bodies.new(state)

    # Calling file_body first must not poison the def's cached body when both
    # share range 0..src.bytesize.
    fb = bodies.file_body
    fb.bindings.should be_empty

    def_body = bodies.at(src.byte_index("y =").not_nil!.to_u32).not_nil!
    def_body.should_not be(fb)
    def_body.bindings.map(&.name).should eq ["x", "y"]
    bodies.memory_stats[:bodies].should eq 2
  end
end

describe IDE::SemanticTokens do
  it "prunes body lowering to the requested range and skips file_body inside a single def" do
    src = <<-CR
      top_var = 1

      class Box
        cls_var = 2

        def first(a)
          x = a + 1
          x
        end

        def second(b)
          y = b + 2
          y
        end

        def third(c)
          z = c + 3
          z
        end
      end
      CR
    vfs = VFS.new
    state = vfs.open("file:///box.cr", src, 1)

    second_start = src.byte_index("def second").not_nil!
    second_end = src.byte_index("  end", second_start).not_nil! + 5
    second_range = TextRange.new(second_start.to_u32, second_end.to_u32)

    pruned_bodies = IDE::Bodies.new(state)
    range_tokens = IDE::SemanticTokens.new(state, pruned_bodies, nil).tokens(second_range)
    # Only `second`'s body was lowered: neither `file_body`, `first`, nor `third`.
    pruned_bodies.memory_stats[:bodies].should eq 1

    # Output matches full tokens filtered to the same range.
    full_bodies = IDE::Bodies.new(state)
    full_tokens = IDE::SemanticTokens.new(state, full_bodies, nil).tokens(nil)
    expected = full_tokens.select { |t| t.range.end > second_range.start && t.range.start < second_range.end }
    range_tokens.should eq expected

    # A range covering top-level code still lowers file_body and matches full tokens.
    top_range = TextRange.new(0_u32, src.byte_index("class Box").not_nil!.to_u32)
    top_bodies = IDE::Bodies.new(state)
    top_tokens = IDE::SemanticTokens.new(state, top_bodies, nil).tokens(top_range)
    top_bodies.memory_stats[:bodies].should eq 1
    top_expected = full_tokens.select { |t| t.range.end > top_range.start && t.range.start < top_range.end }
    top_tokens.should eq top_expected
  end
end
