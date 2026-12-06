Rails.application.routes.draw do
  resources :posts, only: [:index]

  mount Blorgh::Engine, at: "/engine"
  mount Shop::Engine => "/store"
  namespace :ops do
    mount Audit::Engine, at: "/audit"
  end
  mount Legacy::Engine, as: "legacy", at: "/old"
  mount Tally::Engine, at: "/t1"
  mount Tally::Engine, at: "/t2", as: "tally_two"
  mount Inner::Engine, at: "/inner"
end
