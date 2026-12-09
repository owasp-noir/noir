package example

import (
	"context"

	protocol "github.com/modelcontextprotocol/go-sdk/mcp"
)

type input struct {
	Query string `json:"query"`
	Limit int `json:"limit"`
}

func search(context.Context, *protocol.CallToolRequest, input) (*protocol.CallToolResult, any, error) {
	return nil, nil, nil
}

var secondary = protocol.NewServer(&protocol.Implementation{Name: "secondary"}, nil)

func register() {
	server := protocol.NewServer(&protocol.Implementation{Name: "inventory"}, nil)
	protocol.AddTool(server, &protocol.Tool{Name: "search"}, search)
	server.AddPrompt(&protocol.Prompt{
		Name: "summarize",
		Arguments: []*protocol.PromptArgument{
			{Name: "style"},
		},
	}, nil)
	server.AddResourceTemplate(&protocol.ResourceTemplate{
		Name:        "item",
		URITemplate: "items://{id}{?locale}",
	}, nil)
	protocol.AddTool(secondary, &protocol.Tool{Name: "search"}, search)
}
