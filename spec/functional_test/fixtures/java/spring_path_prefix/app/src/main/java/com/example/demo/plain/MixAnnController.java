package com.example.demo.plain;

import com.example.demo.annot.MixApi;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@MixApi
@RestController
@RequestMapping("/mxb")
public class MixAnnController {
    @GetMapping("/x")
    public String get() {
        return "MixAnnController";
    }
}
