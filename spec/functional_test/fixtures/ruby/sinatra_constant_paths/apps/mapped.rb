class NestedMapApp < Sinatra::Base
  get('/nested') { 'ok' }
end

class InterpolatedMapApp < Sinatra::Base
  get('/interpolated') { 'ok' }
end

class UrlMapApp < Sinatra::Base
  get('/urlmap') { 'ok' }
end

class LiteralUrlMapApp < Sinatra::Base
  get('/urlmap') { 'ok' }
end

class EnvMapApp < Sinatra::Base
  get('/env') { 'ok' }
end

class AliasedApp < Sinatra::Base
  get('/aliased') { 'ok' }
end

class RootApp < Sinatra::Base
  get('/root') { 'ok' }
end

module Admin
  class Panel < Sinatra::Base
    get('/admin-panel') { 'ok' }
  end
end

module Public
  class Panel < Sinatra::Base
    get('/public-panel') { 'ok' }
  end
end

class HostedApp < Sinatra::Base
  get('/h') { 'ok' }
end

class HostedLiteralApp < Sinatra::Base
  get('/h') { 'ok' }
end

# config.ru maps these by their short names.
module Shop
  class CartApp < Sinatra::Base
    get('/cart') { 'ok' }
  end

  class LiteralCartApp < Sinatra::Base
    get('/cart') { 'ok' }
  end
end

module Local
  class Web < Sinatra::Base
    get('/web') { 'ok' }
  end
end
