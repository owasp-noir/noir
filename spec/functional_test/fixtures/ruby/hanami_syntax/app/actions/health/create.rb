class Health::Create < Hanami::Action
  params do
    required :name
  end

  def handle(request, response)
    request.params[:name]
  end
end
