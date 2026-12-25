class Show < Hanami::Action
  def handle(request, response)
    ignored = ->(**request) { request.headers['X-Ghost'] }
    request.params.values_at(:q, :"\x70age")
    request.headers.fetch_values('X-One', 'X-Two')
  end
end
