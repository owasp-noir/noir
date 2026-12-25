require 'padrino-core'
class App < Padrino::Application
  namespace %Q{/v\u0031} do
    get %Q{/items/\x61} do
      ignored = ->(**params) { params[:ghost] }
      params.fetch_values(:q, :page)
    end
    get :show, map: %Q{/mapped/\x62} do
      params.fetch('search')
    end
  end
end
