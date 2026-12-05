package com.example.dup.solo;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/so")
public class SoloController {
    @GetMapping("/x")
    public String get() {
        return "SoloController";
    }
}
