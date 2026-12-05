package com.example.demo.multib;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/mb")
public class MultiBController {
    @GetMapping("/x")
    public String get() {
        return "MultiBController";
    }
}
