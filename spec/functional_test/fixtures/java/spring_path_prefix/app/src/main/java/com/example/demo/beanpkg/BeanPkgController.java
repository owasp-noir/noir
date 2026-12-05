package com.example.demo.beanpkg;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/bp")
public class BeanPkgController {
    @GetMapping("/x")
    public String get() {
        return "BeanPkgController";
    }
}
