class PingApp < Sinatra::Base
  PING = '/ping'
  get PING do
    'ok'
  end
end
