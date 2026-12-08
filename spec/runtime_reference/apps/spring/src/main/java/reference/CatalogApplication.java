package reference;

import com.fasterxml.jackson.databind.ObjectMapper;
import java.util.Comparator;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.SpringBootVersion;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.context.ConfigurableApplicationContext;
import org.springframework.web.servlet.mvc.method.annotation.RequestMappingHandlerMapping;

@SpringBootApplication
public class CatalogApplication {
    record Route(String method, String path) {}

    public static void main(String[] args) throws Exception {
        if (args.length > 0 && args[0].equals("--version")) {
            System.out.println(SpringBootVersion.getVersion());
            return;
        }

        try (ConfigurableApplicationContext app = SpringApplication.run(CatalogApplication.class,
                "--server.port=0", "--spring.main.banner-mode=off", "--logging.level.root=OFF")) {
            var mapping = app.getBean("requestMappingHandlerMapping", RequestMappingHandlerMapping.class);
            var rows = mapping.getHandlerMethods().entrySet().stream()
                    .filter(entry -> entry.getValue().getBeanType().equals(CatalogController.class))
                    .flatMap(entry -> entry.getKey().getPatternValues().stream().flatMap(path ->
                            entry.getKey().getMethodsCondition().getMethods().stream()
                                    .map(method -> new Route(method.name(), path))))
                    .distinct()
                    .sorted(Comparator.comparing(Route::path).thenComparing(Route::method))
                    .toList();
            System.out.println(app.getBean(ObjectMapper.class).writeValueAsString(rows));
        }
    }
}
