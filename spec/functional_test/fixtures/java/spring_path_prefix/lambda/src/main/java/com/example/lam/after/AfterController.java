package com.example.lam.after;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/ac")
public class AfterController {
    @GetMapping("/x")
    public String get() {
        return "AfterController";
    }
}
