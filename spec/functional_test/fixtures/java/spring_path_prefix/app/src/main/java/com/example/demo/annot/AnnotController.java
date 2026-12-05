package com.example.demo.annot;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@V2Api
@RestController
@RequestMapping("/annot")
public class AnnotController {
    @GetMapping("/{id}")
    public String get(@PathVariable("id") String id) {
        return "AnnotController:" + id;
    }
}
