package com.example.demo.mixa;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/mxa")
public class MixAController {
    @GetMapping("/x")
    public String get() {
        return "MixAController";
    }
}
