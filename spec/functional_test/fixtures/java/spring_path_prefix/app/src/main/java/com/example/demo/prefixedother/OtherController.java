package com.example.demo.prefixedother;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/other")
public class OtherController {
    @GetMapping("/{id}")
    public String get(@PathVariable("id") String id) {
        return "OtherController:" + id;
    }
}
