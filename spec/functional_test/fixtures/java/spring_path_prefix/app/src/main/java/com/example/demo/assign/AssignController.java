package com.example.demo.assign;

import com.example.demo.base.BaseApi;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

@RestController
@RequestMapping("/assign")
public class AssignController extends BaseApi {
    @GetMapping("/{id}")
    public String get(@PathVariable("id") String id) {
        return "AssignController:" + id;
    }
}
