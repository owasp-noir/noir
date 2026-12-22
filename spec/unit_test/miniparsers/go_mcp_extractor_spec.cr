require "spec"
require "../../../src/miniparsers/go_mcp_extractor"

describe Noir::GoMcpExtractor do
  it "extracts cross-package and same-package generic tool wrappers" do
    registry = <<-GO
      package tools

      import (
        "context"
        "github.com/modelcontextprotocol/go-sdk/mcp"
      )

      type Deps struct{}

      func stripTitle(tool *mcp.Tool) *mcp.Tool { return tool }

      func Register[In, Out any](
        srv *mcp.Server,
        deps Deps,
        tool *mcp.Tool,
        handler func(ctx context.Context, input In) (Out, error),
      ) {
        mcp.AddTool(srv, stripTitle(tool), func(ctx context.Context, _ *mcp.CallToolRequest, input In) (*mcp.CallToolResult, any, error) {
          _, err := handler(ctx, input)
          return nil, nil, err
        })
      }

      func RegisterRaw[In any](
        srv *mcp.Server,
        deps Deps,
        tool *mcp.Tool,
        handler func(ctx context.Context, input In) (*mcp.CallToolResult, error),
      ) {
        mcp.AddTool(srv, tool, func(ctx context.Context, _ *mcp.CallToolRequest, input In) (*mcp.CallToolResult, any, error) {
          res, err := handler(ctx, input)
          return res, nil, err
        })
      }
      GO

    batch = <<-GO
      package tools

      import (
        "context"
        "github.com/modelcontextprotocol/go-sdk/mcp"
      )

      type batchInput struct {
        Calls       []string `json:"calls"`
        StopOnError bool     `json:"stop_on_error,omitempty"`
      }

      func registerBatch(srv *mcp.Server, deps Deps) {
        RegisterRaw(srv, deps, &mcp.Tool{Name: "batch_read"}, func(ctx context.Context, in batchInput) (*mcp.CallToolResult, error) {
          return nil, nil
        })
      }
      GO

    system = <<-GO
      package system

      import (
        "context"
        "example.com/app/pkg/other"
        "example.com/app/pkg/tools"
        "github.com/modelcontextprotocol/go-sdk/mcp"
      )

      type notifyInput struct {
        Title   string `json:"title,omitempty"`
        Message string `json:"message"`
      }

      type pingInput struct {
        Target string `json:"target"`
      }

      func handlePing(ctx context.Context, in pingInput) (string, error) { return "", nil }

      func RegisterAll(srv *mcp.Server, deps tools.Deps) {
        tools.Register(srv, deps, &mcp.Tool{Name: "notify"}, func(ctx context.Context, in notifyInput) (string, error) {
          return "", nil
        })
        tools.Register[pingInput, string](srv, deps, &mcp.Tool{Name: "ping"}, handlePing)
        other.Register(srv, &mcp.Tool{Name: "ignored"}, nil)
      }
      GO

    other = <<-GO
      package other

      import "github.com/modelcontextprotocol/go-sdk/mcp"

      func Register(srv *mcp.Server, tool *mcp.Tool, h any) {}
      GO

    sources = {
      "pkg/tools/registry.go"      => registry,
      "pkg/tools/batch.go"         => batch,
      "pkg/tools/system/system.go" => system,
      "pkg/other/other.go"         => other,
    }
    import_dirs = {
      "example.com/app/pkg/tools" => "pkg/tools",
      "example.com/app/pkg/other" => "pkg/other",
    }
    structs = Noir::GoStructFields::Index.new(sources, import_dirs)
    wrappers = Noir::GoMcpExtractor.discover_wrappers(sources)

    wrappers.keys.sort!.should eq([{"pkg/tools", "Register"}, {"pkg/tools", "RegisterRaw"}])

    Noir::GoMcpExtractor.may_call_wrapper?("pkg/tools/batch.go", batch, wrappers, import_dirs).should be_true
    Noir::GoMcpExtractor.may_call_wrapper?("pkg/tools/system/system.go", system, wrappers, import_dirs).should be_true
    Noir::GoMcpExtractor.may_call_wrapper?("pkg/other/other.go", other, wrappers, import_dirs).should be_false

    registry_regs = Noir::GoMcpExtractor.extract(registry, "pkg/tools/registry.go", structs, wrappers: wrappers, import_dirs: import_dirs)
    registry_regs.should be_empty

    batch_regs = Noir::GoMcpExtractor.extract(batch, "pkg/tools/batch.go", structs, wrappers: wrappers, import_dirs: import_dirs)
    batch_regs.map { |r| {r.kind, r.name, r.params} }.should eq([
      {"tool", "batch_read", ["calls", "stop_on_error"]},
    ])

    system_regs = Noir::GoMcpExtractor.extract(system, "pkg/tools/system/system.go", structs, wrappers: wrappers, import_dirs: import_dirs)
    system_regs.map { |r| {r.kind, r.name, r.params} }.should eq([
      {"tool", "notify", ["title", "message"]},
      {"tool", "ping", ["target"]},
    ])
  end

  it "supports non-generic wrappers with a fixed package server and prompt/resource wrappers" do
    source = <<-GO
      package app

      import (
        "context"
        "github.com/modelcontextprotocol/go-sdk/mcp"
      )

      var shared = mcp.NewServer(&mcp.Implementation{Name: "inventory"}, nil)

      type queryInput struct {
        Query string `json:"query"`
      }

      func addSharedTool[In any](tool *mcp.Tool, h func(context.Context, In) (any, error)) {
        mcp.AddTool(shared, tool, func(ctx context.Context, _ *mcp.CallToolRequest, in In) (*mcp.CallToolResult, any, error) {
          _, err := h(ctx, in)
          return nil, nil, err
        })
      }

      func addPrompt(srv *mcp.Server, p *mcp.Prompt, h mcp.PromptHandler) {
        srv.AddPrompt(p, h)
      }

      func wire(srv *mcp.Server) {
        addSharedTool(&mcp.Tool{Name: "search"}, func(ctx context.Context, in queryInput) (any, error) { return nil, nil })
        addPrompt(srv, &mcp.Prompt{
          Name: "summarize",
          Arguments: []*mcp.PromptArgument{
            {Name: "style"},
          },
        }, nil)
      }
      GO

    sources = {"app/server.go" => source}
    structs = Noir::GoStructFields::Index.new(sources, {} of String => String)
    wrappers = Noir::GoMcpExtractor.discover_wrappers(sources)

    regs = Noir::GoMcpExtractor.extract(source, "app/server.go", structs, wrappers: wrappers)
    regs.map { |r| {r.kind, r.server, r.name, r.params} }.should eq([
      {"tool", "inventory", "search", ["query"]},
      {"prompt", nil, "summarize", ["style"]},
    ])
  end
  it "matches method handlers by receiver type and ignores imported functions" do
    source = <<-GO
      package app
      import (
        "context"
        "example.com/remote"
        "github.com/modelcontextprotocol/go-sdk/mcp"
      )
      type firstInput struct { First string `json:"first"` }
      type secondInput struct { Second string `json:"second"` }
      type First struct{}
      type Second struct{}
      type Unrelated struct{}
      func (h *First) Handle(ctx context.Context, req *mcp.CallToolRequest, in firstInput) (*mcp.CallToolResult, any, error) { return nil, nil, nil }
      func (h Second) Handle(ctx context.Context, req *mcp.CallToolRequest, in secondInput) (*mcp.CallToolResult, any, error) { return nil, nil, nil }
      func (h Unrelated) Remote(ctx context.Context, req *mcp.CallToolRequest, in firstInput) (*mcp.CallToolResult, any, error) { return nil, nil, nil }
      func wire(srv *mcp.Server, first *First, second Second) {
        mcp.AddTool(srv, &mcp.Tool{Name: "first"}, first.Handle)
        mcp.AddTool(srv, &mcp.Tool{Name: "second"}, second.Handle)
        mcp.AddTool(srv, &mcp.Tool{Name: "remote"}, remote.Remote)
      }
      GO
    sources = {"app/server.go" => source}
    structs = Noir::GoStructFields::Index.new(sources, {} of String => String)
    regs = Noir::GoMcpExtractor.extract(source, "app/server.go", structs)
    regs.map { |r| {r.name, r.params} }.should eq([
      {"first", ["first"]},
      {"second", ["second"]},
      {"remote", [] of String},
    ])
  end

  it "ignores wrapper names and import aliases shadowed by local bindings" do
    registry = <<-GO
      package tools
      import "github.com/modelcontextprotocol/go-sdk/mcp"
      func Register(srv *mcp.Server, p *mcp.Prompt, h mcp.PromptHandler) { srv.AddPrompt(p, h) }
      func wire(srv *mcp.Server) {
        Register(srv, &mcp.Prompt{Name: "real"}, nil)
        Register := func(*mcp.Server, *mcp.Prompt, mcp.PromptHandler) {}
        Register(srv, &mcp.Prompt{Name: "local"}, nil)
      }
      func shadow(srv *mcp.Server, Register func(*mcp.Server, *mcp.Prompt, mcp.PromptHandler)) {
        Register(srv, &mcp.Prompt{Name: "parameter"}, nil)
      }
      GO
    caller = <<-GO
      package app
      import (
        "example.com/app/tools"
        "github.com/modelcontextprotocol/go-sdk/mcp"
      )
      type noop struct{}
      func (n noop) Register(*mcp.Server, *mcp.Prompt, mcp.PromptHandler) {}
      func wire(srv *mcp.Server) {
        tools.Register(srv, &mcp.Prompt{Name: "imported"}, nil)
        tools := noop{}
        tools.Register(srv, &mcp.Prompt{Name: "method"}, nil)
      }
      GO
    sources = {"tools/registry.go" => registry, "app/server.go" => caller}
    imports = {"example.com/app/tools" => "tools"}
    structs = Noir::GoStructFields::Index.new(sources, imports)
    wrappers = Noir::GoMcpExtractor.discover_wrappers(sources)
    Noir::GoMcpExtractor.extract(registry, "tools/registry.go", structs, wrappers: wrappers, import_dirs: imports)
      .map(&.name).should eq(["real"])
    Noir::GoMcpExtractor.extract(caller, "app/server.go", structs, wrappers: wrappers, import_dirs: imports)
      .map(&.name).should eq(["imported"])
  end

  it "traces descriptor assignments before matching wrapper parameters" do
    source = <<-GO
      package app
      import "github.com/modelcontextprotocol/go-sdk/mcp"
      func Reassigned(srv *mcp.Server, p *mcp.Prompt, replacement *mcp.Prompt) {
        p = replacement
        srv.AddPrompt(p, nil)
      }
      func Shadowed(srv *mcp.Server, p *mcp.Prompt) {
        {
          p := &mcp.Prompt{Name: "fixed"}
          srv.AddPrompt(p, nil)
        }
      }
      func Aliased(srv *mcp.Server, p *mcp.Prompt) {
        alias := p
        srv.AddPrompt(alias, nil)
      }
      func wire(srv *mcp.Server) {
        Reassigned(srv, &mcp.Prompt{Name: "unused"}, &mcp.Prompt{Name: "replacement"})
        Aliased(srv, &mcp.Prompt{Name: "alias"})
      }
      GO
    sources = {"app/server.go" => source}
    structs = Noir::GoStructFields::Index.new(sources, {} of String => String)
    wrappers = Noir::GoMcpExtractor.discover_wrappers(sources)
    wrappers.has_key?({"app", "Shadowed"}).should be_false
    regs = Noir::GoMcpExtractor.extract(source, "app/server.go", structs, wrappers: wrappers)
    regs.map(&.name).should eq(["fixed", "replacement", "alias"])
  end
end
