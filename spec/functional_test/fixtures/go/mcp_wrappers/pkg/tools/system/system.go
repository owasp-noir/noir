package system

import (
	"context"

	"example.com/mcpwrappers/pkg/other"
	"example.com/mcpwrappers/pkg/tools"
	"github.com/modelcontextprotocol/go-sdk/mcp"
)

type notifyInput struct {
	Title   string `json:"title,omitempty"`
	Message string `json:"message"`
}

type clipboardInput struct {
	Text string `json:"text"`
}

type clipboardOutput struct {
	Status string `json:"status"`
}

func writeClipboard(ctx context.Context, in clipboardInput) (clipboardOutput, error) {
	return clipboardOutput{Status: "ok"}, nil
}

func Register(srv *mcp.Server, deps tools.Dependencies) {
	tools.Register(srv, deps, &mcp.Tool{
		Name: "notify",
	}, func(ctx context.Context, in notifyInput) (clipboardOutput, error) {
		return clipboardOutput{Status: "sent"}, nil
	})

	tools.Register[clipboardInput, clipboardOutput](srv, deps, &mcp.Tool{
		Name: "clipboard_set",
	}, writeClipboard)

	tools.RegisterPrompt(srv, &mcp.Prompt{
		Name: "summarize",
		Arguments: []*mcp.PromptArgument{
			{Name: "style"},
		},
	}, nil)

	srv.AddResource(&mcp.Resource{
		URI:  "host://system/summary",
		Name: "system-summary",
	}, nil)

	other.Register(srv, &mcp.Tool{Name: "not_an_mcp_wrapper"})
}
