package com.example.lam.first;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/fc")
public class FirstController {
    @GetMapping("/x")
    public String get() {
        return "FirstController";
    }
}
