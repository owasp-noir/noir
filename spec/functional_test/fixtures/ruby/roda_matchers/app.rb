require 'roda'

class Api < Roda
  route do |req|
    req.on %w[users groups], Integer do |kind, id|
      req.get 'details' do
        req.GET[:page]
        req.env['HTTP_X_TOKEN']
        req.cookies.fetch(:sid)
      end
    end
    req.on 'api', method: :post do
      req.get('impossible') {}
      req.post 'save', ['draft', true] do
        req.POST[:source]
        doc = JSON.parse(req.body.read)
        doc.fetch_values('title', 'author')
      end
    end
    rows.each { |req| req.get('fake') {} }
    req.get 'items', Integer do |params|
      params[:ghost]
      req.params[:real]
    end
  end
end
