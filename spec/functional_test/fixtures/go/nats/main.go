package sample

import (
	"encoding/json"

	bus "github.com/nats-io/nats.go"
)

type Input struct {
	ItemID string `json:"item_id"`
	Force  bool   `json:"force"`
}

func register(connection *bus.Conn) {
	connection.QueueSubscribe("inventory.updated", "indexers", handle)
}

func handle(message *bus.Msg) {
	var input Input
	_ = json.Unmarshal(message.Data, &input)
}
