require 'sinatra'

namespace(
  '/api'
) do
  get(
    '/one'
  ) { params[:first] }; post('/two') { params[:second] }

  route %i[get post], '/shared' do
    request.env['HTTP_X_TRACE_ID']
    params.fetch(
      :cursor
    )
    example = <<~DOC
      params[:not_a_field]
      get '/not_a_route' do end
    DOC
  end
end

get('/outside') { cookies[:session_id] }
namespace('/brief') { get('/inside') { params[:mini] } }
client.get('/outbound')
