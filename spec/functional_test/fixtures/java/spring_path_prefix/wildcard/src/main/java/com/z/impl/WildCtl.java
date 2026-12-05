package com.z.impl;

import org.springframework.web.bind.annotation.*;

@RestController
@RequestMapping("/wild")
public class WildCtl {
    @GetMapping("/x")
    public String x() {
        return "WildCtl";
    }
}
