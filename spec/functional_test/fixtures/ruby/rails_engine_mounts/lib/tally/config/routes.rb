Tally::Engine.routes.draw do
  resources :counts, only: [:index]
end
