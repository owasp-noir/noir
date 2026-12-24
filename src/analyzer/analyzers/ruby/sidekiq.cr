require "../../engines/ruby_engine"
require "../../engines/message_consumer_support"
require "../../../miniparsers/sidekiq_extractor"

module Analyzer::Ruby
  class Sidekiq < RubyEngine
    include MessageConsumerSupport
    analyzer_for "ruby_sidekiq"

    def analyze
      ordered_scan_files(get_files_by_extension(".rb")) do |path|
        next if RubyEngine.ruby_test_path?(base_relative_path(path))
        source = read_file_content(path)
        next unless source.includes?("Sidekiq::")
        Noir::SidekiqExtractor.extract(source).map do |job|
          message_consumer("sidekiq", job.queue, job.resolved, path, job.line, job.params, handler: job.handler)
        end
      end.each { |endpoints| @result.concat(endpoints) }
      @result
    end
  end
end
