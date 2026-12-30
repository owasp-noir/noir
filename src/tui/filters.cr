require "../cli/inspect"
require "../utils/control_chars"
require "./terminal"

# Drafts are local to the editor. Only Enter changes the set of matching rows.
module Noir::TUI
  class Filters
    LABELS = {'/' => "Route", 'm' => "Method", 't' => "Tech", '#' => "Tag"}

    @values = {} of Char => Array(String)
    @editing : Char?
    @draft = ""

    def editing? : Bool
      !@editing.nil?
    end

    def start(key : Char) : Nil
      @editing = key
      @draft = list(key).join(", ")
    end

    # True if the list needs to be filtered again.
    def edit(key : Input) : Bool
      field = @editing || return false
      case key
      when Key::Escape
        @editing = nil
      when '\r', '\n'
        @editing = nil
        value = Noir::CLI::Inspect::Filters.split_value(@draft, single_pattern: field == '/')
        return false if value == list(field)
        if value.empty?
          @values.delete(field)
        else
          @values[field] = value
        end
        return true
      when '\u007f', '\b'
        if last = @draft.graphemes.last?
          @draft = @draft.byte_slice(0, @draft.bytesize - last.bytesize)
        end
      when '\u0015' # Ctrl-U
        @draft = ""
      when Char
        @draft += key unless ControlChars.control?(key)
      end
      false
    end

    def clear : Bool
      return false if @values.empty?
      @values.clear
      true
    end

    def summary : String?
      return if @values.empty?
      descriptions.join("  ")
    end

    def descriptions : Array(String)
      @values.map { |field, value| "#{LABELS[field]}=#{value.join(", ")}" }
    end

    def prompt : String?
      return unless field = @editing
      "#{LABELS[field]}> #{@draft}_"
    end

    def matching_indices(endpoints : Array(Endpoint)) : Array(Int32)
      return (0...endpoints.size).to_a if @values.empty?
      filters = Noir::CLI::Inspect::Filters.routes(
        methods: list('m'), url: list('/').first?, techs: list('t')
      ).copy_with(tags: list('#'))
      matches = [] of Int32
      endpoints.each_with_index do |endpoint, index|
        matches << index if filters.matches?(endpoint)
      end
      matches
    end

    private def list(key : Char) : Array(String)
      @values[key]? || [] of String
    end
  end
end
