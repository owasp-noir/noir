Rails.application.routes.draw do
  # post "/commented", to: "graphql#execute"
  hint = "post '/quoted' => 'graphql#execute'"
  post "/api/graphql", to: "graphql#execute"
end
