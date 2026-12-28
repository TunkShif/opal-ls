require "../spec_helper"
require "../support/prelude"

include Opal

private def build_map(src : String) : Semantics::DefMap
  map = Semantics::DefMap.new
  Syntax::Parser.with_tree(PRELUDE) do |tree|
    map.add_file(FileId.new(0_u32), Items::Lower.lower(tree))
  end
  Syntax::Parser.with_tree(src) do |tree|
    map.add_file(FileId.new(1_u32), Items::Lower.lower(tree))
  end
  map
end

describe Types::Constructors do
  # Regression coverage for #92.
  it "tracks protected visibility and visibility owners across inherited and generic constructors" do
    map = build_map(<<-CR)
      module App
        class Plain
          def initialize(@x : Int32)
          end
        end

        class DefaultNew
        end

        class ProtectedInit
          protected def initialize(@x : Int32)
          end
        end

        class PrivateInit
          private def initialize(@x : Int32)
          end
        end

        class ProtectedCustomNew
          protected def self.new
            allocate
          end
        end

        class GenericBase(T)
          protected def initialize(@x : T)
          end
        end
      end

      module MixinInit
        protected def initialize
        end
      end

      class NonGenericSub < App::ProtectedInit
      end

      class GenericSub(T) < App::ProtectedInit
      end

      class SubOfGeneric < App::GenericBase(Int32)
      end

      class MixinHost
        include MixinInit
      end
      CR

    plain = map.lookup_path("App::Plain").not_nil!
    default_new = map.lookup_path("App::DefaultNew").not_nil!
    prot_init = map.lookup_path("App::ProtectedInit").not_nil!
    priv_init = map.lookup_path("App::PrivateInit").not_nil!
    prot_custom = map.lookup_path("App::ProtectedCustomNew").not_nil!
    non_gen_sub = map.lookup_path("NonGenericSub").not_nil!
    gen_sub = map.lookup_path("GenericSub").not_nil!
    sub_of_gen = map.lookup_path("SubOfGeneric").not_nil!
    mixin_init = map.lookup_path("MixinInit").not_nil!
    mixin_host = map.lookup_path("MixinHost").not_nil!

    Types::Constructors.of(map, plain).first.protected?.should be_false
    Types::Constructors.of(map, default_new).first.protected?.should be_false
    Types::Constructors.of(map, priv_init).first.protected?.should be_false
    Types::Constructors.of(map, priv_init).first.private?.should be_true

    c_prot = Types::Constructors.of(map, prot_init).first
    c_prot.protected?.should be_true
    c_prot.visibility_owner(map, prot_init).should eq prot_init

    c_custom = Types::Constructors.of(map, prot_custom).first
    c_custom.protected?.should be_true
    c_custom.generated?.should be_false
    c_custom.visibility_owner(map, prot_custom).should eq prot_custom

    # Non-generic subclass inherits `new` owned by App::ProtectedInit.
    c_sub = Types::Constructors.of(map, non_gen_sub).first
    c_sub.protected?.should be_true
    c_sub.owner.should eq prot_init
    c_sub.visibility_owner(map, non_gen_sub).should eq prot_init

    # Generic subclass (and subclass of generic class) copies `new` onto itself.
    c_gen = Types::Constructors.of(map, gen_sub).first
    c_gen.protected?.should be_true
    c_gen.owner.should eq prot_init
    c_gen.visibility_owner(map, gen_sub).should eq gen_sub

    c_sub_gen = Types::Constructors.of(map, sub_of_gen).first
    c_sub_gen.protected?.should be_true
    c_sub_gen.visibility_owner(map, sub_of_gen).should eq sub_of_gen

    # Included module initializer keeps the module as its visibility owner.
    c_mix = Types::Constructors.of(map, mixin_host).first
    c_mix.protected?.should be_true
    c_mix.visibility_owner(map, mixin_host).should eq mixin_init
  end
end
