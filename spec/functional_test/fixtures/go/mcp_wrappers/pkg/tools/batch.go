package tools

import (
	"context"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

type batchInput struct {
	Calls       []string `json:"calls"`
	StopOnError bool     `json:"stop_on_error,omitempty"`
}

func RegisterBatch(srv *mcp.Server, deps Dependencies) {
	RegisterRaw(srv, deps, &mcp.Tool{
		Name: "batch_read",
	}, func(ctx context.Context, in batchInput) (*mcp.CallToolResult, error) {
		return nil, nil
	})
}
