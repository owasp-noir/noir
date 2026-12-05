package com.example.demo.annot;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@MetaV2
@RestController
@RequestMapping("/meta")
public class MetaController {
    @GetMapping("/x")
    public String get() {
        return "MetaController";
    }
}
