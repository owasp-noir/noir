require "../../../models/analyzer"
require "../../engines/ruby_engine"

module Analyzer::Ruby
  # Surfaces Rails Action Cable real-time attack surface as `ws://`
  # endpoints. An `ApplicationCable::Channel` subclass exposes public
  # methods the client invokes as actions (`perform("speak", ...)`) over
  # the cable connection; `mount ActionCable.server => "/cable"` mounts the
  # connection in `config/routes.rb`. Each callable action becomes one
  # endpoint `ws://<mount>/<Channel>/<action>` (bare
  # `ws://<mount>/<Channel>` when a channel has no actions), method "SEND",
  # protocol "ws" — so the existing websocket tagger tags them.
  #
  # Line-scan analyzer (Ruby house style). The cable mount lives in
  # `routes.rb` while channels live under `app/channels/`, so the mount is
  # collected across every `.rb` file first, then joined onto the channels.
  class ActionCable < RubyEngine
    analyzer_for "ruby_actioncable"

    # `class ChatChannel < ApplicationCable::Channel` (or the framework base
    # `ActionCable::Channel::Base`). The base module `class
    # ApplicationCable::Channel < ...` carries a `::` in the subclass name,
    # so `(\w+)` never matches it — the base definition is skipped.
    CHANNEL_CLASS = /^\s*class\s+(\w+)\s*<\s*(?:::)?(?:ApplicationCable::Channel|ActionCable::Channel::Base)\b/

    # `mount ActionCable.server => "/cable"`.
    CABLE_MOUNT = /\bmount\s+ActionCable\.server\s*=>\s*["']([^"']+)["']/

    # An instance method definition (Ruby CLI house-style regex).
    DEF_RE = /^\s*def\s+([a-z_]\w*[?!]?)\s*(?:[(\s]|$)/

    # Action Cable lifecycle callbacks — never client-invocable actions.
    NON_ACTION_METHODS = Set{"subscribed", "unsubscribed", "initialize"}

    # The generated `ApplicationCable::Channel` base (`class Channel <
    # ActionCable::Channel::Base`) matches CHANNEL_CLASS but is the shared
    # base, not a real channel. Real channels follow the `<Feature>Channel`
    # convention, so the bare name "Channel" is the base to skip.
    NON_CHANNEL_NAMES = Set{"Channel"}

    # Rails' default Action Cable mount path when routes.rb does not mount
    # it explicitly (a standalone cable server still serves `/cable`).
    DEFAULT_MOUNT = "cable"

    # Whole-buffer gates for the per-file loop below, one precompiled
    # matcher instead of a `String#includes?` scan per `.rb` file.
    CABLE_MOUNT_MARKER_RE = Regex.union("ActionCable.server")
    CHANNEL_MARKER_RE     = Regex.union("Channel")

    def analyze
      roots = base_paths + discover_framework_roots("config/routes.rb")
      roots.uniq!
      mounts_by_root = Hash(String, Array(String)).new { |hash, root| hash[root] = [] of String }
      channels_by_root = Hash(String, Array(ChannelInfo)).new { |hash, root| hash[root] = [] of ChannelInfo }

      # The file index is already scan-wide. Walk it once, then assign each
      # source to its deepest app root so nested Rails apps keep their own
      # Action Cable mount paths without rescanning the tree per base path.
      get_files_by_extension(".rb").each do |path|
        next if RubyEngine.ruby_test_path?(path)
        expanded_path = CodeLocator.instance.expanded_path_for(path)
        root = actioncable_root(expanded_path, roots)
        next unless root

        begin
          content = ruby_source(path)

          # `CABLE_MOUNT` cannot match without the literal
          # `ActionCable.server` in the buffer, so the cheap union gate
          # avoids route-regex work for unrelated Ruby files.
          if content_matches?(content, CABLE_MOUNT_MARKER_RE)
            content.each_line do |raw_line|
              line = Noir::RubyCalleeExtractor.strip_comment(raw_line, preserve_strings: true)
              next unless content_matches?(line, CABLE_MOUNT_MARKER_RE)

              line.scan(CABLE_MOUNT) do |m|
                next unless ruby_code_position?(line, m.begin(0))
                prefix = m[1].strip.lstrip('/')
                mounts = mounts_by_root[root]
                mounts << prefix unless mounts.includes?(prefix)
              end
            end
          end

          if content_matches?(content, CHANNEL_MARKER_RE)
            collect_channels(content, path, channels_by_root[root])
          end
        rescue e
          logger.debug "Error analyzing #{path}: #{e}"
          next
        end
      end

      channels_by_root.each do |root, channels|
        # Fall back to Rails' default mount when a channel has no explicit
        # mount in its own application.
        surface_prefixes = mounts_by_root[root].empty? ? [DEFAULT_MOUNT] : mounts_by_root[root]
        emit(channels, surface_prefixes)
      end
      @result
    end

    private def actioncable_root(expanded_path : String, roots : Array(String)) : String?
      best = nil.as(String?)
      roots.each do |root|
        next unless expanded_under_root?(expanded_path, root)
        best = root if best.nil? || root.size > best.size
      end
      best
    end

    private record ChannelInfo,
      name : String,
      actions : Array(Tuple(String, Int32)),
      path : String,
      line : Int32

    private def collect_channels(content : String, path : String, channels : Array(ChannelInfo))
      lines = content.lines
      offsets = [] of Int32
      offset = 0
      lines.each do |line|
        offsets << offset
        offset += line.bytesize
      end
      lines.each_with_index do |line, index|
        m = line.match(CHANNEL_CLASS)
        next unless m && ruby_code_position?(content, offsets[index] + m.begin(0))

        name = m[1]
        next if NON_CHANNEL_NAMES.includes?(name)
        actions = extract_actions(lines, index, content, offsets)
        channels << ChannelInfo.new(name, actions, path, index + 1)
      end
    end

    # Collects the public, non-lifecycle method names declared in the
    # channel class body starting at `class_line`, bounded by the matching
    # `end` at the class's indentation. Methods below a bare `private` /
    # `protected` are helpers, not actions.
    private def extract_actions(lines : Array(String), class_line : Int32, content : String,
                                offsets : Array(Int32)) : Array(Tuple(String, Int32))
      actions = [] of Tuple(String, Int32)
      seen = Set(String).new

      class_indent = lines[class_line][/\A\s*/].size
      is_private = false
      private_methods = Set(String).new

      idx = class_line + 1
      while idx < lines.size
        line = lines[idx]
        stripped = line.strip
        code_offset = offsets[idx] + (line.size - line.lstrip.size)
        code_line = ruby_code_position?(content, code_offset)

        # Close the class body at the `end` that returns to the class's
        # own indentation.
        if code_line && stripped == "end" && line[/\A\s*/].size <= class_indent
          break
        end

        if code_line && (stripped == "private" || stripped == "protected")
          is_private = true
        elsif code_line && (visibility = stripped.match(/^(?:private|protected)\s+(.+)$/))
          visibility[1].scan(/:([a-z_]\w*[!?]?)/) do |match|
            name = match[1]
            private_methods << name
            actions.reject! { |action, _| action == name }
          end
        elsif code_line && stripped == "public"
          is_private = false
        elsif code_line && !is_private && (m = line.match(DEF_RE))
          action = m[1]
          unless NON_ACTION_METHODS.includes?(action) || private_methods.includes?(action) || seen.includes?(action)
            seen << action
            actions << {action, idx + 1}
          end
        end

        idx += 1
      end

      actions
    end

    private def emit(channels : Array(ChannelInfo), surface_prefixes : Array(String))
      channels.each do |channel|
        surface_prefixes.each do |surface_prefix|
          base = surface_prefix.empty? ? channel.name : "#{surface_prefix}/#{channel.name}"

          if channel.actions.empty?
            @result << build_endpoint("ws://#{base}", channel.path, channel.line)
            next
          end

          channel.actions.each do |action, line|
            @result << build_endpoint("ws://#{base}/#{action}", channel.path, line)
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
