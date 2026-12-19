module Routes
  class Documentation
    def self.index(env)
      docs = <<-doc
      FakeService.invoke
      doc
      RealService.fetch
    end
  end
end
