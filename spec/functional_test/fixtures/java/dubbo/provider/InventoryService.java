package example.provider;

import example.api.Inventory;
import org.apache.dubbo.config.annotation.DubboService;

@DubboService
public class InventoryService implements Inventory {
    @Override
    public String find(String id, String locale, String trace) {
        return id;
    }

    @Override
    public void save(String title) {}

    @Override
    public int count() {
        return 0;
    }

    public void helper() {}
}
