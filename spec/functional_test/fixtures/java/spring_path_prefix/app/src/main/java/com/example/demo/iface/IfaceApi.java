package com.example.demo.iface;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;

public interface IfaceApi {
    @GetMapping("/{id}")
    String get(@PathVariable("id") String id);
}
