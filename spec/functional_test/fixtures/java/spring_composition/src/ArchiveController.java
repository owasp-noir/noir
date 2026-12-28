package example;

import org.springframework.stereotype.Controller;

@Controller
class ArchiveController {
    @Books("/archive")
    public void archive() {}
}
