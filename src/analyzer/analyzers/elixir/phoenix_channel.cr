require "../../../miniparsers/elixir_source_index"
require "../../../models/analyzer"
require "../../engines/elixir_engine"
require "../../../utils/line_comment"
require "../../../utils/path_scope"

module Analyzer::Elixir
  # Surfaces Phoenix Channels real-time attack surface as `ws://`
  # endpoints. A channel module (`use Phoenix.Channel` / `use MyAppWeb,
  # :channel`) handles client messages via `handle_in/3` clauses; the
  # socket module maps a topic pattern to the channel with
  # `channel "room:*", RoomChannel`. Each `handle_in` event becomes one
  # endpoint `ws://<topic>/<event>` (bare `ws://<topic>` when a channel has
  # no `handle_in` clauses), method "SEND", protocol "ws" — so the existing
  # websocket tagger tags them.
  #
  # Socket topic mappings and channel modules can live in
  # different source files, so gather both before joining them by module name.
  class PhoenixChannel < Analyzer
    analyzer_for "elixir_phoenix_channel"

    alias TopicKey = Tuple(String, String)

    TOPIC_PREFIX = /\A["']([^"']+)["']\s*<>/
    @mix_dirs = [] of String

    def analyze
      @mix_dirs = get_files_by_basename("mix.exs")
        .map { |file| Noir::PathScope.normalize_root(File.dirname(file)) }
        .uniq!
        .sort_by!(&.size)
      topics = Hash(TopicKey, Array(String)).new { |hash, key| hash[key] = [] of String }
      modules = [] of ChannelModule

      files = get_files_by_extension(".ex").reject { |path| ElixirEngine.test_path?(base_relative_path(path)) }

      # A file's topic mappings and channel modules are independent, so parse
      # them concurrently and merge in source-file order for stable results.
      per_file = ordered_parallel_analyze(files) do |path|
        root = mix_project_root(path)
        file_topics = Hash(TopicKey, Array(String)).new { |hash, key| hash[key] = [] of String }
        file_modules = [] of ChannelModule
        content = read_file_content(path)
        if content.includes?("channel") || content.includes?("Channel")
          syntax = Noir::ElixirSourceIndex.parse(content)
          syntax.calls.each do |mod|
            next unless mod.target == "defmodule" && (name = mod.value(0))
            declarations = [] of Noir::ElixirSourceIndex::Call
            syntax.each_child(mod) { |child| declarations << child }
            if uses?(declarations, "Phoenix.Socket", ":socket")
              declarations.each do |call|
                next unless call.target == "channel" && (module_name = call.value(1))
                topic = call.literal(0) || call.value(0).try(&.match(TOPIC_PREFIX)).try { |m| "#{m[1]}*" }
                next unless topic
                declared = file_topics[{root, module_name}]
                declared << topic unless declared.includes?(topic)
              end
            end
            next unless uses?(declarations, "Phoenix.Channel", ":channel")
            seen = Set(String).new
            events = [] of Tuple(String, Int32)
            declarations.each do |call|
              next unless call.target == "def"
              head = syntax.head(call) || next
              next unless head.target == "handle_in"
              event = head.literal(0) || next
              events << {event, call.row + 1} if seen.add?(event)
            end
            file_modules << ChannelModule.new(name, root, events, path, mod.row + 1)
          end
        end
        {file_topics, file_modules}
      rescue e
        logger.debug "Error analyzing Phoenix channel source #{path}: #{e}"
        nil
      end

      per_file.each do |file_topics, file_modules|
        file_topics.each do |key, declared_topics|
          topics[key].concat(declared_topics.reject { |topic| topics[key].includes?(topic) })
        end
        modules.concat(file_modules)
      end

      emit(modules, topics)
      @result
    end

    private record ChannelModule,
      full_name : String,
      mix_root : String,
      events : Array(Tuple(String, Int32)),
      path : String,
      line : Int32

    private def uses?(calls : Array(Noir::ElixirSourceIndex::Call), mod : String, kind : String) : Bool
      calls.any? { |call| call.target == "use" && (call.value(0) == mod || call.value(1) == kind) }
    end

    private def mix_project_root(path : String) : String
      expanded = Noir::PathScope.expand(path)
      @mix_dirs.each do |dir|
        return dir if Noir::PathScope.under_normalized_root?(expanded, dir)
      end
      configured_base_for(path)
    end

    private def mapped_topics(modules : Array(ChannelModule), topics : Hash(TopicKey, Array(String))) : Hash(TopicKey, Array(String))
      module_names = Hash(String, Set(String)).new { |hash, root| hash[root] = Set(String).new }
      suffixes = Hash(TopicKey, Array(String)).new { |hash, key| hash[key] = [] of String }
      modules.each do |mod|
        module_names[mod.mix_root] << mod.full_name
        suffix = ""
        mod.full_name.split('.').reverse_each do |segment|
          suffix = suffix.empty? ? segment : "#{segment}.#{suffix}"
          matches = suffixes[{mod.mix_root, suffix}]
          matches << mod.full_name unless matches.includes?(mod.full_name)
        end
      end

      resolved = Hash(TopicKey, Array(String)).new { |hash, key| hash[key] = [] of String }
      candidates = Hash(TopicKey, Array(String)).new { |hash, key| hash[key] = [] of String }
      topics.each do |key, declared_topics|
        root = key[0]
        declared = key[1]
        if module_names[root].includes?(declared)
          resolved[key].concat(declared_topics.reject { |topic| resolved[key].includes?(topic) })
          next
        end

        matches = suffixes[{root, declared}]?
        next unless matches && matches.size == 1
        candidate_key = {root, matches.first}
        candidate_topics = candidates[candidate_key] ||= [] of String
        candidate_topics.concat(declared_topics.reject { |topic| candidate_topics.includes?(topic) })
      end

      candidates.each do |module_key, matched_topics|
        if matched_topics.size == 1 && !resolved.has_key?(module_key)
          resolved[module_key] = matched_topics
        elsif !matched_topics.empty?
          resolved_topics = resolved[module_key] ||= [] of String
          resolved_topics.concat(matched_topics.reject { |topic| resolved_topics.includes?(topic) })
        end
      end
      resolved
    end

    private def emit(modules : Array(ChannelModule), topics : Hash(TopicKey, Array(String)))
      topics_by_module = mapped_topics(modules, topics)
      modules.each do |mod|
        # Skip modules no socket maps to a topic: the `*_web.ex` macro module
        # (`def channel do quote do use Phoenix.Channel …` is the behaviour
        # *definition*), orphan channels, helper modules a mapped channel
        # delegates to (`Channel.Shared`) and `use Phoenix.Channel` samples in
        # docs. A topic invented from the module name can never be joined.
        next unless mapped = topics_by_module[{mod.mix_root, mod.full_name}]?

        if mod.events.empty?
          mapped.each { |topic| @result << build_endpoint("ws://#{topic}", mod.path, mod.line) }
          next
        end

        mapped.each do |topic|
          mod.events.each do |event, line|
            @result << build_endpoint("ws://#{topic}/#{event}", mod.path, line)
          end
        end
      end
    end

    private def build_endpoint(url : String, path : String, line : Int32) : Endpoint
      ep = Endpoint.new(url, "SEND", Details.new(PathInfo.new(path, line)))
      ep.protocol = "ws"
      ep
    end
  end
end
