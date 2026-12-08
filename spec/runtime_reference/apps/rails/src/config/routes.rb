Rails.application.routes.draw do
  namespace :api do
    resources :books, only: [:index, :show, :update] do
      post :reserve, on: :member
    end
  end
end
