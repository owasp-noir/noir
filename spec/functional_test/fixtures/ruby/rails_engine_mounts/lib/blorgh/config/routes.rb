Blorgh::Engine.routes.draw do
  resources :articles, only: [:index, :show]
  get "status", to: "statuses#show"
end
