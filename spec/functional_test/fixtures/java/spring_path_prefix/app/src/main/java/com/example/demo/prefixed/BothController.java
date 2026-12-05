package com.example.demo.prefixed;

import com.example.demo.annot.V2Api;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@V2Api
@RestController
@RequestMapping("/both")
public class BothController {
    @GetMapping("/{id}")
    public String get(@PathVariable("id") String id) {
        return "BothController:" + id;
    }
}
