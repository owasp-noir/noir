require "../../engines/php_engine"
require "../../../miniparsers/php_block_parser"

module Analyzer::Php
  class CodeIgniter < PhpEngine
    # The function each `group()` / `environment()` call of a routes file
    # runs: a closure or arrow function written as the argument, or one in a
    # variable. A route in any other function that a group may run is
    # detached: the group's prefix applies to it, but which is not known.
    class RouteCallbacks
      alias Node = Noir::PhpBlockParser::Node

      # `stored` is where the call names the variable the function is in.
      record Callback, unit : Node, position : Int32, stored : Int32? = nil do
        def stored? : Bool
          !stored.nil?
        end
      end

      # Calls of stored functions followed per file. They can multiply: each
      # may hold several calls of the one before.
      MAX_FOLLOWED = 500

      @source : PhpSource
      @calls : Array(RouteCall)
      @callbacks = {} of Int32 => Callback
      # Where the functions written as an argument start.
      @inline = Set(Int32).new
      # The functions in a variable that calls run, by where they start, and
      # whether the calls are all the variable is used for.
      @stored = {} of Int32 => Tuple(Node, Bool)
      # Calls that run a function which was not found.
      @open = [] of RouteCall
      @following = [] of Int32
      @followed = 0
      @detached = {} of Int32 => Bool

      def initialize(@source, @calls)
        names = {} of String => Array(Callback)
        @calls.each do |call|
          next unless call.name.in?("group", "environment")
          if callback = inline_callback(call)
            @inline << callback.unit.start
          elsif found = stored_callback(call)
            name, callback = found
            (names[name] ||= [] of Callback) << callback
          elsif runs_unknown?(call)
            @open << call
          end
          @callbacks[call.start] = callback if callback
        end
        names.each do |name, callbacks|
          only = !@source.used_elsewhere?(name, callbacks.compact_map(&.stored))
          callbacks.each { |callback| @stored[callback.unit.start] = {callback.unit, only} }
        end
      end

      def of(call : RouteCall) : Callback?
        @callbacks[call.start]?
      end

      # Whether `pos` is in a function that only runs as a known callback, so
      # its routes are read where the callback runs and nowhere else.
      def followed?(pos : Int32) : Bool
        @stored.any? { |_, (unit, only)| only && covers?(unit, pos) }
      end

      # Yields the calls in a stored function. False past MAX_FOLLOWED.
      def follow(callback : Callback, & : Array(RouteCall) ->) : Bool
        return false if (@followed += 1) > MAX_FOLLOWED
        @following << callback.unit.start
        yield @calls.select { |call| covers?(callback.unit, call.start) }
        @following.pop
        true
      end

      # Whether `pos` is in a function that a group runs, or may run, other
      # than through the callbacks being followed.
      def detached?(pos : Int32) : Bool
        @source.parser.path(pos).any? do |unit|
          unit.code_unit? && !@inline.includes?(unit.start) && !@following.includes?(unit.start) && detached_unit?(unit)
        end
      end

      private def detached_unit?(unit : Node) : Bool
        @detached.fetch(unit.start) do |start|
          # A function that calls itself says nothing.
          @detached[start] = false
          @detached[start] = @stored.has_key?(start) ||
                             @open.any? { |call| !covers?(unit, call.start) } ||
                             called_in_group?(unit)
        end
      end

      # `$routes->group('x', function ($routes) { admin_routes($routes); })`
      private def called_in_group?(unit : Node) : Bool
        pattern = @source.call_pattern(unit) || return false
        found = false
        @source.each_match(pattern) do |_, start, _|
          next if found || covers?(unit, start)
          found = detached?(start) || @calls.any? do |call|
            call.name == "group" && call.start < start < (call.args.last?.try(&.end) || 0) && !covers?(unit, call.start)
          end
        end
        found
      end

      private def covers?(unit : Node, pos : Int32) : Bool
        unit.start <= pos < unit.stop
      end

      private def inline_callback(call : RouteCall) : Callback?
        (1...call.args.size).reverse_each do |position|
          function_at(call.args[position]).try { |unit| return Callback.new(unit, position) }
        end
      end

      # The variable a call names as its callback, when it holds a function.
      private def stored_callback(call : RouteCall) : Tuple(String, Callback)?
        return unless call.args.size > 1
        arg = call.args.last
        name = @source.text(arg).match(/\A\$(\w+)\z/).try(&.[1]) || return
        range = @source.variable(name, arg.begin).try(&.expr) || return
        unit = function_at(range) || return
        {name, Callback.new(unit, call.args.size - 1, arg.begin)}
      end

      # The closure or arrow function written at the start of `range`.
      private def function_at(range : Range(Int32, Int32)) : Node?
        return unless head = @source.code.match(/\G\s*(?:static\s+)?(?=(?:function|fn)\b)/i, range.begin)
        start = @source.code.end(head)
        node = @source.parser.path(start).last?
        node if node && node.start == start && (node.kind.closure? || node.kind.arrow_fn?)
      end

      # A call with a callback that was not found. `environment()` adds no
      # prefix of its own, but the group it is in does.
      private def runs_unknown?(call : RouteCall) : Bool
        return false unless call.args.size > 1 || call.args.first?.try { |arg| @source.text(arg).starts_with?("...") }
        call.name == "group" || @source.parser.path(call.start).any?(&.code_unit?)
      end
    end
  end
end
