package example.provider;

import org.apache.dubbo.config.annotation.DubboReference;
import org.apache.dubbo.config.annotation.DubboService;

@DubboService(export = false)
class Unused implements Runnable {
    @Override public void run() {}
}

class Client {
    @DubboReference example.api.Inventory inventory;
}
