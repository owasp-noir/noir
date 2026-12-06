Legacy::Engine.routes.draw do
  resources :notes, only: [:index]
end
