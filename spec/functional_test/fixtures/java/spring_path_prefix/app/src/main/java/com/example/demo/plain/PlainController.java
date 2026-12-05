package com.example.demo.plain;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/plain")
public class PlainController {
    @GetMapping("/x")
    public String get() {
        return "PlainController";
    }
}
