Rails.application.routes.draw do
  resources :groups, only: [] do
    resources :members, only: [:index, :create] do
      collection do
        delete :destroy
        patch :update
        get :search
      end
      get :show, on: :member
      put :update, on: :member, path: "replace"
      delete "destroy", on: :collection, to: "members#purge"
    end
  end
  resource :profile, only: [] do
    patch :update
  end
end
