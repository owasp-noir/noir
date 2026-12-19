class Admin < Padrino::Application
  hint = "class OtherApp < Padrino::Application"
  get '/dashboard' do
    params[:range]
  end
end
