package com.example.demo.prefixed;

import com.example.demo.iface.IfaceApi;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/impl")
public class IfaceImpl implements IfaceApi {
    @Override
    public String get(String id) {
        return "IfaceImpl:" + id;
    }
}
