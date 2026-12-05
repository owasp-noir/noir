package com.z.other;

import org.springframework.stereotype.Controller;
import org.springframework.web.bind.annotation.GetMapping;

@Controller
public class OtherCtl {
    @GetMapping("/o")
    public String o() {
        return "other";
    }

    @Controller
    static class Nested {
        @GetMapping("/n")
        public String n() {
            return "nested";
        }
    }
}
