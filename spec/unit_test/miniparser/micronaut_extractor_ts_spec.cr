require "spec"
require "../../../src/models/logger"
require "../../../src/miniparsers/micronaut_extractor_ts"

describe Noir::TreeSitterMicronautExtractor do
  it "resolves constants and concatenations in controller and method paths" do
    source = <<-JAVA
      package com.example.api;

      import io.micronaut.http.annotation.Controller;
      import io.micronaut.http.annotation.Get;

      @Controller(Api.BASE + "/books")
      public class BookController {
          private static final String STATS = "/stats";

          static final class Api {
              static final String BASE = "/api";
              static final String EXPORT = "/export";
          }

          @Get(STATS)
          public String stats() { return ""; }

          @Get(uri = Api.EXPORT)
          public String export() { return ""; }

          @Get(uris = {"/popular", Api.EXPORT + "/latest"})
          public String highlights() { return ""; }
      }
      JAVA

    routes = Noir::TreeSitterMicronautExtractor.extract_routes(source)
    routes_from_root = [] of Noir::TreeSitterMicronautExtractor::Route
    Noir::TreeSitter.parse_java(source) do |root|
      routes_from_root = Noir::TreeSitterMicronautExtractor.extract_routes_from(root, source)
    end
    routes_from_root.should eq(routes)
    routes.map { |r| {r.verb, r.path, r.method_name} }.should eq([
      {"GET", "/api/books/stats", "stats"},
      {"GET", "/api/books/export", "export"},
      {"GET", "/api/books/popular", "highlights"},
      {"GET", "/api/books/export/latest", "highlights"},
    ])
  end

  it "reads verb consumes/processes and keyword parameter annotation values" do
    source = <<-JAVA
      package com.example.api;

      import io.micronaut.http.MediaType;
      import io.micronaut.http.annotation.Body;
      import io.micronaut.http.annotation.Consumes;
      import io.micronaut.http.annotation.Controller;
      import io.micronaut.http.annotation.Get;
      import io.micronaut.http.annotation.Header;
      import io.micronaut.http.annotation.Post;
      import io.micronaut.http.annotation.QueryValue;
      import io.micronaut.http.annotation.RequestBean;
      import io.micronaut.http.multipart.CompletedFileUpload;

      import static io.micronaut.http.MediaType.MULTIPART_FORM_DATA;

      @Controller("/books")
      public class BookController {
          @Get(value = "/search", produces = MediaType.APPLICATION_JSON)
          public String search(@QueryValue(value = "q", defaultValue = "all") String query,
                               @Header(name = "X-Client") String client) {
              return "";
          }

          @Post(value = "/forms", consumes = MediaType.APPLICATION_FORM_URLENCODED)
          public String form(@Body Book book) {
              return "";
          }

          @Post("/scalar")
          public String scalar(@Body("isbn") String isbn, @Body("name") String name) {
              return "";
          }

          @Post(value = "/scalar-form", consumes = MediaType.APPLICATION_FORM_URLENCODED)
          public String scalarForm(@Body("name") String name) {
              return "";
          }

          @Post(value = "/process", processes = MediaType.MULTIPART_FORM_DATA)
          public String process(@Body Book book) {
              return "";
          }

          @Consumes(MULTIPART_FORM_DATA)
          @Post("/attachment")
          public String attachment(CompletedFileUpload file) {
              return "";
          }

          @Get("/filter")
          public String filter(@RequestBean BookFilter filter) {
              return "";
          }
      }

      class Book {
          private String title;
          public void setTitle(String title) { this.title = title; }
      }

      class BookFilter {
          private String author;
          private Integer year;
          public void setAuthor(String author) { this.author = author; }
          public void setYear(Integer year) { this.year = year; }
      }
      JAVA

    dto_index = {
      "Book" => [
        Noir::TreeSitterJavaParameterExtractor::FieldInfo.new("title", "private", true, ""),
      ],
      "BookFilter" => [
        Noir::TreeSitterJavaParameterExtractor::FieldInfo.new("author", "private", true, ""),
        Noir::TreeSitterJavaParameterExtractor::FieldInfo.new("year", "private", true, ""),
      ],
    } of String => Array(Noir::TreeSitterJavaParameterExtractor::FieldInfo)

    routes = Noir::TreeSitterMicronautExtractor.extract_routes(source, dto_index)
    routes.map { |r| {r.verb, r.path, r.params} }.should eq([
      {"GET", "/books/search", [
        Param.new("q", "all", "query"),
        Param.new("X-Client", "", "header"),
      ]},
      {"POST", "/books/forms", [
        Param.new("title", "", "form"),
      ]},
      {"POST", "/books/scalar", [
        Param.new("isbn", "", "json"),
        Param.new("name", "", "json"),
      ]},
      {"POST", "/books/scalar-form", [
        Param.new("name", "", "form"),
      ]},
      {"POST", "/books/process", [
        Param.new("title", "", "form"),
      ]},
      {"POST", "/books/attachment", [
        Param.new("file", "", "form"),
      ]},
      {"GET", "/books/filter", [
        Param.new("author", "", "query"),
        Param.new("year", "", "query"),
      ]},
    ])
  end

  it "normalizes URI query templates and expands matching complex parameters as query params" do
    source = <<-JAVA
      package com.example.api;

      import io.micronaut.http.annotation.Controller;
      import io.micronaut.http.annotation.Get;
      import io.micronaut.http.annotation.QueryValue;

      @Controller("/genres")
      public class GenreController {
          @Get("/list{?args*}")
          public String list(SortingAndOrderArguments args) {
              return "";
          }

          @Get("/search{?q}")
          public String search(@QueryValue String q) {
              return "";
          }

          @Get("/{month}")
          public String byMonth(Month month, Principal principal, HttpRequest<?> request, Pageable pageable) {
              return "";
          }
      }

      class SortingAndOrderArguments {
          private Integer offset;
          private Integer max;
          public void setOffset(Integer offset) { this.offset = offset; }
          public void setMax(Integer max) { this.max = max; }
      }
      JAVA

    dto_index = {
      "SortingAndOrderArguments" => [
        Noir::TreeSitterJavaParameterExtractor::FieldInfo.new("offset", "private", true, ""),
        Noir::TreeSitterJavaParameterExtractor::FieldInfo.new("max", "private", true, ""),
      ],
    } of String => Array(Noir::TreeSitterJavaParameterExtractor::FieldInfo)

    routes = Noir::TreeSitterMicronautExtractor.extract_routes(source, dto_index)
    routes.map { |r| {r.verb, r.path, r.params} }.should eq([
      {"GET", "/genres/list", [
        Param.new("offset", "", "query"),
        Param.new("max", "", "query"),
      ]},
      {"GET", "/genres/search", [
        Param.new("q", "", "query"),
      ]},
      {"GET", "/genres/{month}", [] of Param},
    ])
  end

  it "extracts annotated interface routes and controller implementations" do
    source = <<-JAVA
      package com.example.api;

      import io.micronaut.http.MediaType;
      import io.micronaut.http.annotation.Body;
      import io.micronaut.http.annotation.Controller;
      import io.micronaut.http.annotation.Get;
      import io.micronaut.http.annotation.Post;
      import io.micronaut.http.annotation.QueryValue;

      public interface CatalogApi {
          @Get("/catalog/{id}")
          String show(String id, @QueryValue("expand") String expand);

          @Post(value = "/catalog", consumes = MediaType.APPLICATION_JSON)
          String create(@Body Book book);
      }

      @Controller("/api")
      public class CatalogController implements CatalogApi {
          public String show(String id, String expand) { return ""; }
          public String create(Book book) { return ""; }
      }

      class Book {
          private String title;
          public void setTitle(String title) { this.title = title; }
      }
      JAVA

    dto_index = {
      "Book" => [
        Noir::TreeSitterJavaParameterExtractor::FieldInfo.new("title", "private", true, ""),
      ],
    } of String => Array(Noir::TreeSitterJavaParameterExtractor::FieldInfo)

    routes = Noir::TreeSitterMicronautExtractor.extract_interface_routes(source, dto_index)
    routes["CatalogApi"].map { |r| {r.verb, r.path, r.params} }.should eq([
      {"GET", "/catalog/{id}", [
        Param.new("expand", "", "query"),
      ]},
      {"POST", "/catalog", [
        Param.new("title", "", "json"),
      ]},
    ])

    implementations = Noir::TreeSitterMicronautExtractor.extract_controller_interface_implementations(source)
    implementations.map { |impl| {impl.class_name, impl.interface_names, impl.paths} }.should eq([
      {"CatalogController", ["CatalogApi"], ["/api"]},
    ])
  end

  it "extracts ServerWebSocket endpoints with ws protocol" do
    source = <<-JAVA
      package com.example.api;

      import io.micronaut.websocket.annotation.ServerWebSocket;

      @ServerWebSocket(ChatSocket.API + "/chat/{topic}/{username}")
      public class ChatSocket {
          static final String API = "/api";
      }
      JAVA

    routes = Noir::TreeSitterMicronautExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path, r.protocol} }.should eq([
      {"GET", "/api/chat/{topic}/{username}", "ws"},
    ])
  end

  it "detects the QUERY verb annotation and CustomHttpMethod QUERY, keeping @QueryValue distinct" do
    source = <<-JAVA
      package com.example.api;

      import io.micronaut.http.annotation.Body;
      import io.micronaut.http.annotation.Controller;
      import io.micronaut.http.annotation.CustomHttpMethod;
      import io.micronaut.http.annotation.Get;
      import io.micronaut.http.annotation.Query;
      import io.micronaut.http.annotation.QueryValue;

      @Controller("/search")
      public class SearchController {
          @Get("/")
          public String list(@QueryValue(value = "q", defaultValue = "all") String query) {
              return "";
          }

          @Query("/")
          public String search(@Body FilterDto filters) {
              return "";
          }

          @CustomHttpMethod(method = "QUERY", value = "/adv")
          public String advanced(@Body AdvDto dto) {
              return "";
          }
      }

      class FilterDto {
          private String term;
          public void setTerm(String term) { this.term = term; }
      }

      class AdvDto {
          private String expression;
          public void setExpression(String expression) { this.expression = expression; }
      }
      JAVA

    dto_index = {
      "FilterDto" => [
        Noir::TreeSitterJavaParameterExtractor::FieldInfo.new("term", "private", true, ""),
      ],
      "AdvDto" => [
        Noir::TreeSitterJavaParameterExtractor::FieldInfo.new("expression", "private", true, ""),
      ],
    } of String => Array(Noir::TreeSitterJavaParameterExtractor::FieldInfo)

    routes = Noir::TreeSitterMicronautExtractor.extract_routes(source, dto_index)
    routes.map { |r| {r.verb, r.path, r.params} }.should eq([
      {"GET", "/search/", [
        Param.new("q", "all", "query"),
      ]},
      {"QUERY", "/search/", [
        Param.new("term", "", "json"),
      ]},
      {"QUERY", "/search/adv", [
        Param.new("expression", "", "json"),
      ]},
    ])
  end

  it "reads implements from the AST so a brace in a class annotation cannot truncate the header" do
    # `@Produces({MediaType.APPLICATION_JSON})` puts a `{` in the class
    # node's text before `implements`. The header used to be cut at the
    # first `{` on the assumption it opened the class body, so the
    # interface was never seen and every inherited route silently vanished.
    source = <<-JAVA
      package com.example.api;

      import io.micronaut.http.annotation.Controller;
      import io.micronaut.http.annotation.Get;
      import io.micronaut.http.annotation.Produces;
      import io.micronaut.http.MediaType;

      public interface CatalogApi {
          @Get("/catalog/{id}")
          String show(String id);
      }

      @Produces({MediaType.APPLICATION_JSON})
      @Controller("/api")
      public class CatalogController implements CatalogApi {
          public String show(String id) { return ""; }
      }
      JAVA

    implementations = Noir::TreeSitterMicronautExtractor.extract_controller_interface_implementations(source)
    implementations.map { |impl| {impl.class_name, impl.interface_names, impl.paths} }.should eq([
      {"CatalogController", ["CatalogApi"], ["/api"]},
    ])
  end

  it "binds an un-annotated scalar to the query or, on a body verb, to the body" do
    source = <<-JAVA
      package com.example.api;

      import io.micronaut.http.annotation.*;

      @Controller("/books")
      public class BookController {
          @Get("/{id}/pages{/section}")
          public String pages(Long id, String section, Integer from) { return ""; }

          @Post("/login")
          public String login(String username, HttpRequest<?> request) { return ""; }
      }
      JAVA

    routes = Noir::TreeSitterMicronautExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.params.map { |p| {p.name, p.param_type} }} }.should eq([
      {"GET", [{"from", "query"}]},
      {"POST", [{"username", "json"}]},
    ])
  end
end
