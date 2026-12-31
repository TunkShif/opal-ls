class MathDemo
  def self.double(n : Int32) : Int32
    n * 2
  end
end

result = MathDemo.double("not a number")
puts result
