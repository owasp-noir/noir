class Routes < Hanami::Routes
  define do
    namespace(
      'v1'
    ) { get('/status', to: 'health.show'); post('/status', to: 'health.create') }
    slice :shop, at: '/' do
      resources(
        :cafes, only: [:show]
      ) { resources :reviews, only: %i[new create] }
    end
  end
end
