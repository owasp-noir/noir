local parse = require [=[argparse]=]
local parser = parse("catalog")
local action = parser:command("show")
action:option("--format")
parser:flag("--" .. variable)
print(os.getenv("MODE"), ctx . arg[3])
arg[1] = "book"
if arg[2] == nil then print("missing") end
local other = menu.argparse("menu")
other:flag("--unrelated")
