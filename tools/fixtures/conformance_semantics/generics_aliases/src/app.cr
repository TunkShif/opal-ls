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

class WrappedHolder(T)
  @box = WrappedContainer(String, T).new

  def exercise
    fetched = @box.fetch_or(nil)
    # ^ hover:T?
    @box.each_val do |item|
      #               ^ hover:T
      copied = item
      # ^ hover:T
      _ = copied
    end
    tapped = @box.tap_val { self }
    # ^ hover:WrappedHolder(T)?
    {fetched, tapped}
  end
end

_ = {StringKeyCache(Int32).new, WrappedHolder(Int32).new}
