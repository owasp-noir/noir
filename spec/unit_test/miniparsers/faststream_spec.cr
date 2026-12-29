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

  it "resolves a queue name when constructed and ignores a wrapped broker" do
    source = <<-PY
      from faststream.rabbit import RabbitBroker, RabbitQueue
      queue_name = "original"
      queue = RabbitQueue(queue_name)
      queue_name = "later"
      broker = RabbitBroker()
      @broker.subscriber(queue)
      def handle(): pass
      other = RabbitBroker().other()
      @other.subscriber("unrelated")
      def ignore(): pass
      PY
    Noir::FastStream.new(Noir::PythonSourceIndex.parse(source)).subscriptions.map(&.destination).should eq ["original"]
  end

  it "keeps fields per model and skips imported ClassVar aliases" do
    source = <<-PY
      from faststream.kafka import KafkaBroker
      from pydantic import BaseModel
      from typing import ClassVar as Shared
      class A(BaseModel):
          kind: Shared[str] = "event"
          name: str
      class B(BaseModel):
          count: int
      broker = KafkaBroker()
      @broker.subscriber("a")
      def first(a: A): pass
      @broker.subscriber("b")
      def second(b: B): pass
      @broker.subscriber("again")
      def third(a: A): pass
      PY
    subs = Noir::FastStream.new(Noir::PythonSourceIndex.parse(source)).subscriptions
    subs.map(&.fields).should eq [["name"], ["count"], ["name"]]
  end
end
