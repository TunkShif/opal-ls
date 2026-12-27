require "./peer"

private class SameName
  def tag : String
    "app"
  end
end

private alias SameAlias = SameName

private struct LocalPoint
  getter x : Int32 = 1
end

private SHARED_CONST = "app_const"
private LOCAL_CONST = 20

private def dup_top_fn : String
  "app_fn"
end

private def pub_shadow_fn : Int32
  42
end

private def local_top_fn : String
  "local"
end

private macro dup_top_mac
  "app_mac"
end

private macro local_top_mac
  99
end

class Service
  private def initialize
  end

  private def self.secret_class_work : Int32
    7
  end

  private macro secret_mac
    "macro_val"
  end

  private def secret_work : String
    "secret"
  end

  def public_work : String
    "public"
  end

  def self.build : Service
    _ = self.secret_class_work
    # scratch_class
    self.new
  end

  def run(other : Service) : String
    res1 = self.secret_work
    # ^ hover:String
    #           ^ def:src/app.cr:50
    res2 = secret_mac
    # ^ hover:String
    #      ^ def:src/app.cr:46
    # scratch_inst
    "#{res1} #{res2} #{other.public_work}"
  end
end

class SubService < Service
  def run_sub : String
    sub_s = self.secret_work
    # ^ hover:String
    #            ^ def:src/app.cr:50
    sub_m = secret_mac
    # ^ hover:String
    #       ^ def:src/app.cr:46
    "#{sub_s} #{sub_m}"
  end
end

module Vault
  private class SecretRecord
    def code : Int32
      5
    end
  end

  private SECRET_KEY = "vault_key"

  class PublicRecord
  end

  def read_vault : {Int32, String}
    record = SecretRecord.new
    # ^ hover:Vault::SecretRecord
    #        ^ def:src/app.cr:89
    key_val = SECRET_KEY
    # ^ hover:String
    #         ^ def:src/app.cr:95
    # scratch_vault
    {record.code, key_val}
  end
end

class VaultClient
  include Vault

  def read_sub : {Int32, String}
    record = SecretRecord.new
    # ^ hover:Vault::SecretRecord
    #        ^ def:src/app.cr:89
    key_val = SECRET_KEY
    # ^ hover:String
    #         ^ def:src/app.cr:95
    # scratch_client
    {record.code, key_val}
  end
end

def exercise_top : Nil
  helper = SameName.new
  # ^ hover:SameName
  #        ^ def:src/app.cr:3
  aliased = SameAlias.new
  #         ^ def:src/app.cr:9
  tag_v = helper.tag
  # ^ hover:String
  #              ^ def:src/app.cr:4
  shared_c = SHARED_CONST
  # ^ hover:String
  #          ^ def:src/app.cr:15
  local_c = LOCAL_CONST
  # ^ hover:Int32
  #         ^ def:src/app.cr:16
  fn_dup = dup_top_fn
  # ^ hover:String
  #        ^ def:src/app.cr:18
  fn_pub = pub_shadow_fn
  # ^ hover:Int32
  #        ^ def:src/app.cr:22
  fn_loc = local_top_fn
  # ^ hover:String
  #        ^ def:src/app.cr:26
  mac_dup = dup_top_mac
  # ^ hover:String
  #         ^ def:src/app.cr:30
  mac_loc = local_top_mac
  # ^ hover:Int32
  #         ^ def:src/app.cr:34
  # scratch_top
  _ = {aliased, tag_v, shared_c, local_c, fn_dup, fn_pub, fn_loc, mac_dup, mac_loc, LocalPoint.new}
end

svc = Service.build
_ = {svc.run(svc), SubService.build.run_sub, VaultClient.new.read_vault, VaultClient.new.read_sub, exercise_top}
