require 'padrino-core'
require 'json'

class App < Padrino::Application
  post :create, map: '/payload' do
    fields = params
    fields[:page]
    data = JSON.parse(request.body.read)
    data.fetch(:name)
  end

  post :shadowed, map: '/shadowed' do |params, request|
    fields = params
    fields&.[](:ghost)
    request && JSON.parse(request.body.read)[:ghost]
    cookies[:sid]
    params()[:lang]
    JSON.parse(self.request.body.read)['entry']
  end
end
