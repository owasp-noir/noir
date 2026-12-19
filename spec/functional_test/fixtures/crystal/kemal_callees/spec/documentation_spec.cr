module Routes
  class Documentation
    def self.index(env)
      SpecOnlyService.invoke
    end
  end
end
