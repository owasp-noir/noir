package com.y.cmp;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
public class CmpController {
    @GetMapping("/cm/x")
    public String x() {
        return "CmpController";
    }
}
