require "../spec_helper"
require "../support/feature_client"
require "file_utils"

# Methods the compiler defines with no location: they are in neither
# source nor expansion output, so each one must resolve through an Opal rule or be
# a listed gap. A builtin added by a later Crystal fails the first check.
private PROGRAM = <<-CR
  enum Color : UInt8
    Red
  end

  @[Flags]
  enum Perm
    Read
  end

  class Foo
  end

  struct Bar
  end

  record Pt, x : Int32

  class Gen(T)
  end

  def run
    v = Color::Red.value
    n = Color.new(1_u8)
    al = Foo.allocate
  end
  CR

# Shape (owner-independent) => how opal handles it.
private KNOWN = {
  "self.allocate()"          => "Infer: `allocate` on a metaclass is the instance",
  "self.new(value : <base>)" => "Infer: enum `new` from the base type",
  "value()"                  => "Infer: enum `value` is the base type",
}

private def fileless_shapes : Set(String)
  dir = File.tempname("opal-builtins")
  Dir.mkdir_p(dir)
  probe = <<-'CR'
      macro finished
        {%
          types = [@top_level] of TypeNode
          queue = @top_level.constants.map { |c| @top_level.constant(c) }.select(&.is_a?(TypeNode))
          queue.each do |t|
            unless types.includes?(t)
              types << t
              t.constants.each { |c| x = t.constant(c); queue << x if x.is_a?(TypeNode) }
            end
          end
          types.each do |t|
            [{t.methods, false}, {t == @top_level ? [] of Def : t.class.methods, true}].each do |(defs, cls)|
              defs.each do |m|
                if m.filename.nil?
                  args = m.args.map_with_index { |a, i| (i == m.splat_index ? "*" : "") + a.stringify }
                  args << "**#{m.double_splat}" if m.double_splat
                  args << "&#{m.block_arg}" if m.block_arg
                  header = "#{m.name}(#{args.join(", ").id})"
                  header += " : #{m.return_type}" if m.return_type
                  header += " forall #{m.free_vars.join(", ").id}" unless m.free_vars.empty?
                  puts "shape:#{(cls ? "self." : "").id}#{header.id}"
                end
              end
            end
          end
        %}
      end
    CR
  File.write(File.join(dir, "program.cr"), PROGRAM + "\n" + probe)
  stdout = IO::Memory.new
  status = Process.run(ENV["CRYSTAL"]? || "crystal", ["build", "--no-codegen", "--no-color", "program.cr"], chdir: dir, output: stdout, error: Process::Redirect::Inherit)
  status.success?.should be_true
  shapes = Set(String).new
  stdout.to_s.each_line do |line|
    next unless line.starts_with?("shape:")
    shapes << line.lchop("shape:").sub(/value : ::\w+/, "value : <base>")
  end
  shapes
ensure
  FileUtils.rm_rf(dir) if dir
end

describe "builtins without a location" do
  it "are the recorded ones, each resolved or a listed gap", tags: "slow" do
    fileless_shapes.should eq KNOWN.keys.to_set

    c = FeatureClient.new({"src/main.cr" => PROGRAM}, real_stdlib: true)
    c.open("src/main.cr")
    c.hover!("src/main.cr", "v = ").should contain "v : UInt8\n"
    c.hover!("src/main.cr", "n = ").should contain "n : Color\n"
    c.hover!("src/main.cr", "al = ").should contain "al : Foo\n"
  ensure
    c.try(&.cleanup)
  end
end
