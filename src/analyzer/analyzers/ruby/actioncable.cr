require "../../../models/analyzer"
require "../../engines/ruby_engine"
require "../../../miniparsers/ruby_source_index"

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
  # The cable mount lives in
  # `routes.rb` while channels live under `app/channels/`, so the mount is
  # collected across every `.rb` file first, then joined onto the channels.
  class ActionCable < RubyEngine
    analyzer_for "ruby_actioncable"

    # Action Cable lifecycle callbacks — never client-invocable actions.
    NON_ACTION_METHODS = Set{"subscribed", "unsubscribed", "initialize"}

    # The generated `ApplicationCable::Channel` base (`class Channel <
    # ActionCable::Channel::Base`) is the shared
    # base, not a real channel. Real channels follow the `<Feature>Channel`
    # convention, so the bare name "Channel" is the base to skip.
    NON_CHANNEL_NAMES = Set{"Channel"}

    # Rails' default Action Cable mount path when routes.rb does not mount
    # it explicitly (a standalone cable server still serves `/cable`).
    DEFAULT_MOUNT = "cable"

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
          content = read_file_content(path)
          next unless content.includes?("Channel") || content.includes?("ActionCable.server")
          index = Noir::RubySourceIndex.parse(content)
          index.calls.each do |call|
            next unless call.name == "mount" && call.receiver.empty?
            call.arguments.each do |pair|
              next unless pair.kind == "pair" && pair.elements.size == 2
              next unless pair.elements.first.text == "ActionCable.server"
              prefix = pair.elements.last.value
              next unless prefix
              prefix = prefix.strip.lstrip('/')
              mounts_by_root[root] << prefix unless mounts_by_root[root].includes?(prefix)
            end
          end
          index.types.each do |type|
            next unless type.superclass.in?("ApplicationCable::Channel", "ActionCable::Channel::Base")
            name = type.name.split("::").last
            next if NON_CHANNEL_NAMES.includes?(name)
            actions = type.methods.compact_map do |method|
              next unless method.visibility == "public"
              next if NON_ACTION_METHODS.includes?(method.name)
              {method.name, method.line}
            end.uniq! { |action| action[0] }
            channels_by_root[root] << ChannelInfo.new(name, actions, path, type.line)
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
