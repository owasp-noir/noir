package catalog

import io.ktor.resources.Resource
import library.Root as Base

@Resource("/catalog")
class Root

@Resource("/books")
class Search(val parent: Base, val term: String)
