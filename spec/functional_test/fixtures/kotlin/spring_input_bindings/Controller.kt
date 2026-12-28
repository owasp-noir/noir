package example

import org.springframework.beans.factory.annotation.Qualifier
import org.springframework.beans.factory.annotation.Value
import org.springframework.data.domain.Pageable
import org.springframework.web.bind.annotation.*
import org.springframework.web.multipart.MultipartFile

data class Details(val title: String)

@RestController
class AlbumController {
    @PostMapping("/upload")
    fun upload(@RequestPart("metadata") details: Details, pictures: Array<MultipartFile>) =
        details.title + pictures.size

    @GetMapping("/albums")
    fun list(@Qualifier("albums") pages: Pageable, @Value("public") mode: String) =
        mode + pages.pageSize
}
