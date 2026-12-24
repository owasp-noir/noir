class PluginUrlMappings {
    static mappings = {
        group "/archive", {
            "/daily"(controller: "reports", action: "summary".toString(), method: "POST")
        }
        get "/plugin/status"(controller: "plugin", action: "status")
    }
}
