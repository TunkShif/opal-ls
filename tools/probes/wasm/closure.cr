record Site, x : Int32, name : String
record Node, a : Int64, b : Int64, c : Int64, name : String

@[NoInline]
def lookup(site : Site, loader : Site -> Node?)
  loader.call(site).try(&.name)
end

fun opal_probe_run : Void
  GC.init
  arg0 = "opal".to_unsafe
  Crystal.main_user_code(1, pointerof(arg0))
  name = "captured"
  loader = ->(s : Site) { s.x > 0 ? Node.new(1_i64, 2_i64, 3_i64, name) : nil }
  puts lookup(Site.new(1, "abc"), loader)
end
