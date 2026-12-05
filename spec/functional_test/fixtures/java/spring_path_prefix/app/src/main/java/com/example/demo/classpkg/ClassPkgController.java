package com.example.demo.classpkg;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/cp")
public class ClassPkgController {
    @GetMapping("/x")
    public String get() {
        return "ClassPkgController";
    }
}
