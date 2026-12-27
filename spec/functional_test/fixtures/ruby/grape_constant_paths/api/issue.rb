require 'grape'

module Paths
  ADMIN = 'backoffice/admin'
end

class API < Grape::API
  PREFIX = 'api/v2'

  namespace PREFIX do
    get('status') { 'ok' }
  end

  namespace Paths::ADMIN do
    get('stats') { 'ok' }
  end

  # Literal neighbours keep working.
  namespace :plain do
    get('literal') { 'ok' }
  end
end
