Rails.application.routes.draw do
  # mount ActionCable.server => "/commented"
  hint = "mount ActionCable.server => '/quoted'"
  mount ActionCable.server => "/cable"
  mount ActionCable.server => "/events"
end
