package com.y.held;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
public class HeldController {
    @GetMapping("/hd/x")
    public String x() {
        return "HeldController";
    }
}
