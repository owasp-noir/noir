Shop::Engine.routes.draw do
  resources :products, only: [:index]
  namespace :admin do
    resources :orders, only: [:index]
  end
end
