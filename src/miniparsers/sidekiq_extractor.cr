require "./entry_point_syntax"

module Noir::SidekiqExtractor
  extend self
  alias AST = Noir::EntryPointSyntax
  alias TS = Noir::TreeSitter

  record Job, queue : String, resolved : Bool, line : Int32, handler : String, params : Array(String)

  def extract(source : String) : Array(Job)
    jobs = [] of Job
    TS.parse_ruby(source) do |root|
      TS.walk(root) do |klass|
        next unless TS.node_type(klass) == "class" && (body = TS.field(klass, "body"))
        worker = false
        queue = "default"
        resolved = true
        perform = nil.as(LibTreeSitter::TSNode?)
        TS.each_named_child(body) do |item|
          case TS.node_type(item)
          when "call"
            next if TS.field(item, "receiver")
            case AST.field_text(item, "method", source)
            when "include"
              worker ||= AST.arguments(item).any? { |arg| TS.node_text(arg, source).lchop("::").in?("Sidekiq::Job", "Sidekiq::Worker") }
            when "sidekiq_options"
              AST.arguments(item).each do |arg|
                key = AST.field_text(arg, "key", source)
                next unless key.in?("queue", ":queue", %("queue"), %('queue'))
                value = AST.field_text(arg, "value", source)
                literal = AST.quoted(value)
                literal ||= value.lchop(':') if value.matches?(/\A:\w+\z/)
                queue = literal || value
                resolved = !literal.nil?
              end
            end
          when "method"
            perform = item if AST.field_text(item, "name", source) == "perform"
          end
        end
        next if queue.empty?
        next unless worker && (method = perform)
        params = [] of String
        TS.field(method, "parameters").try do |list|
          TS.each_named_arg(list) do |parameter|
            name = TS.node_type(parameter) == "identifier" ? TS.node_text(parameter, source) : AST.field_text(parameter, "name", source)
            params << name unless name.empty?
          end
        end
        jobs << Job.new(queue, resolved, TS.node_start_row(method) + 1, "#{AST.field_text(klass, "name", source)}#perform", params)
      end
    end
    jobs
  end
end
