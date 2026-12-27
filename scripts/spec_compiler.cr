# Linux build driver for memory-constrained CLI and spec builds. Import only
# the compiler libraries used here. The command line tools require extra shards.
# Declare the binding and MetaVar flags before the pointer fields.
# They fit after the type ID on x86-64, saving a word per MetaVar.
module Crystal
  abstract class ASTNode
    @dirty : Bool
    @closured : Bool = false
    @meta_flags : UInt8 = 0_u8
  end

  class MetaVar < ASTNode
    # Crystal 1.22 writes @closured directly. The other flags are accessed
    # only through these properties. Reject changes to their defaults.
    private macro property?(flag)
      {% masks = {nil_if_read: 1_u8, assigned_to: 2_u8, mutably_closured: 4_u8} %}
      {% unless flag.is_a?(Assign) && flag.value == false && masks[flag.target.id] %}
        {% raise "Unsupported Crystal MetaVar property: #{flag}" %}
      {% end %}
      {% mask = masks[flag.target.id] %}

      def {{ flag.target }}?
        @meta_flags.bits_set?({{ mask }})
      end

      def {{ flag.target }}=(value : Bool)
        @meta_flags = value ? @meta_flags | {{ mask }} : @meta_flags & ~{{ mask }}
      end
    end
  end

  # Keep the flag next to the 32-bit name length instead of after a pointer.
  class Call < ASTNode
    @name_size : Int32
    @uses_with_scope : Bool
  end
end

require "compiler/crystal/formatter"
require "compiler/crystal/annotatable"
require "compiler/crystal/program"
require "compiler/crystal/compiler"
require "compiler/crystal/config"
require "compiler/crystal/crystal_path"
require "compiler/crystal/error"
require "compiler/crystal/exception"
require "compiler/crystal/macros"
require "compiler/crystal/progress_tracker"
require "compiler/crystal/semantic"
require "compiler/crystal/syntax"
require "compiler/crystal/types"
require "compiler/crystal/util"
require "compiler/crystal/warnings"
require "compiler/crystal/macros/*"
require "compiler/crystal/codegen/*"
require "compiler/crystal/tools/dependencies"

# CompilerError references these two CLI exit codes.
enum Crystal::Command::Exit
  FAILURE     = 1
  USAGE_ERROR = 2
end

# Omit local SSA names. Symbols needed by the linker are preserved.
lib LibLLVM
  fun free_module = LLVMDisposeModule(mod : ModuleRef)
  fun discard_names = LLVMContextSetDiscardValueNames(ctx : ContextRef, discard : Int32)
end

class LLVM::Context
  def initialize(@unwrap : LibLLVM::ContextRef, @dispose_on_finalize = true)
    previous_def
    LibLLVM.discard_names(self, 1)
  end
end

# Crystal normally optimizes macro executables for repeated use. The three
# short-lived generators in a cold Noir build spend longer optimizing than
# running. Preserve the release flag they see while skipping LLVM passes.
class Crystal::Program
  def host_compiler
    host = previous_def
    if host.release?
      host.flags = host.flags + ["release"]
      host.optimization_mode = Crystal::Compiler::OptimizationMode::O0
    end
    host
  end

  def macro_compile(filename)
    previous_def
  ensure
    # macro_run caches the executable. Release the nested compiler and
    # its typed program once the dependency record has been written.
    @host_compiler = nil
  end

  def release_inference_state
    # Declarations visited directly are source templates. Instantiated
    # methods and proc literals are visited through their bodies instead.
    cleanup_transformer.declarations.each(&.body=(Crystal::Nop.new))
    cleanup_transformer.calls.each &.release_inference_state
    @cleanup_transformer = nil
  end
end

# Most calls resolve to exactly one typed definition. Crystal reads
# the result array and replaces it on re-resolution. Share that array
# between calls to the same definition, leaving dispatch lists alone.
class Crystal::Def
  @single_target : Array(Def)?

  def single_target(matches : Array(Def))
    @single_target ||= matches
  end
end

