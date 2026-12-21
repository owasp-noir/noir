package tools

import (
	"context"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

type Dependencies struct{}

func stripDuplicateTitle(tool *mcp.Tool) *mcp.Tool {
	return tool
}

func Register[In, Out any](
	srv *mcp.Server,
	deps Dependencies,
	tool *mcp.Tool,
	handler func(ctx context.Context, input In) (Out, error),
) {
	mcp.AddTool(srv, stripDuplicateTitle(tool), func(ctx context.Context, _ *mcp.CallToolRequest, input In) (*mcp.CallToolResult, any, error) {
		_, err := handler(ctx, input)
		return nil, nil, err
	})
}

func RegisterRaw[In any](
	srv *mcp.Server,
	deps Dependencies,
	tool *mcp.Tool,
	handler func(ctx context.Context, input In) (*mcp.CallToolResult, error),
) {
	mcp.AddTool(srv, stripDuplicateTitle(tool), func(ctx context.Context, _ *mcp.CallToolRequest, input In) (*mcp.CallToolResult, any, error) {
		res, err := handler(ctx, input)
		return res, nil, err
	})
}

func RegisterPrompt(srv *mcp.Server, prompt *mcp.Prompt, handler mcp.PromptHandler) {
	srv.AddPrompt(prompt, handler)
}
