Rails.application.routes.draw do
  mount(
    ActionCable.server => '/events'
  )
end
