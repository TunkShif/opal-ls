# Low-level Crystal memory, C ABI interop, bit intrinsics,
# and Box(T) trampoline idioms.
# Pattern credit: sol-vin/wavellite (https://github.com/sol-vin/wavellite, MIT).

lib LibNativeMath
  union FloatBits
    flt : Float32
    raw : UInt32
  end

  @[Extern]
  struct WeightedKey
    id : Int32
    score : Float64
  end

  fun hypot(x : Float64, y : Float64) : Float64
  fun qsort(base : Void*, nmemb : LibC::SizeT, size : LibC::SizeT, compar : (Void*, Void* -> Int32)) : Void
end

alias StepHook = (Int32, Void*) -> Nil

class RingBuf(T)
  getter size : Int32 = 0

  def initialize(capacity : Int32)
    @cap = capacity
    @mask = capacity - 1
    @buf = Pointer(T).malloc(capacity)
    @head = 0
    @tail = 0
  end

  def push(val : T) : Bool
    return false if @size == @cap
    @buf[@head & @mask] = val
    @head &+= 1
    @size += 1
    true
  end

  def shift? : T?
    return nil if @size == 0
    val = @buf[@tail & @mask]
    @tail &+= 1
    @size -= 1
    val
  end
end

def run_driver(steps : Int32, hook : StepHook, ctx : Void*) : Nil
  steps.times { |idx| hook.call(idx, ctx) }
end

def exercise_lowlevel : Nil
  # 1. IO::ByteFormat + Bytes (Slice(UInt8))
  buf = IO::Memory.new
  IO::ByteFormat::BigEndian.encode(0x504B_5431_u32, buf)
  packet_bytes : Bytes = buf.to_slice
  # ^ hover:Slice(UInt8)
  magic = IO::ByteFormat::BigEndian.decode(UInt32, packet_bytes)
  # ^ hover:UInt32

  # 2. StaticArray(T, N) + Pointer(T)
  fixed = StaticArray[10, 20, 30, 40]
  # ^ hover:"StaticArray(Int32, 4)"
  raw_ptr = fixed.to_unsafe
  # ^ hover:Pointer(Int32)

  # 3. Bit intrinsics + wrapping arithmetic
  word = 0x00F0_A5C0_u32
  bit_count = word.popcount
  # ^ hover:Int32
  wrapped = UInt8::MAX &+ 1_u8
  # ^ hover:UInt8

  # 4. C union + @[Extern] struct + fun
  bits = LibNativeMath::FloatBits.new
  bits.flt = -12.5_f32
  raw_bits = bits.raw
  # ^ hover:UInt32
  pair = LibNativeMath::WeightedKey.new(id: 1, score: 4.5)
  pair_score = pair.score
  # ^ hover:Float64
  hyp = LibNativeMath.hypot(3.0, 4.0)
  # ^ hover:Float64
  #                   ^ def:src/app.cr:17

  # 5. Box(T) Void* trampoline + Pointer(T) ring buffer
  handler = ->(step : Int32) : Int32 { step * 2 }
  boxed = Box.box(handler)
  # ^ hover:Pointer(Void)
  trampoline : StepHook = ->(step : Int32, data : Void*) {
    unboxed = Box(typeof(handler)).unbox(data)
    unboxed.call(step)
    nil
  }
  run_driver(2, trampoline, boxed)

  ring = RingBuf(Int32).new(4)
  pushed = ring.push(42)
  # ^ hover:Bool
  popped = ring.shift?
  # ^ hover:Int32?

  # scratch_completion
  _ = {magic, raw_ptr, bit_count, wrapped, raw_bits, pair_score, hyp, pushed, popped}
end

exercise_lowlevel

# `typeof(...)` inside type expressions with real stdlib types (#26; Refs #93).
class TypeOfItem
  def pick : Int32
    7
  end
end

def exercise_typeof_type_exprs(raw : Int32 | String) : Nil
  item = TypeOfItem.new
  items = [item]
  arr_call = Array(typeof(items.first.pick)).new
  # ^ hover:Array(Int32)
  #                                   ^ def:src/app.cr:114
  arr_multi = Array(typeof(1, "a")).new
  # ^ hover:"Array(Int32 | String)"
  arr_nilable = [] of typeof(item)?
  # ^ hover:Array(TypeOfItem?)
  hash_both = {} of typeof("k") => typeof(item.pick)
  # ^ hover:"Hash(String, Int32)"
  made = typeof(item).new
  # ^ hover:TypeOfItem
  narrowed = raw.is_a?(typeof(item.pick)) ? raw : 0
  # ^ hover:Int32
  _ = {arr_call, arr_multi, arr_nilable, hash_both, made, narrowed}
end

exercise_typeof_type_exprs(1)

# Numeric generic arguments, T[N] shorthand, and StaticArray methods (#81).
STATIC_LEN = 8

def exercise_static_array_generics : Nil
  fixed = StaticArray[10, 20, 30, 40]
  fixed_new = StaticArray(Int32, 4).new(0)
  # ^ hover:"StaticArray(Int32, 4)"
  fixed_map = fixed.map(&.to_s)
  # ^ hover:"StaticArray(String, 4)"
  fixed_shorthand = uninitialized UInt8[STATIC_LEN]
  # ^ hover:"StaticArray(UInt8, 8)"
  fixed_sz = fixed.size
  # ^ hover:Int32
  _ = {fixed_new, fixed_map, fixed_shorthand, fixed_sz}
end

exercise_static_array_generics
