class QuoteChannel < ApplicationCable::Channel
  def hidden
  end
  def shown
  end
  private :"hidden", :shown
  public "\x73hown"
end
