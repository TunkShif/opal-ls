# Unified enum member and predicate registration across source, macros, and stdlib Errno (#103).

enum CustomCode : UInt8
  {% begin %}
    Ready
  {% end %}
  {% for name in %w(InProgress E2Big) %}
    {{ name.id }}
  {% end %}
  {{ "Done = 10\nFailed = 11".id }}

  def ready?
    previous_def
  end
end

@[::Flags]
enum AccessMask : UInt8
  {% for flag in %w(Read Write Exec) %}
    {{ flag.id }}
  {% end %}
end

macro define_flags_enum(name, *members)
  @[Flags]
  enum {{ name.id }}
    {% for m in members %}
      {{ m.id }}
    {% end %}
  end
end

define_flags_enum(MacroFlags, Alpha, Beta)

lib EnumDemoLib
  @[Flags]
  enum NativeMask
    BitA = 1
    BitB = 2
  end
end

def exercise_enums(code : CustomCode, mask : AccessMask, err : Errno)
  is_ready = code.ready?
  # ^ hover:Bool
  #               ^ hover:CustomCode#ready?

  is_in_prog = code.in_progress?
  # ^ hover:Bool
  #                 ^ hover:CustomCode#in_progress?

  is_e2big = code.e2_big?
  # ^ hover:Bool

  is_done = code.done?
  # ^ hover:Bool

  no_mask = AccessMask::None
  # ^ hover:AccessMask
  #                     ^ hover:AccessMask::None

  all_mask = AccessMask::All
  # ^ hover:AccessMask
  #                      ^ hover:AccessMask::All

  has_read = mask.read?
  # ^ hover:Bool

  is_empty = mask.none?
  # ^ hover:Bool

  mf = MacroFlags::Alpha
  # ^ hover:MacroFlags

  mf_ok = mf.alpha?
  # ^ hover:Bool

  mf_none = mf.none?
  # ^ hover:Bool

  lib_none = EnumDemoLib::NativeMask::None
  # ^ hover:EnumDemoLib::NativeMask

  lib_bit = lib_none.bit_a?
  # ^ hover:Bool

  enoent_val = Errno::ENOENT
  # ^ hover:Errno
  #                   ^ hover:Errno::ENOENT def:errno.cr

  is_enoent = err.enoent?
  # ^ hover:Bool
  #               ^ hover:Errno#enoent? def:errno.cr

  is_e2_big = err.e2_big?
  # ^ hover:Bool
  #               ^ hover:Errno#e2_big? def:errno.cr

  is_none = err.none?
  # ^ hover:Bool

  # scratch_enum

  {is_ready, is_in_prog, is_e2big, is_done, no_mask, all_mask, has_read, is_empty, mf_ok, mf_none, lib_bit, enoent_val, is_enoent, is_e2_big, is_none}
end

exercise_enums(CustomCode::Ready, AccessMask::Read, Errno::NONE)
