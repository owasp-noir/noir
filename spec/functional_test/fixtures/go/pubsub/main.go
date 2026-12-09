package sample

import (
	"context"
	data "encoding/json"

	"cloud.google.com/go/pubsub/v2"
)

type Input struct {
	ItemID string `json:"item_id"`
	Force  bool   `json:"force"`
}

func register(ctx context.Context, client *pubsub.Client) error {
	sub := client.Subscriber("inventory-subscription")
	return sub.Receive(ctx, func(_ context.Context, message *pubsub.Message) {
		var input Input
		_ = data.Unmarshal(message.Data, &input)
	})
}
