# Advanced Crystal types, stdlib macros, concurrency, and
# serialization idioms.
# Pattern credit: sol-vin/wavellite (https://github.com/sol-vin/wavellite, MIT).
require "json"
require "yaml"

# 1. Algebraic generic Result-style struct with `forall U`
struct Outcome(T, E)
  private getter payload : T | E
  getter? ok : Bool

  private def initialize(@payload : T | E, @ok : Bool)
  end

  def self.ok(val : T) : self
    new(val, true)
  end

  def self.err(err : E) : self
    new(err, false)
  end

  def map(& : T -> U) : Outcome(U, E) forall U
    if @ok
      Outcome(U, E).ok(yield @payload.as(T))
    else
      Outcome(U, E).err(@payload.as(E))
    end
  end

  def unwrap_or(fallback : T) : T
    @ok ? @payload.as(T) : fallback
  end
end

# 2. Generic Enumerable({K, V}) container
class BoundedCache(K, V)
  include Enumerable({K, V})

  def initialize(@capacity : Int32)
    @entries = Hash(K, V).new
  end

  def []=(key : K, val : V) : V
    @entries.delete(key)
    @entries[key] = val
    @entries.shift if @entries.size > @capacity
    val
  end

  def each(& : {K, V} ->) : Nil
    @entries.each { |k, v| yield({k, v}) }
  end
end

# 3. Bitwise @[Flags] enum + exhaustive `case ... in`
@[Flags]
enum AccessPerm : UInt8
  Read
  Write
  Exec
end

enum RunMode
  Fast
  Safe
end

def describe_mode(mode : RunMode) : String
  case mode
  in .fast? then "fast"
  in .safe? then "safe"
  end
end

# 4. Recursive type alias + exhaustive narrowing
alias CalcNode = Int32 | Tuple(Symbol, Array(CalcNode))

def eval_calc(node : CalcNode) : Int32
  case node
  in Int32
    node
  in Tuple(Symbol, Array(CalcNode))
    op, children = node
    vals = children.map { |sub| eval_calc(sub) }
    op == :add ? vals.sum : vals.product
  end
end

# 5. Synthesized equality/cloning, delegation, and `previous_def` reopening
class ServiceTarget
  property host : String
  property port : Int32

  def initialize(@host : String, @port : Int32)
  end

  def_equals_and_hash @host, @port
  def_clone
end

class WorkQueue
  @items = [] of String

  delegate size, empty?, first?, to: @items

  def enqueue(entry : String) : self
    @items << entry.strip
    self
  end
end

class WorkQueue
  getter total_added : Int32 = 0

  def enqueue(entry : String) : self
    @total_added += 1
    previous_def("[#{@total_added}] #{entry}")
  end
end

# 6. Phantom unit generic structs + metatype (T.class) overloads
module Dim
  struct Meters; end
  struct Seconds; end
  struct Rate; end
end

struct Measure(U)
  getter raw : Float64

  def initialize(@raw : Float64)
  end

  def +(other : Measure(U)) : Measure(U)
    Measure(U).new(@raw + other.raw)
  end
end

def compute_rate(dist : Measure(Dim::Meters), span : Measure(Dim::Seconds)) : Measure(Dim::Rate)
  Measure(Dim::Rate).new(dist.raw / span.raw)
end

def zero_for(kind : Int32.class) : Int32
  0
end

def zero_for(kind : String.class) : String
  ""
end

# 7. Dual JSON::Serializable + YAML::Serializable struct
struct ServiceManifest
  include JSON::Serializable
  include YAML::Serializable

  getter service_name : String

  @[JSON::Field(key: "maxRetries")]
  @[YAML::Field(key: "max_retries")]
  getter max_retries : Int32
end

def exercise_all : Nil
  parsed = Outcome(Int32, String).ok(8080)
  mapped = parsed.map { |port| "http://127.0.0.1:#{port}" }
  # ^ hover:"Outcome(String, String)"
  unwrapped = mapped.unwrap_or("fallback")
  # ^ hover:String

  cache = BoundedCache(String, Int32).new(4)
  cache["alpha"] = 1
  pairs = cache.to_a
  # ^ hover:"Array(Tuple(String, Int32))"

  perms = AccessPerm::Read | AccessPerm::Exec
  # ^ hover:AccessPerm
  can_read = perms.read?
  # ^ hover:Bool
  mode_label = describe_mode(RunMode::Fast)
  # ^ hover:String

  expr_tree : CalcNode = {:add, [2, 3] of CalcNode}
  calc_sum = eval_calc(expr_tree)
  # ^ hover:Int32

  target = ServiceTarget.new("127.0.0.1", 9000)
  cloned = target.clone
  # ^ hover:ServiceTarget

  queue = WorkQueue.new.enqueue("job-a")
  q_size = queue.size
  # ^ hover:Int32
  q_head = queue.first?
  # ^ hover:String?
  q_total = queue.total_added
  # ^ hover:Int32

  dist = Measure(Dim::Meters).new(100.0) + Measure(Dim::Meters).new(20.0)
  # ^ hover:"Measure(Dim::Meters)"
  rate = compute_rate(dist, Measure(Dim::Seconds).new(10.0))
  # ^ hover:"Measure(Dim::Rate)"
  zero_num = zero_for(Int32)
  # ^ hover:Int32
  zero_str = zero_for(String)
  # ^ hover:String

  chan_a = Channel(String).new(2)
  chan_b = Channel(Int32).new(2)
  chan_a.send("ready")
  selected = select
  when msg = chan_a.receive
    msg
  when num = chan_b.receive
    num.to_s
  end
  selected_val = selected
  # ^ hover:String

  manifest = ServiceManifest.from_json(%({"service_name":"api","maxRetries":3}))
  # ^ hover:ServiceManifest
  pretty = manifest.to_pretty_json
  # ^ hover:String
  from_yml = ServiceManifest.from_yaml("service_name: api\nmax_retries: 3\n")
  # ^ hover:ServiceManifest

  # scratch_completion
  _ = {unwrapped, pairs, can_read, mode_label, calc_sum, cloned, q_size, q_head, q_total, rate, zero_num, zero_str, selected, pretty, from_yml}
