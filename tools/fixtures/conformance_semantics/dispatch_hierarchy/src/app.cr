abstract class Animal
  # Returns the animal's sound.
  abstract def speak : String

  def greet : String
    "says: #{speak}"
  end
end

class Dog < Animal
  def speak : String
    "woof"
  end

  def greet : String
    super + "!"
  end
end

class Cat < Animal
  def speak : String
    "meow"
  end
end

def announce(a : Animal) : String
  a.speak
  # ^ def:src/app.cr:3 hover:String
end

def run_all : String
  d = Dog.new
  c = Cat.new
  s1 = announce(d)
  # ^ hover:String
  #    ^ def:src/app.cr:26
  s2 = d.greet
  # ^ hover:String
  #      ^ def:src/app.cr:15
  s3 = c.speak
  # ^ hover:String
  #      ^ def:src/app.cr:21
  "#{s1} #{s2} #{s3}"
end

run_all

module Persistable
  abstract def save : Bool
end

abstract class BaseStore
  include Persistable
end

class MemoryStore < BaseStore
  def save : Bool
    true
  end
end

class VisibilityDemo
  private def render_secret : String
    "secret"
  end

  def render_public : String
    render_secret
  end

  def exercise_vis : Nil
    # scratch_vis
    _ = render_public
  end
end

_ = {MemoryStore.new.save, VisibilityDemo.new.render_public}

require "./private_peer"

private class FileLocalHelper
  def label : String
    "app"
  end
end

def exercise_file_private : String
  helper = FileLocalHelper.new
  # ^ hover:FileLocalHelper
  #        ^ def:src/app.cr:81
  tag = helper.label
  # ^ hover:String
  #            ^ def:src/app.cr:82
  # scratch_priv
  tag
end

_ = exercise_file_private

# Least-common-ancestor type combining across branches, literals, metaclasses, and rescues (#17; Refs #93).
module SharedMod
end

class ModA
  include SharedMod
end

class ModB
  include SharedMod
end

def exercise_lca(flag : Bool, opt_dog : Dog?) : Nil
  pet = flag ? Dog.new : Cat.new
  # ^ hover:Animal
  pet_cls = [Dog, Cat]
  # ^ hover:Array(Animal.class)
  pet_map = {"a" => Dog.new, "b" => Cat.new}
  # ^ hover:"Hash(String, Animal)"
  pet_arr = [] of Dog | Cat
  # ^ hover:Array(Animal)
  pet_opt = flag ? opt_dog : Cat.new
  # ^ hover:Animal?
  pet_or = opt_dog || Cat.new
  # ^ hover:Animal
  shared_mod = flag ? ModA.new : ModB.new
  # ^ hover:"ModA | ModB"
  rescued = begin
    # ^ hover:"Exception | Int32"
    1
  rescue ex : ArgumentError | KeyError
    ex
  end
  _ = {pet, pet_cls, pet_map, pet_arr, pet_opt, pet_or, shared_mod, rescued}
end

exercise_lca(true, Dog.new)

# Protected visibility across same namespace, subclass, unrelated class, top-level, and real stdlib (#92).
module ProtApp
  class Person
    protected getter hidden_tag : String = "tag"

    protected def initialize(@name : String)
    end

    protected def secret : String
      @name
    end

    protected def self.build : String
      "built"
    end

    def label : String
      @name
    end
  end

  class Peer
    def check(p : Person) : String
      # scratch_prot_peer
      "#{p.secret}:#{Person.build}:#{Person.new("ok").label}"
    end
  end
end

class SubPerson < ProtApp::Person
  def check(p : ProtApp::Person) : String
    # scratch_prot_sub
    "#{p.secret}:#{ProtApp::Person.new("sub").label}"
  end
end

class UnrelatedCaller
  def check(p : ProtApp::Person, s : String, arr : Array(Int32)) : String
    # scratch_prot_unrelated
    "#{p.label}:#{s.size}:#{arr.size}"
  end
end

protected def top_prot_helper : Int32
  1
end

def exercise_protected : String
  # scratch_prot_top
  peer = ProtApp::Peer.new
  _ = {peer, top_prot_helper}
  "ok"
end

_ = exercise_protected
