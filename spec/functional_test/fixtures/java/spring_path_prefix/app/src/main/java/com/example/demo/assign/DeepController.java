package com.example.demo.assign;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/deep")
public class DeepController extends MidApi {
    @GetMapping("/x")
    public String get() {
        return "DeepController";
    }
}
