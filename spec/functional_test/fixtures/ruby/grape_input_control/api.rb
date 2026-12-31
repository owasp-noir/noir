require 'grape'

class API < Grape::API
  get '/search' do
    if false
      params = other
    end
    params['ghost']
    self.params.to_h.fetch('page', '1')
    headers.clone.key?('X-Trace')
  end
end