# Record calls during the compiler's existing walk. The parent visitor and
# variable snapshots are needed until inference and cleanup have both
# finished. Code generation uses the resolved target definitions.
class Crystal::CleanupTransformer
  getter declarations = [] of Crystal::Def

  def transform(node : Crystal::Def)
    declarations << node
    previous_def
  end

  getter calls = [] of Crystal::Call

  def transform(node : Crystal::Call)
    calls << node
    previous_def
  end
end

class Crystal::Call
  def lookup_matches
    matches = previous_def
    return matches unless matches && matches.size == 1
    matches.first.single_target(matches)
  end

  def release_inference_state
    @parent_visitor = nil
    @before_vars = nil
  end
end

class Crystal::Program
  property batch_path : String?
  getter objects = [] of String

  def save_batch(mod)
    mod.target = target_machine.triple
    name = "#{batch_path}.#{objects.size}"
    raise "Cannot write bitcode" unless mod.write_bitcode_to_file(name + ".bc") == 0
    objects << name + ".o"
  end
end

module Crystal
  # Each AST node has two binding lists. Keep zero or one entry in
  # a single pointer. Two entries share one allocation without a
  # separate array buffer. Larger lists grow as usual.
  struct CompactNodeList
    include Enumerable(ASTNode)

    private class Pair
      getter first : ASTNode
      getter second : ASTNode

      def initialize(@first, @second)
      end
    end

    @entries : (ASTNode | Pair | Array(ASTNode))?

    def each(& : ASTNode ->)
      case entries = @entries
      when ASTNode
        yield entries
      when Pair
        yield entries.first
        yield entries.second
      when Array
        entries.each { |node| yield node }
      end
    end

    def size
      case entries = @entries
      when ASTNode
        1
      when Pair
        2
      when Array
        entries.size
      else
        0
      end
    end

    def push(node : ASTNode) : self
      case entries = @entries
      when Nil
        @entries = node
      when ASTNode
        @entries = Pair.new(entries, node)
      when Pair
        @entries = [entries.first, entries.second, node] of ASTNode
      when Array
        entries << node
      end
      self
    end

    def reject!(& : ASTNode ->) : self
      case entries = @entries
      when ASTNode
        @entries = nil if yield entries
      when Pair
        if yield entries.first
          @entries = (yield entries.second) ? nil : entries.second
        elsif yield entries.second
          @entries = entries.first
        end
      when Array
        entries.reject! { |node| yield node }
      end
      self
    end

    def concat(nodes : Enumerable(ASTNode)) : self
      nodes.each { |node| push node }
      self
    end
  end

  # Emit declarations on first use and drain reachable methods before
  # advancing to the next top-level expression. Deferring until the end
  # would skip Crystal's guards for reads before constant initialization.
  class CodeGenVisitor
    BATCH_SIZE = 2000

    @draining = false
    @active : ModuleInfo?
    @count = 0
    @queued = Set(String).new
    @pending = Deque({String, Def, Type}).new

    def target_def_fun(target_def, self_type) : LLVMTypedFunction
      return previous_def unless @program.batch_path
      return previous_def if target_def.is_a?(External)

      name = target_def.mangled_name(@program, self_type)
      if @queued.add?(name)
        @pending << {name, target_def, self_type}
        unless @draining
          @draining = true
          drain_queue
          @draining = false
        end
      end
      typed_fun?(@llvm_mod, name) || with_cloned_context do
        codegen_fun_signature(name, target_def, self_type, false, false)
        LLVMTypedFunction.new(context.fun_type, context.fun)
      end
    end

    # Lambdas can be large, especially when the suite contains thousands of
    # example blocks. Emit them in the batch while their closure is active.
    def codegen_fun(mangled_name, target_def, self_type, is_exported_fun = false, fun_module_info = type_module(self_type), is_fun_literal = false, is_closure = false)
      return previous_def unless @program.batch_path && is_fun_literal
      outer = !@draining
      @draining = true
      info = @active ||= new_batch
      emitted = previous_def(mangled_name, target_def, self_type, is_exported_fun, info, is_fun_literal, is_closure)
      result = check_mod_fun(info.mod, mangled_name, emitted)
      @count += 1
      if outer
        flush_batch if @count >= BATCH_SIZE
        drain_queue
        @draining = false
      end
      result
    end

    # A call from this batch may have already created the declaration.
    def setup_context_fun(mangled_name, target_def, llvm_args_types, llvm_return_type) : Nil
      if @program.batch_path && (decl = typed_fun?(@llvm_mod, mangled_name))
        context.fun = decl.func
        context.fun_type = decl.type
        return
      end
      previous_def
    end

    def codegen_typeinfo : Nil
      flush_batch if @active
      previous_def
    end

    # LLVM caches structure layouts by type address. Keep one context
    # and type table alive until all modules have been written.
    private def new_batch
      ctx = @main_llvm_context
      mod = configure_module(ctx.new_module("batch"))
      ModuleInfo.new(mod, @main_llvm_typer, new_builder(ctx))
    end

    private def drain_queue
      until @pending.empty?
        info = @active ||= new_batch
        name, method, owner = @pending.shift
        codegen_fun(name, method, owner, fun_module_info: info)
        @count += 1
        flush_batch if @count >= BATCH_SIZE
      end
    end

    private def flush_batch
      info = @active || raise "No active batch"
      mod = info.mod
      @active = nil
      @count = 0
      mod.verify
      @program.save_batch(mod)
      # Forget cached values before disposing the module that owns them.
      @fun_types.reject! { |key, _| key[0] == mod }
      @strings.reject! { |key, _| key.mod == mod }
      LibLLVM.free_module(mod)
    end
  end
