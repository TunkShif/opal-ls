# Native expansion of stdlib primitives.cr numeric overloads without compiler facts (#102).

def exercise_numerics(n : Int32, f : Float64, wide : Int64)
  sum_i32 = n + 2
  # ^ hover:Int32
  #           ^ hover:Int32#+ def:primitives.cr

  sum_f64 = n + f
  # ^ hover:Float64

  sum_i64 = wide + n
  # ^ hover:Int64

  wrap_add = n &+ 1
  # ^ hover:Int32

  bit_or = n | 4
  # ^ hover:Int32

  as_i64 = n.to_i64
  # ^ hover:Int64
  #          ^ def:primitives.cr

  as_f64 = n.to_f64
  # ^ hover:Float64

  as_u8 = n.to_u8!
  # ^ hover:UInt8

  ch = 65.unsafe_chr
  # ^ hover:Char
  #       ^ def:primitives.cr

  trunc = f.to_i
  # ^ hover:Int32

  cmp = n < f
  # ^ hover:Bool

  # scratch_numeric

  {sum_i32, sum_f64, sum_i64, wrap_add, bit_or, as_i64, as_f64, as_u8, ch, trunc, cmp}
end

exercise_numerics(1, 2.5, 10_i64)
