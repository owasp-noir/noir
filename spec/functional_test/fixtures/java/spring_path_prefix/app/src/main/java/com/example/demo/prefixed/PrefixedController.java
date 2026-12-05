package com.example.demo.prefixed;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/pfx")
public class PrefixedController {
    @GetMapping("/{id}")
    public String get(@PathVariable("id") String id) {
        return "PrefixedController:" + id;
    }
}
