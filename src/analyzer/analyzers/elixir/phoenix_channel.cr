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
  # Line-scan analyzer. Socket topic mappings and channel modules can live in
  # different source files, so gather both before joining them by module name.
  class PhoenixChannel < Analyzer
    analyzer_for "elixir_phoenix_channel"

    alias TopicKey = Tuple(String, String)

    # `channel "room:*", RoomChannel` / `channel "room:" <> _, MyApp.RoomChannel`
    # and the `mix format` paren form `channel("room:*", RoomChannel)`, which
    # `mix format` also spreads over several lines past 98 columns:
    # `channel(\n  "room:*",\n  MyApp.RoomChannel\n)`. Run over the whole
    # file (`/m` anchors `^` at each line start); only the keyword has to
    # start its line.
    CHANNEL_DECL = /^[ \t]*channel\s*\(?\s*["']([^"']+)["'](\s*<>\s*[^,\n]+)?\s*,\s*([\w.]+)/m

    # `defmodule MyAppWeb.RoomChannel do`.
    DEFMODULE = /^\s*defmodule\s+([\w.]+)\s+do\b/

    # Only a named def handle_in clause contributes an event. Calls, comments,
    # documentation, and catch-all clauses are not endpoint declarations.
    HANDLE_IN = /^\s*def\s+handle_in\s*\(?\s*["']([^"']+)["']/

    # A channel module opts into the behaviour with one of these.
    CHANNEL_USE          = /^\s*use\s*\(?\s*Phoenix\.Channel\b|^\s*use\s*\(?\s*[A-Z][\w.]*\s*,\s*:channel\b/
    CHANNEL_USE_EVIDENCE = /\buse\s*\(?\s*(?:Phoenix\.Channel\b|[A-Z][\w.]*\s*,\s*:channel\b)/
    SOCKET_USE_EVIDENCE  = /^[ \t]*use\s*\(?\s*(?:Phoenix\.Socket\b|[A-Z][\w.]*\s*,\s*:socket\b)/m

    @mix_dirs = [] of String

    private class ModuleState
      getter full_name : String
      getter depth : Int32
      getter path : String
      getter line : Int32
      getter events : Array(Tuple(String, Int32))
      getter seen : Set(String)
      property? channel : Bool

      def initialize(@full_name : String, @depth : Int32, @path : String, @line : Int32)
        @events = [] of Tuple(String, Int32)
        @seen = Set(String).new
        @channel = false
      end

      def add_event(event : String, line : Int32) : Nil
        unless @seen.includes?(event)
          @seen << event
          @events << {event, line}
        end
      end
    end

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
        if content.includes?("channel")
          source = if content.includes?("\"\"\"") || content.includes?("'''")
                     topic_source(content)
                   else
                     content
                   end
          if source.matches?(SOCKET_USE_EVIDENCE)
            source.scan(CHANNEL_DECL) do |m|
              topic = m[2]? ? "#{m[1]}*" : m[1]
              declared_topics = file_topics[{root, m[3]}]
              declared_topics << topic unless declared_topics.includes?(topic)
            end
          end
        end
        if content.matches?(CHANNEL_USE_EVIDENCE)
          collect_modules(content, path, root, file_modules)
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

    # Socket examples in docstrings are not declarations. Keep line breaks so
    # CHANNEL_DECL can still match formatted multi-line calls. Comment lines
    # cannot match its line-anchored pattern and need no filtering pass.
    private def topic_source(content : String) : String
      source = String::Builder.new(content.bytesize)
      in_triple_double = false
      in_triple_single = false

      content.each_line do |line|
        if in_triple_double
          line.scan("\"\"\"") { in_triple_double = !in_triple_double }
          source << '\n'
          next
        end
        if in_triple_single
          line.scan("'''") { in_triple_single = !in_triple_single }
          source << '\n'
          next
        end

        code = Noir::LineComment.strip(line, '#')
        if code.includes?("\"\"\"")
          code.scan("\"\"\"") { in_triple_double = !in_triple_double }
          source << '\n'
          next
        end
        if code.includes?("'''")
          code.scan("'''") { in_triple_single = !in_triple_single }
          source << '\n'
          next
        end

        # `code` detects doc delimiters; retain the original line so hashes in
        # valid topic strings are not mistaken for comments.
        source << line
        source << '\n'
      end

      source.to_s
    end

    private def mix_project_root(path : String) : String
      expanded = Noir::PathScope.expand(path)
      @mix_dirs.each do |dir|
        return dir if Noir::PathScope.under_normalized_root?(expanded, dir)
      end
      configured_base_for(path)
    end

    private def collect_modules(content : String, path : String, mix_root : String, modules : Array(ChannelModule))
      lines = content.lines
      module_stack = [] of ModuleState
      collected = [] of ChannelModule
      depth = 0
      in_triple_double = false
      in_triple_single = false
      lines.each_with_index do |line, index|
        if line.includes?("\"\"\"")
          line.scan("\"\"\"") { in_triple_double = !in_triple_double }
          next
        end
        if line.includes?("'''")
          line.scan("'''") { in_triple_single = !in_triple_single }
          next
        end
        next if in_triple_double || in_triple_single

        code = Noir::LineComment.strip(line, '#').strip
        next if code.empty?

        if m = code.match(DEFMODULE)
          depth += ElixirEngine.block_depth_delta(code)
          module_stack << ModuleState.new(m[1], depth, path, index + 1) if depth > 0
          next
        end

        if current = module_stack.last?
          if code.matches?(CHANNEL_USE)
            current.channel = true
          elsif current.channel?
            if m = code.match(HANDLE_IN)
              current.add_event(m[1], index + 1)
            end
          end
        end

        depth += ElixirEngine.block_depth_delta(code)
        while (current = module_stack.last?) && depth < current.depth
          module_stack.pop
          if current.channel?
            collected << ChannelModule.new(current.full_name, mix_root, current.events, current.path, current.line)
          end
        end
      end

      module_stack.each do |current|
        if current.channel?
          collected << ChannelModule.new(current.full_name, mix_root, current.events, current.path, current.line)
        end
      end
      collected.sort_by!(&.line)
      modules.concat(collected)
    end

    # The topic a socket mapped to `mod`: the declared name equal to its
    # full name, else one that is a dotted suffix of it (an `alias`ed
    # `Channels.RoomChannel` or bare `RoomChannel`). A suffix must identify
    # exactly one scanned module; otherwise the topic is ambiguous.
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
