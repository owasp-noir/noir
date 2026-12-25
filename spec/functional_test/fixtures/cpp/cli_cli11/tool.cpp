#include <CLI/CLI.hpp>
#include <cstdlib>
#include <string>

int main(int argc, char** argv) {
    CLI::App app{"Choose a crow or a sparrow"};
    const char* example = R"doc(
        app.add_subcommand("example");
        app.add_flag("--pretend");
        std::getenv("DOC_ONLY"); argv[7];
        ABSL_FLAG(bool, sample, false, "demo");
    )doc";
    app.add_flag("-v,--verbose");

    std::string port;
    std::string config_file;

    auto* serve = app.add_subcommand("serve", "start the server");
    serve->add_option("-p,--port", port);
    serve->add_option("config", config_file);

    const char* token = std::getenv("API_TOKEN");
    const char* raw_target = argc > 1 ? argv[1] : "";
    CLI11_PARSE(app, argc, argv);
    return 0;
}
