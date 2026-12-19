module Testapp
  module Actions
    module Books
      class Show < Testapp::Action
        def handle(request, response)
          hint = "request.params[:debug] params['debug'] request.headers['X-Fake'] request.cookies['fake']"
          # Headers
          authorization = request.headers['Authorization']
          
          # Cookies
          session_id = request.cookies['session_id']
        end
      end
    end
  end
end
