private class FileLocalHelper
  def only_in_peer : Int32
    1
  end

  def label : Int32
    42
  end
end

_ = FileLocalHelper.new.only_in_peer
