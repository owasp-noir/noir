class ChatChannel < ApplicationCable::Channel
  def subscribed
    stream_from 'chat'
  end

  def speak(data) = broadcast(data)
  private def hidden(data) = data
  def later_hidden(data) = data
  protected :later_hidden

  private
  def helper
    if true
      'ok'
    end
end

  public
  def announce(data)
    broadcast(data)
  end
  def self.singleton(data) = data
end

class OtherChannel < ActionCable::Channel::Base
  def notify(data) = data
end
