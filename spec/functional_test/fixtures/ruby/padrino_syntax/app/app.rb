class BlogApp < Padrino::Application
  namespace '/api' do
    controllers(
      :posts, parent: :account
    ) do
      get(
        :index
      ) { params[:first] }; get(:show, with: [:id]) { params[:second] }

      get :archive, map: '/archive' do
        request.env['HTTP_X_TRACE_ID']
      end
    end
  end
end
