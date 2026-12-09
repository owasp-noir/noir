package examples;

import org.springframework.kafka.annotation.KafkaListener;
import org.springframework.amqp.rabbit.annotation.Queue;
import org.springframework.amqp.rabbit.annotation.RabbitListener;
import org.springframework.messaging.handler.annotation.Header;

class Listeners {
    record Order(String orderId, int count) {}

    @KafkaListener(topics = {"created", "updated"}, groupId = "orders")
    public void consume(Order body, @Header("trace") String trace) {}

    @RabbitListener(queuesToDeclare = @Queue("confirmed"))
    public void confirm(Order body) {}

    @io.awspring.cloud.sqs.annotation.SqsListener(queueNames = {"orders.fifo", "orders-retry"})
    public void dispatch(Order body) {}

    @KafkaListener(topicPattern = "archived-.*")
    public void archive(Order body) {}
}
