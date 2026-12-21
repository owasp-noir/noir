require "../../../models/analyzer"
require "../../engines/rust_engine"
require "../../engines/cli_endpoint_support"

module Analyzer::Rust
  # Surfaces the command-line attack surface of Rust programs as `cli://`
  # endpoints: one endpoint per (sub)command with named options
  # (param_type "flag"), positional arguments ("argument") and consumed
  # environment variables ("env"). Covers `std::env::args`/`var` plus the
  # clap / structopt / argh derive macros and the getopts builder API
  # (`Options::new()` + `opts.optopt`/`optflag`/`optflagopt`/`optmulti`/`reqopt`).
  #
  # Line-scan analyzer (Go/Python CLI house style) with a cross-file
  # URL-merge, instead of the tree-sitter analyze_file path the HTTP Rust
  # analyzers use. Subclasses Analyzer directly (RustEngine#analyze_file is
  # abstract) and reuses RustEngine.test_path? as a class method.
  class Cli < Analyzer
    analyzer_for "rust_cli"

    include CliEndpointSupport

    DERIVE_RE = /#\[\s*derive\s*\(([^)]*)\)/
    ITEM_RE   = /\b(?:struct|enum)\s+([A-Za-z_]\w*)/
    # clap/structopt field attribute, e.g. #[arg(short, long, env = "X")].
    CLAP_ATTR_RE = /#\[\s*(?:arg|structopt|clap)(?:\s*\((.*)\))?\s*\]\s*$/m
    ARGH_ATTR_RE = /#\[\s*argh(?:\s*\((.*)\))?\s*\]\s*$/m
    FIELD_RE     = /^\s*(?:pub(?:\([^)]*\))?\s+)?(\w+)\s*:(?!:)/
    # `#[command(subcommand)]` (clap 4) / `#[clap(subcommand)]` / `#[structopt(subcommand)]`.
    SUBCOMMAND_ATTR_RE = /#\[\s*(?:command|clap|structopt)\s*\([^\]]*\bsubcommand\b/
    QUOTED_RE          = /"(?:\\.|[^"\\])*"/
    # `method: UsersMethod` / `method: Option<UsersMethod>` / `pub cmd: sub::Cmd`.
    SUBCOMMAND_FIELD_RE = /^(?:pub(?:\([^)]*\))?\s+)?\w+\s*:\s*(?:Option\s*<\s*)?([A-Za-z0-9_:]+)/
    VARIANT_RE          = /^\s*(?:#\[\s*command\s*\([^\]]*\bname\s*=\s*"([^"]+)"[^\]]*\)\s*\]\s*)?([A-Z]\w*)(?:\s*\(\s*([A-Za-z0-9_:]+)\s*\))?/

    # Shared helper that buffers multi-line attributes with bracket depth tracking
    # outside strings, strips comments quote-aware, and parses derives, command names, and arg attributes.
    private class AttributeScanner
      getter pending_derive : String?
      getter pending_command_name : String?
      getter? pending_subcommand = false
      # A `#[command(flatten)]` / `#[command(subcommand)]` / `#[arg(skip)]`
      # field is not an argument of its own struct.
      getter? pending_non_arg = false
      getter? pending_flatten = false
      getter pending_attrs : Array(Tuple(Symbol, String))

      @in_block_comment = false
      @pending_non_arg = false
      @pending_flatten = false
      @in_attr = false
      @attr_depth = 0
      @attr_buf = IO::Memory.new
      @pending_derive : String? = nil
      @pending_command_name : String? = nil
      @pending_attrs = [] of Tuple(Symbol, String)

      def initialize
      end

      def process_line(line : String) : String
        line_code, @in_block_comment = Noir::RustCalleeExtractor.strip_comment_with_state(line, @in_block_comment, preserve_strings: true)
        return "" if line_code.strip.empty? && !@in_attr

        code_out = String::Builder.new
        in_string = false
        escaped = false
        quote_char = '\0'
        reader = Char::Reader.new(line_code)

        while reader.has_next?
          char = reader.current_char

          if in_string
            if escaped
              escaped = false
            elsif char == '\\'
              escaped = true
            elsif char == quote_char
              in_string = false
            end

            if @in_attr
              @attr_buf << char
            else
              code_out << char
            end
          else
            if char == '"'
              in_string = true
              quote_char = char
              if @in_attr
                @attr_buf << char
              else
                code_out << char
              end
            elsif !@in_attr
              if char == '#'
                saved_pos = reader.pos
                reader.next_char
                while reader.has_next? && reader.current_char.ascii_whitespace?
                  reader.next_char
                end
                if reader.has_next? && reader.current_char == '['
                  @in_attr = true
                  @attr_depth = 1
                  @attr_buf.clear
                  @attr_buf << "#["
                  reader.next_char
                  next
                else
                  reader.pos = saved_pos
                  code_out << char
                end
              else
                code_out << char
              end
            else
              @attr_buf << char
              if char == '['
                @attr_depth += 1
              elsif char == ']'
                @attr_depth -= 1
                if @attr_depth <= 0
                  @in_attr = false
                  @attr_depth = 0
                  parse_attribute(@attr_buf.to_s)
                  @attr_buf.clear
                end
              end
            end
          end

          reader.next_char
        end

        if @in_attr
          @attr_buf << " "
        end

        code_out.to_s.strip
      end

      private def parse_attribute(attr : String)
        if dm = attr.match(DERIVE_RE)
          @pending_derive = dm[1]
        end
        if am = attr.match(CLAP_ATTR_RE)
          body = am[1]? || ""
          @pending_attrs << {:clap, body}
        elsif am = attr.match(ARGH_ATTR_RE)
          body = am[1]? || ""
          @pending_attrs << {:argh, body}
        end
        if cm = attr.match(/#\[\s*command\s*\(.*?\bname\s*=\s*"([^"]+)"/m)
          @pending_command_name = cm[1]
        end
        if attr.matches?(SUBCOMMAND_ATTR_RE) && attr.gsub(QUOTED_RE, "").matches?(SUBCOMMAND_ATTR_RE)
          @pending_subcommand = true
        end
        unquoted = attr.gsub(QUOTED_RE, "")
        if unquoted.matches?(/#\[\s*(?:command|clap|structopt)\s*\([^\]]*\bflatten\b/)
          @pending_flatten = true
        end
        if unquoted.matches?(/#\[\s*(?:command|clap|structopt|arg)\s*\([^\]]*\b(?:subcommand|flatten|skip)\b/)
          @pending_non_arg = true
        end
      end

      def consume_flatten : Bool
        val = @pending_flatten
        @pending_flatten = false
        val
      end

      def consume_subcommand : Bool
        val = @pending_subcommand
        @pending_subcommand = false
        val
      end

      def consume_derive : String?
        val = @pending_derive
        @pending_derive = nil
        val
      end

      def consume_command_name : String?
        val = @pending_command_name
        @pending_command_name = nil
        val
      end

      def clear_attrs
        @pending_attrs.clear
        @pending_non_arg = false
        @pending_flatten = false
      end

      def reset_for_new_item
        @pending_attrs.clear
        @pending_command_name = nil
        @pending_subcommand = false
        @pending_non_arg = false
        @pending_flatten = false
      end
    end

    # clap builder marker. The syntax tree below handles its nested method
    # chains; this quick check keeps that parse off unrelated Rust files.
    BUILDER_NEW            = /Command::new\s*\(\s*"([^"]+)"/
    CLAP_COMMAND_IMPORT_RE = /\buse\s+clap::(?:builder::)?(?:Command\b|\{[^}]*\bCommand\b[^}]*\})/
    CLAP_ARG_IMPORT_RE     = /\buse\s+clap::(?:\{[^}]*\barg\b[^}]*\}|arg\b)/

    private record ClapBuilderCommand, node : LibTreeSitter::TSNode, name : String

    # builtin.
    ENV_VAR_RE               = /\b(?:std::)?env::var(?:_os)?\s*\(\s*"([^"]+)"/
    ENV_ARGS_RE              = /\b(?:std::)?env::args(?:_os)?\s*\(/
    RAW_ARGS_NTH_RE          = /\b(?:std::)?env::args(?:_os)?\s*\(\s*\)(?:\s*\.\s*skip\s*\(\s*(\d+)\s*\))?(?:\s*\.\s*take\s*\(\s*(\d+)\s*\))?\s*\.\s*nth\s*\(\s*(\d+)\s*\)/
    RAW_ARGS_SKIP_RE         = /\b(?:std::)?env::args(?:_os)?\s*\(\s*\)\s*\.\s*skip\s*\(\s*(\d+)\s*\)(?!\s*\.\s*(?:nth\s*\(|take\s*\(\s*0\s*\)|take\s*\(\s*\d+\s*\)\s*\.\s*nth\s*\())/
    RAW_ARGS_FN_RE           = /\bfn\s+[A-Za-z_]\w*\s*\(/
    RAW_ARGS_BINDING_RE      = /\blet\s+(?:mut\s+)?([A-Za-z_]\w*)\s*(?::[^=]+)?=/
    RAW_ARGS_ASSIGN_RE       = /\b([A-Za-z_]\w*)\s*=(?!=|>)/
    RAW_ARGS_COLLECT_RE      = /\blet\s+(?:mut\s+)?([A-Za-z_]\w*)\s*(?::[^=]+)?=\s*(?:std::)?env::args(?:_os)?\s*\(\s*\)(?:\s*\.\s*skip\s*\(\s*(\d+)\s*\))?(?:\s*\.\s*take\s*\(\s*(\d+)\s*\))?\s*\.\s*collect(?:\s*::\s*<[^;()]*>)?\s*\(/
    RAW_ARGS_ITER_INIT_RE    = /\blet\s+(?:mut\s+)?([A-Za-z_]\w*)\s*(?::[^=]+)?=\s*(?:std::)?env::args(?:_os)?\s*\(\s*\)(?:\s*\.\s*skip\s*\(\s*(\d+)\s*\))?(?:\s*\.\s*take\s*\(\s*(\d+)\s*\))?\s*;/
    RAW_ARGS_ITER_NEXT_RE    = /\b([A-Za-z_]\w*)\s*\.\s*(?:by_ref\s*\(\s*\)\s*\.\s*)?next\s*\(\s*\)/
    RAW_ARGS_ITER_NTH_RE     = /\b([A-Za-z_]\w*)\s*\.\s*(?:by_ref\s*\(\s*\)\s*\.\s*)?nth\s*\(\s*(\d+)\s*\)/
    RAW_ARGS_VECTOR_ALIAS_RE = /\blet\s+(?:mut\s+)?([A-Za-z_]\w*)\s*(?::[^=]+)?=\s*([A-Za-z_]\w*)(?:\s*\.\s*clone\s*\(\s*\))?\s*;/
    RAW_ARGS_VECTOR_NTH_RE   = /\b([A-Za-z_]\w*)\s*\.\s*(?:into_iter|iter|iter_mut)\s*\(\s*\)(?:\s*\.\s*skip\s*\(\s*(\d+)\s*\))?(?:\s*\.\s*take\s*\(\s*(\d+)\s*\))?\s*\.\s*nth\s*\(\s*(\d+)\s*\)/
    RAW_ARGS_VECTOR_NEXT_RE  = /\b([A-Za-z_]\w*)\s*\.\s*(?:into_iter|iter|iter_mut)\s*\(\s*\)(?:\s*\.\s*skip\s*\(\s*(\d+)\s*\))?(?:\s*\.\s*take\s*\(\s*(\d+)\s*\))?\s*\.\s*next\s*\(\s*\)/
    RAW_ARGS_VECTOR_FIRST_RE = /\b([A-Za-z_]\w*)\s*\.\s*first(?:_mut)?\s*\(\s*\)/
    RAW_ARGS_INDEX_RE        = /\b([A-Za-z_]\w*)\s*\[\s*(\d+)\s*\]/
    RAW_ARGS_GET_RE          = /\b([A-Za-z_]\w*)\s*\.\s*get\s*\(\s*(\d+)\s*\)/
    RAW_ARGS_SLICE_RE        = /\b([A-Za-z_]\w*)\s*\[\s*(\d+)\s*\.\./

    # getopts: a flat (no-subcommand) builder API. `let mut opts =
    # Options::new();` binds a receiver variable, then `opts.optopt(short,
    # long, desc, hint)` / `optflag(short, long, desc)` /
    # `optflagopt(short, long, desc, hint)` / `optmulti(short, long, desc,
    # hint)` / `reqopt(short, long, desc, hint)` register each option on it.
    # The optional type-annotation group tolerates a `getopts::` prefix
    # (`let mut opts: getopts::Options = ...`), matching the same prefix
    # already tolerated before `Options::new`.
    GETOPTS_NEW_RE  = /\blet\s+(?:mut\s+)?(\w+)(?:\s*:\s*(?:getopts::)?Options)?\s*=\s*(?:getopts::)?Options::new\s*\(\s*\)/
    GETOPTS_CALL_RE = /\b(\w+)\.(?:optopt|reqopt|optflagopt|optflag|optmulti)\s*\(\s*"([^"]*)"\s*,\s*"([^"]*)"/

    # Web crates: their env::var reads are config, not a CLI surface.
    WEB_CRATE_RE = /\buse\s+(?:axum|actix_web|ntex|rocket|warp|tide|poem|salvo|gotham|loco_rs|hyper|tonic|tower_http)\b|::serve\s*\(|HttpServer::new|TcpListener::bind/

    def analyze
      cargo = collect_cargo_binaries
      endpoints = {} of String => Endpoint

      rs_sources = [] of Tuple(String, String, Array(String))
      get_files_by_extension(".rs").each do |path|
        next if RustEngine.test_path?(base_relative_path(path))

        begin
          content = read_file_content(path)
          content = strip_cfg_test_regions(content)
          next unless cli_evidence?(content)
          rs_sources << {path, content, content.lines}
        rescue e
          logger.debug "Error analyzing #{path}: #{e}"
          next
        end
      end

      tree = collect_clap_tree(rs_sources, cargo)
      global_params = {} of String => Array(Param)

      rs_sources.each do |path, content, lines|
        binary = rust_binary_name(cargo, path)
        root_url = "cli://#{binary}"
        emit_env = !content.matches?(WEB_CRATE_RE)
        scan(lines, path, binary, root_url, endpoints, emit_env, tree, global_params)
        scan_raw_args(lines, path, root_url, endpoints) if manual_raw_args?(content)
        parse_clap_builder(content, path, root_url, endpoints) if clap_builder_evidence?(content)
      rescue e
        logger.debug "Error analyzing #{path}: #{e}"
        next
      end

      apply_global_params(endpoints, global_params)
      @result.concat(cli_endpoints(endpoints))
      @result
    end

    private def cli_evidence?(content : String) : Bool
      content.matches?(DERIVE_RE) && content.matches?(/\b(?:Parser|Subcommand|Args|StructOpt|FromArgs)\b/) ||
        content.matches?(/\buse\s+(?:clap|structopt|argh|bpaf|pico_args|getopts)\b|\b(?:clap|structopt|argh|bpaf|pico_args|getopts)::/) ||
        content.matches?(ENV_ARGS_RE) ||
        clap_builder_evidence?(content)
    end

    # A derive/builder parser already exposes its named inputs. Raw argv reads
    # are a separate fallback for hand-written parsers, where the indexed
    # position is the only available parameter name (`args[1]` => `arg1`).
    private def manual_raw_args?(content : String) : Bool
      return false unless content.matches?(ENV_ARGS_RE)
      return false if content.matches?(GETOPTS_NEW_RE) || clap_builder_evidence?(content)

      has_parser_derive = false
      content.scan(DERIVE_RE) do |match|
        derive = match[1]
        has_parser_derive ||= derive.includes?("Parser") || derive.includes?("StructOpt") || derive.includes?("FromArgs")
      end
      !has_parser_derive
    end

    private def scan_raw_args(lines : Array(String), path : String, root_url : String,
                              endpoints : Hash(String, Endpoint))
      scanner = AttributeScanner.new
      args_vectors = {} of String => Tuple(Int32, Int32?)
      args_iterators = {} of String => Tuple(Int32, Int32, Int32?)

      lines.each_with_index do |line, index|
        code = scanner.process_line(line)
        next if code.empty?
        code = code.gsub(QUOTED_RE, " ")
        line_no = index + 1

        if code.matches?(RAW_ARGS_FN_RE)
          args_vectors.clear
          args_iterators.clear
        end

        if binding = code.match(RAW_ARGS_BINDING_RE)
          alias_match = code.match(RAW_ARGS_VECTOR_ALIAS_RE)
          vector_source = alias_match.try { |m| args_vectors[m[2]]? }
          iterator_source = alias_match.try { |m| args_iterators[m[2]]? }
          args_vectors.delete(binding[1])
          args_iterators.delete(binding[1])

          if vector = code.match(RAW_ARGS_COLLECT_RE)
            offset = vector[2]?.try(&.to_i) || 0
            limit = vector[3]?.try(&.to_i)
            args_vectors[vector[1]] = {offset, limit}
          elsif iterator = code.match(RAW_ARGS_ITER_INIT_RE)
            offset = iterator[2]?.try(&.to_i) || 0
            limit = iterator[3]?.try(&.to_i)
            args_iterators[iterator[1]] = {offset, 0, limit}
          elsif alias_match
            if vector_source
              args_vectors[alias_match[1]] = vector_source
            elsif iterator_source
              args_iterators[alias_match[1]] = iterator_source
            end
          end
        end
        unless code.matches?(RAW_ARGS_BINDING_RE)
          code.scan(RAW_ARGS_ASSIGN_RE) do |match|
            args_vectors.delete(match[1])
            args_iterators.delete(match[1])
          end
        end

        code.scan(RAW_ARGS_NTH_RE) do |match|
          offset = match[1]?.try(&.to_i) || 0
          limit = match[2]?.try(&.to_i)
          index = match[3].to_i
          next if limit && index >= limit
          add_raw_arg(endpoints, root_url, path, line_no, index + offset)
        end
        code.scan(RAW_ARGS_ITER_NEXT_RE) do |match|
          iterator = args_iterators[match[1]]? || next
          offset, index, limit = iterator
          next if limit && index >= limit
          add_raw_arg(endpoints, root_url, path, line_no, offset + index)
          args_iterators[match[1]] = {offset, index + 1, limit}
        end
        code.scan(RAW_ARGS_ITER_NTH_RE) do |match|
          iterator = args_iterators[match[1]]? || next
          offset, cursor, limit = iterator
          index = cursor + match[2].to_i
          if limit && index >= limit
            args_iterators[match[1]] = {offset, limit, limit}
            next
          end
          add_raw_arg(endpoints, root_url, path, line_no, offset + index)
          args_iterators[match[1]] = {offset, index + 1, limit}
        end
        code.scan(RAW_ARGS_VECTOR_NTH_RE) do |match|
          vector = args_vectors[match[1]]? || next
          offset, limit = vector
          skipped = match[2]?.try(&.to_i) || 0
          take_limit = match[3]?.try(&.to_i)
          nth = match[4].to_i
          next if take_limit && nth >= take_limit
          index = skipped + nth
          next if limit && index >= limit
          add_raw_arg(endpoints, root_url, path, line_no, offset + index)
        end
        code.scan(RAW_ARGS_VECTOR_NEXT_RE) do |match|
          vector = args_vectors[match[1]]? || next
          offset, limit = vector
          skipped = match[2]?.try(&.to_i) || 0
          take_limit = match[3]?.try(&.to_i)
          next if take_limit == 0
          next if limit && skipped >= limit
          add_raw_arg(endpoints, root_url, path, line_no, offset + skipped)
        end
        code.scan(RAW_ARGS_VECTOR_FIRST_RE) do |match|
          vector = args_vectors[match[1]]? || next
          offset, limit = vector
          next if limit == 0
          add_raw_arg(endpoints, root_url, path, line_no, offset)
        end
        unless code.matches?(RAW_ARGS_ITER_INIT_RE)
          code.scan(RAW_ARGS_SKIP_RE) do |match|
            add_raw_arg(endpoints, root_url, path, line_no, match[1].to_i)
          end
        end

        {RAW_ARGS_INDEX_RE, RAW_ARGS_GET_RE, RAW_ARGS_SLICE_RE}.each do |regex|
          code.scan(regex) do |match|
            vector = args_vectors[match[1]]? || next
            offset, limit = vector
            index = match[2].to_i
            next if limit && index >= limit
            add_raw_arg(endpoints, root_url, path, line_no, index + offset)
          end
        end
      end
    end

    private def add_raw_arg(endpoints : Hash(String, Endpoint), root_url : String,
                            path : String, line_no : Int32, index : Int32)
      return if index <= 0
      fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new("arg#{index}", "", "argument"))
    end

    private def strip_cfg_test_regions(source : String) : String
      regions = RustEngine.collect_cfg_test_regions(source)
      return source if regions.empty?

      String.build do |masked|
        cursor = 0
        regions.each do |start_byte, end_byte|
          next if start_byte < cursor
          masked << source.byte_slice(cursor, start_byte - cursor)
          source.byte_slice(start_byte, end_byte - start_byte).each_char do |char|
            masked << (char == '\n' ? '\n' : ' ')
          end
          cursor = end_byte
        end
        masked << source.byte_slice(cursor, source.bytesize - cursor)
      end
    end

    private def rust_binary_name(cargo : Array(Tuple(String, String)), path : String) : String
      expanded = Noir::PathScope.expand(File.dirname(path))
      cargo.each do |name, dir|
        return name if expanded == dir || expanded.starts_with?("#{dir}/")
      end
      File.basename(path, ".rs")
    end

    private def clap_builder_evidence?(content : String) : Bool
      content.matches?(BUILDER_NEW) &&
        (content.matches?(CLAP_COMMAND_IMPORT_RE) || content.matches?(/\bclap::(?:builder::)?Command::new/))
    end

    # clap's builder calls are expressions, so brace depth and a line-local
    # regular expression lose both the receiver and parenthesized subcommand
    # arguments. Read only the builder-shaped files and follow the tree-sitter
    # call receivers to retain that scope without building a project-wide AST.
    private def parse_clap_builder(source : String, path : String, root_url : String,
                                   endpoints : Hash(String, Endpoint))
      has_clap_command_import = source.matches?(CLAP_COMMAND_IMPORT_RE)
      has_clap_arg_import = source.matches?(CLAP_ARG_IMPORT_RE)
      Noir::TreeSitter.parse_rust(source) do |root|
        commands = [] of ClapBuilderCommand
        arg_calls = [] of LibTreeSitter::TSNode
        Noir::TreeSitter.walk(root) do |node|
          next unless Noir::TreeSitter.node_type(node) == "call_expression"
          if clap_command_constructor?(node, source, has_clap_command_import)
            name = clap_constructor_name(node, source)
            commands << ClapBuilderCommand.new(node, name) unless name.empty?
          elsif clap_call_name(node, source) == "arg"
            arg_calls << node
          end
        end

        command_urls = {} of Int32 => String
        commands.each do |command|
          url = clap_builder_command_url(command.node, command.name, root_url, source,
            has_clap_command_import, command_urls)
          command_urls[LibTreeSitter.ts_node_start_byte(command.node).to_i] = url
          line_no = Noir::TreeSitter.node_start_row(command.node) + 1
          fetch_endpoint(endpoints, url, path, line_no)
        end

        arg_calls.each do |call|
          receiver = clap_call_receiver(call)
          next unless receiver
          command = find_clap_constructor(receiver, source, has_clap_command_import)
          next unless command
          url = command_urls[LibTreeSitter.ts_node_start_byte(command).to_i]?
          next unless url
          args = Noir::TreeSitter.field(call, "arguments")
          arg_builder = args.try { |list| Noir::TreeSitter.first_named_arg(list) }
          next unless arg_builder
          add_clap_builder_arg(arg_builder, url, path,
            Noir::TreeSitter.node_start_row(call) + 1, source, endpoints, has_clap_arg_import)
        end
      end
    end

    private def clap_call_name(call : LibTreeSitter::TSNode, source : String) : String?
      function = Noir::TreeSitter.field(call, "function") || return
      return unless Noir::TreeSitter.node_type(function) == "field_expression"
      field = Noir::TreeSitter.field(function, "field") || return
      Noir::TreeSitter.node_text(field, source)
    end

    private def clap_call_receiver(call : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      function = Noir::TreeSitter.field(call, "function") || return
      return unless Noir::TreeSitter.node_type(function) == "field_expression"
      Noir::TreeSitter.field(function, "value")
    end

    private def clap_command_constructor?(call : LibTreeSitter::TSNode, source : String,
                                          has_clap_command_import : Bool) : Bool
      function = Noir::TreeSitter.field(call, "function") || return false
      text = Noir::TreeSitter.node_text(function, source).strip
      case text
      when "Command::new"
        has_clap_command_import
      when "clap::Command::new", "clap::builder::Command::new"
        true
      else
        false
      end
    end

    private def clap_arg_constructor?(call : LibTreeSitter::TSNode, source : String) : Bool
      function = Noir::TreeSitter.field(call, "function") || return false
      text = Noir::TreeSitter.node_text(function, source).strip
      text == "Arg::new" || text == "clap::Arg::new" || text == "clap::builder::Arg::new"
    end

    private def find_clap_constructor(expression : LibTreeSitter::TSNode,
                                      source : String,
                                      has_clap_command_import : Bool) : LibTreeSitter::TSNode?
      node = expression
      loop do
        case Noir::TreeSitter.node_type(node)
        when "call_expression"
          return node if clap_command_constructor?(node, source, has_clap_command_import)
          node = clap_call_receiver(node) || return
        when "parenthesized_expression"
          node = Noir::TreeSitter.first_named_arg(node) || return
        else
          return
        end
      end
    end

    private def clap_constructor_name(call : LibTreeSitter::TSNode, source : String) : String
      args = Noir::TreeSitter.field(call, "arguments") || return ""
      first = Noir::TreeSitter.first_named_arg(args) || return ""
      return "" unless Noir::TreeSitter.node_type(first) == "string_literal"
      Noir::TreeSitter.decode_string_literal(first, source)
    end

    private def enclosing_clap_subcommand(call : LibTreeSitter::TSNode,
                                          source : String) : LibTreeSitter::TSNode?
      node = call
      while parent = Noir::TreeSitter.parent(node)
        if Noir::TreeSitter.node_type(parent) == "call_expression" && clap_call_name(parent, source) == "subcommand"
          if args = Noir::TreeSitter.field(parent, "arguments")
            call_start = LibTreeSitter.ts_node_start_byte(call).to_i
            args_start = LibTreeSitter.ts_node_start_byte(args).to_i
            args_end = LibTreeSitter.ts_node_end_byte(args).to_i
            return parent if call_start >= args_start && call_start < args_end
          end
        end
        node = parent
      end
      nil
    end

    private def clap_builder_command_url(call : LibTreeSitter::TSNode, name : String, root_url : String,
                                         source : String, has_clap_command_import : Bool,
                                         command_urls : Hash(Int32, String)) : String
      subcommand = enclosing_clap_subcommand(call, source) || return root_url
      receiver = clap_call_receiver(subcommand) || return root_url
      parent_command = find_clap_constructor(receiver, source, has_clap_command_import) || return root_url
      parent_url = command_urls[LibTreeSitter.ts_node_start_byte(parent_command).to_i]? || root_url
      "#{parent_url}/#{name}"
    end

    private def add_clap_builder_arg(arg_builder : LibTreeSitter::TSNode, url : String,
                                     path : String, line_no : Int32, source : String,
                                     endpoints : Hash(String, Endpoint), has_clap_arg_import : Bool)
      if Noir::TreeSitter.node_type(arg_builder) == "macro_invocation"
        add_clap_arg_macro(arg_builder, url, path, line_no, source, endpoints, has_clap_arg_import)
        return
      end

      arg_id = nil.as(String?)
      long_name = nil.as(String?)
      env_name = nil.as(String?)
      has_short = false
      is_action_flag = false

      Noir::TreeSitter.walk(arg_builder) do |call|
        next unless Noir::TreeSitter.node_type(call) == "call_expression"
        if clap_arg_constructor?(call, source)
          args = Noir::TreeSitter.field(call, "arguments")
          first = args.try { |list| Noir::TreeSitter.first_named_arg(list) }
          if first && Noir::TreeSitter.node_type(first) == "string_literal"
            arg_id = Noir::TreeSitter.decode_string_literal(first, source)
          end
          next
        end

        case clap_call_name(call, source)
        when "long"
          args = Noir::TreeSitter.field(call, "arguments")
          first = args.try { |list| Noir::TreeSitter.first_named_arg(list) }
          long_name = Noir::TreeSitter.decode_string_literal(first, source) if first && Noir::TreeSitter.node_type(first) == "string_literal"
        when "short"
          has_short = true
        when "env"
          args = Noir::TreeSitter.field(call, "arguments")
          first = args.try { |list| Noir::TreeSitter.first_named_arg(list) }
          env_name = Noir::TreeSitter.decode_string_literal(first, source) if first && Noir::TreeSitter.node_type(first) == "string_literal"
        when "action"
          is_action_flag = Noir::TreeSitter.node_text(call, source).matches?(/ArgAction::(?:SetTrue|SetFalse|Count)/)
        end
      end

      if id = arg_id
        return if id.empty?
        endpoint = fetch_endpoint(endpoints, url, path, line_no)
        if env = env_name
          endpoint.push_param(Param.new(env, "", "env")) unless env.empty?
        end

        if long_name || has_short || is_action_flag
          flag_name = id
          if name = long_name
            flag_name = name
          end
          endpoint.push_param(Param.new(flag_name, "", "flag"))
        elsif env_name.nil?
          endpoint.push_param(Param.new(id, "", "argument"))
        end
      end
    end

    # Clap's `arg!` macro builds the same Arg value as `Arg::new(...).long(...)`,
    # but the macro tokens are not call expressions. Read the leading option
    # tokens directly so the common `Command::new(...).arg(arg!(...))` form
    # contributes the same flag or positional input.
    private def add_clap_arg_macro(node : LibTreeSitter::TSNode, url : String,
                                   path : String, line_no : Int32, source : String,
                                   endpoints : Hash(String, Endpoint), has_clap_arg_import : Bool)
      text = Noir::TreeSitter.node_text(node, source)
      qualified = text.matches?(/\A\s*(?:::)?clap::arg!\s*\(/)
      qualified ||= text.matches?(/\A\s*(?:::)?clap::builder::arg!\s*\(/)
      bare = text.matches?(/\A\s*arg!\s*\(/)
      return unless qualified || (bare && has_clap_arg_import)

      body = text.match(/\barg!\s*\((.*)\)\s*\z/m).try(&.[1]) || return
      tokens = body.gsub(QUOTED_RE, " ")
      named_id = tokens.match(/\A\s*([A-Za-z_]\w*)\s*:/).try(&.[1])
      long = tokens.match(/--([A-Za-z0-9][A-Za-z0-9_-]*)\b/).try(&.[1])
      short = tokens.match(/(?:\A|\s)-([A-Za-z0-9])(?:\s|\z)/).try(&.[1])
      positional = tokens.match(/<([A-Za-z_][A-Za-z0-9_-]*)>/).try(&.[1])

      endpoint = fetch_endpoint(endpoints, url, path, line_no)
      if name = long
        endpoint.push_param(Param.new(name, "", "flag"))
      elsif name = named_id
        param_type = short ? "flag" : "argument"
        endpoint.push_param(Param.new(name, "", param_type))
      elsif name = short
        endpoint.push_param(Param.new(name, "", "flag"))
      elsif name = positional
        endpoint.push_param(Param.new(name, "", "argument"))
      end
    end

    # The clap command tree of a scan. Items are keyed by file and name
    # (`src/run.rs::Args`): a crate commonly has a Parser named `Args` and
    # per-command `run::Args` / `build::Args`, so a bare name is ambiguous.
    private class ClapTree
      getter enums = {} of String => String             # Subcommand enum key => binary
      getter enum_index = {} of String => Array(String) # enum name => paths
      getter args_index = {} of String => Array(String) # Args struct name => paths
      getter args_subcommand = {} of String => String   # Args struct key => its `#[command(subcommand)]` field type
      getter binaries = {} of String => String          # path => binary
      # Every command path an enum's variants sit under: an enum shared by
      # `users` and `orders` has both.
      getter enum_bases = {} of String => Array(String)
      # The commands an Args struct holds the flags of (`Users(UsersArgs)`).
      getter args_urls = {} of String => Array(String)
    end

    # A diamond of shared enums multiplies paths; real CLIs stay far below this.
    MAX_COMMAND_BASES = 32

    private def collect_clap_tree(rs_sources : Array(Tuple(String, String, Array(String))),
                                  cargo : Array(Tuple(String, String))) : ClapTree
      tree = ClapTree.new

      # Pass 1: Subcommand enums, Args structs and the Args and Parser
      # structs' `#[command(subcommand)]` and `#[command(flatten)]` fields.
      parser_fields = [] of Tuple(String, String)               # {field type, path}
      parser_flatten_fields = [] of Tuple(String, String)       # {field type, path}
      args_flatten_fields = [] of Tuple(String, String, String) # {parent key, field type, path}
      rs_sources.each do |path, _content, lines|
        tree.binaries[path] = rust_binary_name(cargo, path)
        scanner = AttributeScanner.new
        current_args : String? = nil
        in_parser = false

        lines.each do |line|
          code = scanner.process_line(line)
          next if code.empty?
          subcommand_field = scanner.consume_subcommand
          flatten_field = scanner.consume_flatten

          if m = code.match(ITEM_RE)
            derive = scanner.consume_derive
            kind = derive && classify_derive(derive)
            key = "#{path}::#{m[1]}"
            current_args = nil
            in_parser = kind == :parser && code.matches?(/\bstruct\s/)
            if kind == :subcommand && code.matches?(/\benum\s/)
              tree.enums[key] = tree.binaries[path]
              (tree.enum_index[m[1]] ||= [] of String) << path
            elsif kind == :args && code.matches?(/\bstruct\s/)
              (tree.args_index[m[1]] ||= [] of String) << path
              current_args = key
            end
          elsif subcommand_field && (fm = code.match(SUBCOMMAND_FIELD_RE))
            if args = current_args
              tree.args_subcommand[args] = fm[1]
            elsif in_parser
              parser_fields << {fm[1], path}
            end
          elsif flatten_field && (fm = code.match(SUBCOMMAND_FIELD_RE))
            if args = current_args
              args_flatten_fields << {args, fm[1], path}
            elsif in_parser
              parser_flatten_fields << {fm[1], path}
            end
          end
        end
      end

      # Pass 2: parent enum => {child enum, command name} links, and the
      # variants that wrap an Args struct.
      children = {} of String => Array(Tuple(String, String))
      adopted = Set(String).new
      args_links = [] of Tuple(String, String, String) # {struct key, parent enum key, command name}
      link = ->(child : String?, parent : String, name : String) {
        if child && child != parent
          (children[parent] ||= [] of Tuple(String, String)) << {child, name}
          adopted << child
        end
      }

      rs_sources.each do |path, _content, lines|
        current_enum : String? = nil
        variant : String? = nil
        depth = 0
        enum_depth = -1
        scanner = AttributeScanner.new

        lines.each do |line|
          entry_depth = depth
          code = scanner.process_line(line)

          if !code.empty?
            subcommand_field = scanner.consume_subcommand
            if current_enum.nil?
              # An item's own `#[command(name = ...)]` (the Parser struct's
              # binary name) must not carry over to the next enum's first variant.
              scanner.consume_command_name if code.matches?(ITEM_RE)
              if (m = code.match(/\benum\s+([A-Za-z_]\w*)/)) && tree.enums.has_key?("#{path}::#{m[1]}")
                current_enum = "#{path}::#{m[1]}"
                variant = nil
                opened = code.count('{')
                enum_depth = opened > 0 ? entry_depth + opened : entry_depth + 1
              end
            elsif entry_depth == enum_depth
              if m = code.match(VARIANT_RE)
                variant = name = m[1]? || scanner.consume_command_name || camel_to_kebab(m[2])
                if payload = m[3]?
                  if child = resolve_clap_item(tree, tree.enum_index, payload, path)
                    link.call(child, current_enum, name)
                  elsif args = resolve_clap_item(tree, tree.args_index, payload, path)
                    args_links << {args, current_enum, name}
                    if field_type = tree.args_subcommand[args]?
                      link.call(resolve_clap_item(tree, tree.enum_index, field_type, args[0, args.rindex!("::")]), current_enum, name)
                    end
                  end
                end
              elsif code.matches?(/^[A-Z]\w*/)
                scanner.consume_command_name
              end
            elsif entry_depth == enum_depth + 1 && subcommand_field && (name = variant) &&
                  (fm = code.match(SUBCOMMAND_FIELD_RE))
              # Inline variant: `Jwks { #[command(subcommand)] action: JwksAction }`.
              link.call(resolve_clap_item(tree, tree.enum_index, fm[1], path), current_enum, name)
            end
          end

          depth += code.count('{') - code.count('}')
          if current_enum && depth < enum_depth
            current_enum = nil
            scanner.consume_command_name
          end
        end
      end

      # Pass 3: walk down from the root enums, one base per distinct path.
      # The roots are the enums a Parser's subcommand field names and those
      # no variant nests. A cycle back to the root (`As(AsArgs)` holding the
      # top-level enum again) adopts every enum, so the Parser's field is
      # what anchors it. An enum only reachable through a cycle nothing else
      # enters seeds a walk of its own.
      roots = parser_fields.compact_map { |type, path| resolve_clap_item(tree, tree.enum_index, type, path) }
      roots.concat(tree.enums.keys.reject { |key| adopted.includes?(key) })
      roots.each { |key| walk_clap_tree(tree, children, key, "cli://#{tree.enums[key]}", [key]) }
      tree.enums.each do |key, binary|
        walk_clap_tree(tree, children, key, "cli://#{binary}", [key]) unless tree.enum_bases.has_key?(key)
      end

      flatten_children = {} of String => Array(String)
      parser_flatten_fields.each do |type, path|
        next unless args = resolve_clap_item(tree, tree.args_index, type, path)
        urls = tree.args_urls[args] ||= [] of String
        root_url = "cli://#{tree.binaries[path]}"
        urls << root_url if urls.size < MAX_COMMAND_BASES && !urls.includes?(root_url)
      end
      args_flatten_fields.each do |parent, type, path|
        next unless child = resolve_clap_item(tree, tree.args_index, type, path)
        next if parent == child
        (flatten_children[parent] ||= [] of String) << child
      end

      args_links.each do |args, parent, name|
        urls = tree.args_urls[args] ||= [] of String
        tree.enum_bases[parent].each do |base|
          url = "#{base}/#{name}"
          urls << url if urls.size < MAX_COMMAND_BASES && !urls.includes?(url)
        end
      end

      # Propagate each known URL through flatten edges once. The queue handles
      # nested/shared Args and terminates on cycles through URL deduplication.
      flatten_queue = [] of Tuple(String, String)
      tree.args_urls.each do |args, urls|
        urls.each { |url| flatten_queue << {args, url} }
      end
      queue_index = 0
      while queue_index < flatten_queue.size
        parent, url = flatten_queue[queue_index]
        queue_index += 1
        (flatten_children[parent]? || [] of String).each do |child|
          urls = tree.args_urls[child] ||= [] of String
          next if urls.includes?(url) || urls.size >= MAX_COMMAND_BASES
          urls << url
          flatten_queue << {child, url}
        end
      end

      tree
    end

    private def walk_clap_tree(tree : ClapTree, children : Hash(String, Array(Tuple(String, String))),
                               key : String, base : String, stack : Array(String))
      bases = tree.enum_bases[key] ||= [] of String
      return if bases.size >= MAX_COMMAND_BASES || bases.includes?(base)
      bases << base
      (children[key]? || [] of Tuple(String, String)).each do |(child, name)|
        walk_clap_tree(tree, children, child, "#{base}/#{name}", stack + [child]) unless stack.includes?(child)
      end
    end

    # The key of the item a type path names, seen from `from_path`. A
    # module-qualified path (`run::Args`, `crate::cmd::Run`) must match the
    # item's file (`src/run.rs`, `src/cmd/mod.rs`); a bare name prefers the
    # same file, then the same crate. Ambiguity resolves to nothing.
    private def resolve_clap_item(tree : ClapTree, index : Hash(String, Array(String)),
                                  type_path : String, from_path : String) : String?
      segments = type_path.split("::").reject { |segment| segment.empty? || segment.in?("crate", "self", "super") }
      return unless (name = segments.pop?) && (paths = index[name]?)

      candidates = if segments.empty?
                     paths.includes?(from_path) ? [from_path] : paths
                   else
                     suffix = "/#{segments.join('/')}"
                     paths.select { |path| path.rchop(".rs").rchop("/mod").ends_with?(suffix) }
                   end
      if candidates.size > 1
        candidates = candidates.select { |path| tree.binaries[path]? == tree.binaries[from_path]? }
      end
      "#{candidates.first}::#{name}" if candidates.size == 1
    end

    private def scan(lines : Array(String), path : String, binary : String,
                     root_url : String, endpoints : Hash(String, Endpoint), emit_env : Bool,
                     tree : ClapTree, global_params : Hash(String, Array(Param)))
      depth = 0
      item_kind : Symbol? = nil # :parser | :subcommand | :args
      current_enum : String? = nil
      current_enum_bases = [root_url]
      item_body_depth = -1
      item_entered = false
      # clap/structopt make every plain field an argument; argh (`FromArgs`)
      # needs an `#[argh(...)]` attribute on each one.
      item_implicit_args = false
      current_cmds = [root_url]
      scanner = AttributeScanner.new

      # getopts has no subcommand concept: a receiver-variable map (not a
      # sticky cursor) links each `Options::new()` binding to the command
      # URL its `opt*` calls should attach to (always root_url today, but
      # keeps the same variable-scoping shape as the other CLI analyzers).
      getopts_vars = {} of String => String

      lines.each_with_index do |line, index|
        entry_depth = depth
        line_no = index + 1
        code = scanner.process_line(line)

        # derive + item entry (only while not already inside a derive item).
        if item_kind.nil?
          if (derive = scanner.pending_derive) && (im = code.match(ITEM_RE))
            if kind = classify_derive(derive)
              item_kind = kind
              item_implicit_args = !derive.includes?("FromArgs")
              key = "#{path}::#{im[1]}"
              if kind == :subcommand
                current_enum = key
                current_enum_bases = tree.enum_bases[key]? || [root_url]
                current_cmds = current_enum_bases
              elsif kind == :args
                # argh uses `FromArgs` on its top-level parser as well as on
                # its nested argument structs. Preserve its existing root
                # behavior; Clap `Args` structs need an explicit parent URL.
                current_cmds = derive.includes?("FromArgs") ? [root_url] : (tree.args_urls[key]? || [] of String)
              else
                current_cmds = [root_url]
              end
              opened = code.count('{')
              # The body may open on this line (`struct X {`) or the next
              # (`struct X\n{`). Only mark the item "entered" once its brace
              # is actually seen, so the teardown guard below can't fire on
              # the declaration line and drop the whole item.
              item_body_depth = opened > 0 ? entry_depth + opened : entry_depth + 1
              item_entered = opened > 0
            end
            scanner.consume_derive
          elsif code.match(ITEM_RE)
            scanner.consume_derive
          end
        end

        if item_kind
          # subcommand enum: a variant at the enum-body level opens a command.
          if item_kind == :subcommand && entry_depth == item_body_depth
            if vm = code.match(VARIANT_RE)
              # clap renames CamelCase variants to kebab-case by default
              # (`BuildProject` -> `build-project`); an explicit
              # `#[command(name = "...")]` wins.
              name = vm[1]? || scanner.consume_command_name || camel_to_kebab(vm[2])
              payload = vm[3]?
              nested = payload && resolve_clap_item(tree, tree.enum_index, payload, path)
              # A variant whose payload is itself the nested enum is only a
              # path segment; one wrapping an Args struct or inline fields is
              # a command of its own (its flags, and with `Option<_>` it runs).
              unless nested && nested != current_enum
                current_cmds = current_enum_bases.map { |base| "#{base}/#{name}" }
                current_cmds.each { |url| fetch_endpoint(endpoints, url, path, line_no) }
              end
            elsif code.matches?(/^[A-Z]\w*/)
              scanner.consume_command_name
            end
          end

          if fm = code.match(FIELD_RE)
            if !scanner.pending_attrs.empty?
              scanner.pending_attrs.each do |attr|
                current_cmds.each { |url| apply_field(attr, fm[1], url, path, line_no, endpoints, global_params) }
              end
              scanner.clear_attrs
            elsif item_implicit_args && item_entered && entry_depth == item_body_depth && item_kind != :subcommand
              # A field with no attribute at all: an implicit positional.
              unless scanner.pending_non_arg?
                current_cmds.each { |url| fetch_endpoint(endpoints, url, path, line_no).push_param(Param.new(kebab(fm[1]), "", "argument")) }
              end
              scanner.clear_attrs
            end
          end
        end

        # getopts: bind `let mut opts = Options::new();` to the current
        # binary's root command, then attribute each `opts.optopt(...)` /
        # `optflag(...)` / `optflagopt(...)` / `optmulti(...)` / `reqopt(...)`
        # call to that same receiver via the variable map.
        if nm = line.match(GETOPTS_NEW_RE)
          getopts_vars[nm[1]] = root_url
        end
        if cm = line.match(GETOPTS_CALL_RE)
          if url = getopts_vars[cm[1]]?
            short = cm[2]
            long = cm[3]
            name = long.empty? ? short : long
            fetch_endpoint(endpoints, url, path, line_no).push_param(Param.new(name, "", "flag")) unless name.empty?
          end
        end

        # builtin env reads (gated).
        if emit_env
          line.scan(ENV_VAR_RE) do |env_match|
            fetch_endpoint(endpoints, root_url, path, line_no).push_param(Param.new(env_match[1], "", "env"))
          end
        end

        depth += code.count('{') - code.count('}')
        item_entered = true if item_kind && !item_entered && depth >= item_body_depth
        if item_kind && item_entered && depth < item_body_depth
          item_kind = nil
          item_entered = false
          current_cmds = [root_url]
          scanner.reset_for_new_item
        elsif item_kind == :subcommand && depth == item_body_depth
          current_cmds = current_enum_bases
        end
      end
    end

    private def classify_derive(derive : String) : Symbol?
      return :parser if derive.includes?("Parser") || derive.includes?("StructOpt")
      return :subcommand if derive.includes?("Subcommand")
      return :args if derive.includes?("Args") || derive.includes?("FromArgs")
      nil
    end

    # Resolves one struct field's clap/argh attribute into a flag/argument
    # (plus any env binding) on the given command.
    private def apply_field(attr : Tuple(Symbol, String), field : String, url : String,
                            path : String, line_no : Int32, endpoints : Hash(String, Endpoint),
                            global_params : Hash(String, Array(Param)))
      kind, body = attr
      unquoted_body = body.gsub(/"(?:\\.|[^"\\])*"/, "")
      return if unquoted_body.matches?(/\b(?:subcommand|flatten|skip)\b/)
      ep = fetch_endpoint(endpoints, url, path, line_no)
      global_key = if kind == :clap && unquoted_body.matches?(/\bglobal\s*=\s*true\b/)
                     cli_endpoint_key(path, url)
                   end

      if kind == :argh
        if body.includes?("positional")
          push_field_param(ep, Param.new(kebab(field), "", "argument"), global_key, global_params)
        elsif body.includes?("option") || body.includes?("switch")
          push_field_param(ep, Param.new(kebab(field), "", "flag"), global_key, global_params)
        end
        return
      end

      # clap / structopt
      if env = body.match(/\benv\s*=\s*"([^"]+)"/)
        push_field_param(ep, Param.new(env[1], "", "env"), global_key, global_params)
      end
      if long = body.match(/\blong\s*=\s*"([^"]+)"/)
        push_field_param(ep, Param.new(long[1], "", "flag"), global_key, global_params)
      elsif body.matches?(/\blong\b/) || body.matches?(/\bshort\b/)
        push_field_param(ep, Param.new(kebab(field), "", "flag"), global_key, global_params)
      elsif !body.matches?(/\benv\s*=/)
        # No long/short and not a pure env binding: a positional argument.
        push_field_param(ep, Param.new(kebab(field), "", "argument"), global_key, global_params)
      end
    end

    private def push_field_param(endpoint : Endpoint, param : Param, global_key : String?,
                                 global_params : Hash(String, Array(Param)))
      endpoint.push_param(param)
      return unless key = global_key

      params = global_params[key] ||= [] of Param
      params << param unless params.any? { |existing| existing.name == param.name && existing.request_type == param.request_type }
    end

    # Clap global arguments are available on every descendant command. Apply
    # them after all source files have been scanned so declaration order and
    # cross-file subcommands do not affect the result. Walking URL ancestors
    # makes this proportional to command depth rather than the product of
    # commands and global arguments.
    private def apply_global_params(endpoints : Hash(String, Endpoint), global_params : Hash(String, Array(Param)))
      return if global_params.empty?

      endpoints.each do |key, endpoint|
        separator = key.rindex(CliEndpointSupport::KEY_SEP) || next
        scope = key[0, separator + 1]
        url = endpoint.url

        loop do
          if params = global_params["#{scope}#{url}"]?
            params.each { |param| endpoint.push_param(param) }
          end

          slash = url.rindex('/')
          break unless slash && slash > "cli://".size
          url = url[0, slash]
        end
      end
    end

    private def kebab(name : String) : String
      name.gsub('_', '-')
    end

    # CamelCase -> kebab-case, matching clap's default subcommand renaming
    # (`BuildProject` -> `build-project`, `Serve` -> `serve`).
    private def camel_to_kebab(name : String) : String
      result = String::Builder.new
      name.each_char_with_index do |ch, i|
        result << '-' if ch.uppercase? && i > 0
        result << ch.downcase
      end
      result.to_s
    end

    # Maps each Cargo manifest directory to its binary name ([[bin]] name when
    # present, else the [package] name).
    private def collect_cargo_binaries : Array(Tuple(String, String))
      out = [] of Tuple(String, String)
      get_files_by_extension(".toml").each do |path|
        next unless File.basename(path) == "Cargo.toml"
        begin
          content = read_file_content(path)
        rescue
          next
        end
        name = content.match(/\[\[bin\]\][^\[]*?name\s*=\s*"([^"]+)"/m).try(&.[1]) ||
               content.match(/\[package\][^\[]*?name\s*=\s*"([^"]+)"/m).try(&.[1])
        next unless name
        out << {name, Noir::PathScope.expand(File.dirname(path))}
      end
      out.sort_by! { |(_n, dir)| -dir.size }
      out
    end
  end
end
