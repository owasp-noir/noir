local argparse = require("argparse")

local parser = argparse("tool", "My tool")
parser:flag("-v --verbose", "Verbose")
parser:option("-p --port", "Port")

local serve = parser:command("serve", "Start server")
serve:option("--host", "Host")
serve:argument("config", "Config file")
local inspect = serve:command("inspect", "Inspect server")
inspect:flag("--json", "JSON output")

local menu = {}
function menu:command(name) return name end
menu:command("fake")

local token = os.getenv("API_TOKEN")
local first = arg[1]
print(token, first)
