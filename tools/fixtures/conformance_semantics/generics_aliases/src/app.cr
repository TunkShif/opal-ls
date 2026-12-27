require "./extra"

enum Priority
  Low  = 1
  High = 2
end

module Tagged
  def tag_name : String
    "tagged"
  end
end

class Container(T)
  include Tagged

  getter value : T

  def initialize(@value : T)
  end

  def self.wrap(v : U) : Container(U) forall U
    Container(U).new(v)
  end
end

alias StringMap = Hash(String, Int32)

def read_map(map : StringMap) : Int32
  #          ^ hover:StringMap
  entry = map["a"]
  # ^ hover:Int32
  entry
end

def run_generics : String
  box = Container.wrap(42)
  # ^ hover:Container(Int32)
  val = box.value
  # ^ hover:Int32
  desc = box.describe
  # ^ hover:String
  #          ^ def:src/extra.cr:2
  tag = box.tag_name
  # ^ hover:String
  #         ^ def:src/app.cr:9

  map = StringMap.new
  map["a"] = 1
  entry = read_map(map)
  # ^ hover:Int32

  prio = Priority::High
  # ^ hover:Priority
  is_hi = prio.high?
  # ^ hover:Bool
  raw = prio.value
  # ^ hover:Int32

  "#{val} #{desc} #{tag} #{entry} #{is_hi} #{raw}"
end

run_generics

def run_alias_literal : Int32
  lit_map = StringMap{"a" => 1}
  # ^ hover:"Hash(String, Int32)"
  lit_entry = lit_map["a"]
  # ^ hover:Int32
  lit_entry
end

module AuthHelpers(T)
  def current_user : T?
    nil
  end
end

module Queryable(T)
  def results : Array(T)
    [] of T
  end
end

class ActionUser
end

class UserFollow
  def followed_user : ActionUser
    ActionUser.new
  end
end

class UserFollowQuery
  include Queryable(UserFollow)
end

module PaginatorHelpers
  def paginate(query : Queryable(T)) : Tuple(Int32, Queryable(T)) forall T
    {1, query}
  end
end

class ShowAction
  include AuthHelpers(ActionUser)
  include PaginatorHelpers

  def run
    query = UserFollowQuery.new
    page, follows = paginate(query)
    #     ^ hover:Queryable(UserFollow)
    users = follows.results.map(&.followed_user)
    # ^ hover:Array(ActionUser)
    {page, users}
  end
end

_ = {run_alias_literal, ShowAction.new.run}

class StringKeyCache(T)
  @cache = {} of String => T

  def get(key : String)
    value = @cache.fetch(key, nil)
    # ^ hover:T?
    first = @cache.first
    # ^ hover:"Tuple(String, T)"
    {value, first}
  end
end

module ItemMixin(T)
  def first_item : T
    raise ""
  end
end

class WrappedContainer(K, V)
  include ItemMixin({K, V})
  @val : V? = nil

  def unwrap : V?
    @val
  end

  def fetch_or(default)
    unwrap || default
  end

  def each_val(&)
    if v = unwrap
      yield v
    end
  end

  def tap_val(&)
    yield if @val
  end
end

class ItemFactory(T)
  def make
    T.new
  end
end

class WrappedHolder(T)
  @box = WrappedContainer(String, T).new
  @factory = ItemFactory(ActionUser).new

  def exercise
    fetched = @box.fetch_or(nil)
    # ^ hover:T?
    first_pair = @box.first_item
    # ^ hover:"Tuple(String, T)"
    @box.each_val do |item|
      #               ^ hover:T
      copied = item
      # ^ hover:T
      _ = copied
    end
    tapped = @box.tap_val { self }
    # ^ hover:WrappedHolder(T)?
    made = @factory.make
    # ^ hover:ActionUser
    {fetched, first_pair, tapped, made}
  end
end

module BaseMixin
  def missing_u : U
    raise ""
  end
end

module SiblingMixin(U)
end

module DualMixin(T)
  def dual_val : T
    raise ""
  end
end

class DualChild
  include BaseMixin
  include SiblingMixin(Int32)
  extend BaseMixin
  extend SiblingMixin(Int32)
  include DualMixin(Int32)
  extend DualMixin(String)
end

def check_sibling_isolation
  leaked_inst = DualChild.new.missing_u
  leaked_cls = DualChild.missing_u
  inst_dual = DualChild.new.dual_val
  # ^ hover:Int32
  cls_dual = DualChild.dual_val
  # ^ hover:String
  {leaked_inst, leaked_cls, inst_dual, cls_dual}
end

class GenericBase(T)
  @x : T

  def initialize(@x : T)
  end

  def value : T
    @x
  end
end

class GenericSub(T) < GenericBase(T)
end

def inner_wrap(y : T) forall T
  [] of T
end

def outer_wrap(x : T) forall T
  inner_wrap(x)
end

def rec_id(x : T) : T forall T
  if true
    x
  else
    rec_id(x)
  end
end

def check_forall_and_inherited
  sub_inst = GenericSub.new("hi")
  # ^ hover:GenericSub(String)
  #                     ^ def:src/app.cr:227
  sub_val = sub_inst.value
  # ^ hover:String
  wrapped = outer_wrap(42)
  # ^ hover:Array(Int32)
  rec_val = rec_id(42)
  # ^ hover:Int32
  {sub_inst, sub_val, wrapped, rec_val}
end

class AliasParserCtx
  def read_alias(type : T.class, &) forall T
    v = uninitialized T
    yield v
  end
end

class GroupBox(T)
  def in_groups(filled_up_with : U = nil, &) forall U
    arr = [] of T | U
    yield arr
  end
end

class ForallYieldCaller(T, U)
  @ctx = AliasParserCtx.new
  @groups = GroupBox(T).new

  def exercise(fill : U)
    @ctx.read_alias(ForallYieldCaller(T, U)) do |alias_obj|
      #                                          ^ hover:"ForallYieldCaller(T, U)"
      got_alias = alias_obj
      # ^ hover:"ForallYieldCaller(T, U)"
      _ = got_alias
    end
    @ctx.read_alias(String) do |str_obj|
      #                         ^ hover:String
      got_str = str_obj
      # ^ hover:String
      _ = got_str
    end
    @groups.in_groups(fill) do |grp|
      #                         ^ hover:"Array(T | U)"
      got_grp = grp
      # ^ hover:"Array(T | U)"
      _ = got_grp
    end
  end
end

def pair_only(*args : *Tuple(String, Int32)) : Tuple(String, Int32)
  args
end

def pair_only(*args : *Tuple(Int32, Int32)) : Symbol
  :ints
end

def pair_only(*args : *Tuple(String, Int32, Bool)) : String
  "three"
end

def check_tuple_splats
  std_tup = Tuple.new("a", 1)
  # ^ hover:"Tuple(String, Int32)"
  pair_a = pair_only("x", 1)
  # ^ hover:"Tuple(String, Int32)"
  pair_b = pair_only(1, 2)
  # ^ hover:Symbol
  pair_c = pair_only("x", 1, true)
  # ^ hover:String
  {std_tup, pair_a, pair_b, pair_c}
end

_ = {
  StringKeyCache(Int32).new,
  WrappedHolder(Int32).new,
  check_forall_and_inherited,
  ForallYieldCaller(Int32, String).new,
  check_tuple_splats,
}
