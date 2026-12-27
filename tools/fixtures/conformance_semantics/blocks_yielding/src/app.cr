class Builder
  getter items = [] of String

  def add(item : String) : Nil
    @items << item
  end

  def self.build(&) : Array(String)
    b = new
    with b yield
    b.items
  end
end

def map_num(n : Int32, &block : Int32 -> String) : String
  yield n
end

def with_pair(&)
  yield 10, "ok"
end

def run_blocks(arr : Array(Int32) | Array(String)) : String
  mapped = map_num(3) { |v| v.to_s }
  # ^ hover:String
  #                      ^ hover:Int32

  pair_res = with_pair do |num, label|
    # ^ hover:String
    #                      ^ hover:Int32
    #                           ^ hover:String
    "#{label}:#{num}"
  end

  proc_fn = ->(x : Int32) { x * 2 }
  # ^ hover:"Proc(Int32, Int32)"
  doubled = proc_fn.call(5)
  # ^ hover:Int32

  arr.each do |elem|
    elem_str = elem.to_s
    # ^ hover:String
    #          ^ hover:"Int32 | String"
    elem_str
  end

  built = Builder.build do
  # ^ hover:Array(String)
    add("one")
    # ^ def:src/app.cr:4
  end

  "#{mapped} #{pair_res} #{doubled} #{built.size}"
end

run_blocks([1, 2])
run_blocks(["a", "b"])

class ItemRepo
  def all_items : Array(String)
    ["a", "b"]
  end
end

def run_shorthand_chains(opt_text : String?, opt_repo : ItemRepo?) : Nil
  span = opt_text.try(&.to_i?).try &.seconds
  # ^ hover:Time::Span?
  all = opt_repo.try(&.all_items)
  # ^ hover:"Array(String)?"
  _ = {span, all}
end

run_shorthand_chains("5", ItemRepo.new)

class HookConfig
  property hook

  def hook(&@hook : Int32 ->)
  end
end

def run_hook_config(cfg : HookConfig) : Nil
  hook_fn = cfg.hook
  # ^ hover:"Proc(Int32, Nil)?"
  cfg.hook.try &.call(1)
  _ = hook_fn
end

hc = HookConfig.new
hc.hook { |n| _ = n }
run_hook_config(hc)

# Union receiver block-arg joining across stdlib Hash, Array, Nilable, and custom yields (#5; Refs #93).
class YieldSourceA
  def each_pair(&)
    yield 1, "a"
  end

  def with_ctx(&)
    with self yield
  end

  def tag : Int32
    1
  end
end

class YieldSourceB
  def each_pair(&)
    yield 2.0, :b
  end

  def with_ctx(&)
    with self yield
  end

  def tag : String
    "b"
  end
end

def run_union_blocks(
  hs : Hash(String, Int32) | Hash(String, Bool),
  arr : Array(Int32) | Array(String),
  src : YieldSourceA | YieldSourceB,
  opt : Int32?,
) : Nil
  hs.each do |hk, hv|
    #         ^ hover:String
    #             ^ hover:"Bool | Int32"
    _ = {hk, hv}
  end

  hs.each do |hkv|
    #         ^ hover:"Tuple(String, Bool | Int32)"
    _ = hkv
  end

  short_mapped = arr.map(&.to_s)
  # ^ hover:Array(String)

  src.each_pair do |first_p, second_p|
    #               ^ hover:"Float64 | Int32"
    #                        ^ hover:"String | Symbol"
    _ = {first_p, second_p}
  end

  src.with_ctx do
    ctx_tag = tag
    # ^ hover:"Int32 | String"
    _ = ctx_tag
  end

  opt.tap do |t_val|
    #         ^ hover:Int32?
    _ = t_val
  end

  _ = short_mapped
end

run_union_blocks({"a" => 1}, [1], YieldSourceA.new, 1)
run_union_blocks({"a" => true}, ["a"], YieldSourceB.new, nil)