end

lib LibGC
  fun collect_and_unmap = GC_gcollect_and_unmap
end

class Crystal::Compiler
  def frontend(source, output)
    self.debug = Crystal::Debug::None
    self.link_flags = "-Wl,--no-export-dynamic"
    # Macro generators still use a single module.
    self.single_module = true
    self.no_codegen = true
    result = compile(source, output)
    warnings.infos.each { |warning| STDERR.puts warning }
    result.program.release_inference_state
    LibGC.collect_and_unmap
    result.program.batch_path = output
    mod = result.program.codegen(result.node, single_module: false, debug: debug)[""].mod
    result.program.save_batch(mod)
    linker, command, _ = linker_command(result.program, result.program.objects, output, nil)
    # Release the typed program before starting native workers.
    Process.exec(PROGRAM_NAME, ["--native", linker, command] + result.program.objects)
  end

  def native(linker, command, objects)
    # Pop the largest remaining module first. Fibers share this queue on
    # one Crystal thread. The LLVM work runs in separate processes.
    jobs = objects.sort_by { |obj| File.size(obj[0...-2] + ".bc") }
    results = Channel(Bool).new
    count = Math.min(jobs.size, 4)
    count.times do
      spawn do
        success = true
        begin
          while obj = jobs.pop?
            status = Process.run(PROGRAM_NAME, ["--emit", obj], output: :inherit, error: :inherit)
            unless status.success?
              success = false
              break
            end
          end
        rescue ex
          STDERR.puts ex
          success = false
        ensure
          results.send(success)
        end
      end
    end
    failed = false
    count.times { failed = true unless results.receive }
    raise "Failed to compile bitcode" if failed
    run_linker(linker, command, objects)
  end

  def emit(obj)
    buffer = LLVM::MemoryBuffer.from_file(obj[0...-2] + ".bc")
    mod = LLVM::Module.parse(buffer, LLVM::Context.new)
    target_machine.emit_obj_to_file(mod, obj)
  end
end

begin
  compiler = Crystal::Compiler.new
  case ARGV[0]
  when "--native"
    compiler.native(ARGV[1], ARGV[2], ARGV[3..])
  when "--emit"
    compiler.emit(ARGV[1])
  else
    source = Crystal::Compiler::Source.new(File.expand_path(ARGV[0]), STDIN.gets_to_end)
    compiler.frontend(source, File.expand_path(ARGV[1]))
  end
rescue ex : Crystal::CodeError | Crystal::CompilerError
  STDERR.puts ex
  exit 1
end
