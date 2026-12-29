require "spec"
require "../../../src/miniparsers/faststream"

describe Noir::FastStream do
  it "ignores producers, dynamic topics, unrelated receivers and rebound brokers" do
    source = <<-PY
      from faststream.confluent import KafkaBroker as Broker
      broker = Broker()
      @broker.publisher("out")
      @broker.subscriber(get_topic(), "known", group_id="group")
      async def process(value: str): pass
      broker = another()
      @broker.subscriber("shadow")
      def other(): pass
      @client.subscriber("wrong")
      def unrelated(): pass
      PY
    subscriptions = Noir::FastStream.new(Noir::PythonSourceIndex.parse(source)).subscriptions
    subscriptions.map(&.destination).should eq ["known"]
    subscriptions.first.handler.name.should eq "process"
  end

  it "reads Redis streams and MQTT topics without injected dependencies" do
    source = <<-PY
      from faststream import Depends
      from faststream.redis import RedisBroker
      from faststream.mqtt import MQTTBroker
      redis = RedisBroker()
      mqtt = MQTTBroker()
      @redis.subscriber(stream="events")
      @mqtt.subscriber(topic="devices")
      def on_data(value: str, db=Depends(connect)): pass
      PY
    subscriptions = Noir::FastStream.new(Noir::PythonSourceIndex.parse(source)).subscriptions
    subscriptions.map(&.destination).should eq ["events", "devices"]
    subscriptions.map(&.fields).should eq [["value"], ["value"]]
  end

  it "resolves a queue object and fields on a local payload model" do
    source = <<-PY
      from faststream.rabbit import RabbitBroker, RabbitQueue
      from pydantic import BaseModel
      class Data(BaseModel):
          sku: str
          quantity: int
      broker = RabbitBroker()
      @broker.subscriber(RabbitQueue("jobs"), "events")
      def process(data: Data): pass
      PY
    subscriptions = Noir::FastStream.new(Noir::PythonSourceIndex.parse(source)).subscriptions
    subscriptions.map(&.destination).should eq ["jobs"]
    subscriptions.first.fields.should eq ["sku", "quantity"]
  end
end
