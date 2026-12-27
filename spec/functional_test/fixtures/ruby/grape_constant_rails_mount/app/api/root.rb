module Api
  class Users < Grape::API
    RES = 'users'
    resource(RES) { get { 1 } }
  end

  class Root < Grape::API
    VER = 'v1'
    version VER, using: :path
    mount Api::Users
  end
end
