module App
  class Health::Show < Hanami::Action
    params do
      required(:filter).hash do
        required(:name).filled(:string)
      end
      optional :page
    end

    def handle(request, response)
      request.params[:page]
      request.headers['X-Trace']
      request.headers['page']
      hint = "request.cookies['not_a_field']"
    end
  end
end
