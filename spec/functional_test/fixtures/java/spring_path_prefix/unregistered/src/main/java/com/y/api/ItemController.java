package com.y.api;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/items")
public class ItemController {
    @GetMapping("/{id}")
    public String get(@PathVariable("id") String id) {
        return "ItemController:" + id;
    }
}
