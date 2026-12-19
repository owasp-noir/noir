module Routes
  class Documentation
    def self.index(env)
      RealService.fetch
    end
  end
end
