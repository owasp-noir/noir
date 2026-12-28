package example.api;

import org.apache.dubbo.remoting.http12.HttpMethods;
import org.apache.dubbo.remoting.http12.rest.Mapping;
import org.apache.dubbo.remoting.http12.rest.Param;
import org.apache.dubbo.remoting.http12.rest.ParamType;

@Mapping("/v1")
public interface Inventory {
    @Mapping(path = "/items/{id}", method = HttpMethods.GET)
    String find(@Param(type = ParamType.PathVariable) String id,
                @Param("lang") String locale,
                @Param(value = "X-Trace", type = ParamType.Header) String trace);

    @Mapping(path = "/items", method = {HttpMethods.POST, HttpMethods.PUT})
    void save(@Param(type = ParamType.Body) String title);

    int count();
}
