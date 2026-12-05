package com.example.lam.lamc;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/lamc")
public class LamController {
    @GetMapping("/x")
    public String get() {
        return "LamController";
    }
}
