private class PeerOnly
end

private class SameName
  def only_in_peer : Int32
    1
  end

  def tag : Int32
    10
  end
end

private PEER_CONST = 1
private SHARED_CONST = 10

private def peer_top_fn : Int32
  1
end

private def dup_top_fn : Int32
  2
end

def pub_shadow_fn : Bool
  true
end

private macro peer_top_mac
  1
end

private macro dup_top_mac
  1
end

_ = {PeerOnly.new, SameName.new.only_in_peer, PEER_CONST, SHARED_CONST, peer_top_fn, dup_top_fn, peer_top_mac, dup_top_mac}
