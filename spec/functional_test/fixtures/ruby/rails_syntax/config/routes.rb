Rails.application.routes.draw do
  scope('/api') { get('/read', to: 'items#show'); post('/write', to: 'items#create') }
  example = <<~DOC
    get '/ignored', to: 'items#show'
  DOC
end
