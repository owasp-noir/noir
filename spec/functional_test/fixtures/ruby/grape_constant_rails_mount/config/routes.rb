Rails.application.routes.draw do
  authenticate :user do
    mount Api::Root => '/api'
  end
end
