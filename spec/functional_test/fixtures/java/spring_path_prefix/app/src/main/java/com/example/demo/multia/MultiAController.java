package com.example.demo.multia;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/ma")
public class MultiAController {
    @GetMapping("/x")
    public String get() {
        return "MultiAController";
    }
}
