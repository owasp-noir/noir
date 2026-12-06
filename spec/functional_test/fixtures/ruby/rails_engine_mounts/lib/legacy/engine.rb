module Legacy
  class Engine < ::Rails::Engine
    isolate_namespace Legacy
  end
end