end

exercise_all

# Structural receivers: Tuple, NamedTuple, and Proc method dispatch, indexing, and completion (#22; Refs #93).
def exercise_structural(idx : Int32) : Nil
  tup = {1, "two"}
  tup_json = tup.to_json
  # ^ hover:String
  tup_sz = tup.size
  # ^ hover:Int32
  tup_first = tup.first
  # ^ hover:Int32
  tup_last = tup.last
  # ^ hover:String
  tup_neg = tup[-1]
  # ^ hover:String
  tup_dyn = tup[idx]
  # ^ hover:"Int32 | String"
  tup_opt = tup[0]?
  # ^ hover:Int32
  tup_oob = tup[9]?
  # ^ hover:Nil
  tup_arr = tup.to_a
  # ^ hover:"Array(Int32 | String)"
  tup.each do |tup_el|
    #          ^ hover:"Int32 | String"
    _ = tup_el
  end

  nt = {label: "ok", count: 2}
  nt_json = nt.to_json
  # ^ hover:String
  nt_sz = nt.size
  # ^ hover:Int32
  nt_keys = nt.keys
  # ^ hover:"Tuple(Symbol, Symbol)"
  nt_vals = nt.values
  # ^ hover:"Tuple(String, Int32)"
  nt_sym = nt[:label]
  # ^ hover:String
  nt_str = nt["count"]
  # ^ hover:Int32
  nt_miss = nt[:missing]?
  # ^ hover:Nil
  nt_arr = nt.to_a
  # ^ hover:"Array(Tuple(Symbol, Int32 | String))"
  nt_hash = nt.to_h
  # ^ hover:"Hash(Symbol, Int32 | String)"

  pr = ->(n : Int32, s : String) { s.size == n }
  pr_call = pr.call(2, "ok")
  # ^ hover:Bool
  pr_idx = pr[2, "ok"]
  # ^ hover:Bool
  pr_arity = pr.arity
  # ^ hover:Int32
  pr_str = pr.to_s
  # ^ hover:String
  p0 = -> { 42 }
  p0_val = p0.call
  # ^ hover:Int32

  # scratch_structural
  _ = {
    tup_json, tup_sz, tup_first, tup_last, tup_neg, tup_dyn, tup_opt, tup_oob, tup_arr,
    nt_json, nt_sz, nt_keys, nt_vals, nt_sym, nt_str, nt_miss, nt_arr, nt_hash,
    pr_call, pr_idx, pr_arity, pr_str, p0_val,
  }
end

exercise_structural(0)

# def_clone and @type.instance_vars across recursive classes and generic structs (#81).
class RecursiveTarget
  property tags : Array(String)

  def initialize(@tags : Array(String))
  end

  def_clone
end

struct GenericCloneBox(T)
  property item : T

  def initialize(@item : T)
  end

  def_clone
end

def exercise_def_clone_matrix : Nil
  rec_cloned = RecursiveTarget.new(["api"]).clone
  # ^ hover:RecursiveTarget
  gen_cloned = GenericCloneBox(Int32).new(42).clone
  # ^ hover:GenericCloneBox(Int32)
  _ = {rec_cloned, gen_cloned}
end

exercise_def_clone_matrix

# typeof(...) across type expressions, constants, procs, sizeof, isolation, and case narrowing (#26).
TYPEOF_SEED = [1]
TYPEOF_LIST = Array(typeof(TYPEOF_SEED.first)).new

def typeof_proc_helper(n : Int32, s : String) : Bool
  s.size == n
end

def exercise_typeof_matrix(val : Int32 | String | Bool) : Int32
  num = 1
  str = "ok"
  spaced = Array(typeof (num)).new
  # ^ hover:"Array(Int32)"
  str_rparen = Array(typeof(")")).new
  # ^ hover:"Array(String)"
  mut_arr = Array(typeof(num = "mut")).new
  # ^ hover:"Array(String)"
  kept_num = num
  # ^ hover:Int32
  const_list = TYPEOF_LIST
  # ^ hover:"Array(Int32)"
  sz = sizeof(typeof(num))
  # ^ hover:Int32
  mproc = ->typeof_proc_helper(typeof(num), typeof(str))
  # ^ hover:"Proc(Int32, String, Bool)"
  lproc = ->(a : typeof(num)) : typeof(str) { a.to_s }
  # ^ hover:"Proc(Int32, String)"
  case val
  when typeof(num)
    hit_num = val
    # ^ hover:Int32
    _ = hit_num
  else
    miss_num = val
    # ^ hover:"String | Bool"
    _ = miss_num
  end
  case val
  when typeof(num) | String
    hit_union = val
    # ^ hover:"Int32 | String"
    _ = hit_union
  else
    miss_union = val
    # ^ hover:Bool
    _ = miss_union
  end
  _ = {spaced, str_rparen, mut_arr, kept_num, const_list, sz, mproc, lproc}
  num
end

exercise_typeof_matrix(1)
