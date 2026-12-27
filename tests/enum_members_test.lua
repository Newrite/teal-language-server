package.path = "./?.lua;" .. package.path

local tested = require("tested")
local LspClient = require("tests.helpers.lsp_client")
local project = require("tests.helpers.project")
-- The standard rock still uses Teal 0.24.8. Run these protocol tests
-- with the fork loaded in both the runner and the child server.
local enum_test = require("tl").version() == "0.24.8" and tested.skip or tested.test

local client, dir
tested.after(function()
    if client then client:shutdown() end
    if dir then project.remove(dir) end
    client, dir = nil, nil
end)

local function open(files)
    dir = project.create(files)
    local root = project.uri(dir)
    client = LspClient.new("teal-language-server")
    local legend = client:initialize(root).result.capabilities.semanticTokensProvider.legend
    tested.assert({ given = "token legend", should = "include enum members", expected = "enumMember", actual = legend.tokenTypes[2] })
    local uri = root .. "/main.tl"
    client:open_document(uri, files["main.tl"])
    local diagnostics = client:wait_for_notification("textDocument/publishDiagnostics").diagnostics
    for _, d in ipairs(diagnostics) do assert(d.severity ~= 1, d.message) end
    return uri
end

local function request(uri, method, line, col, extra)
    local params = { textDocument = { uri = uri }, position = { line = line, character = col } }
    for k, v in pairs(extra or {}) do params[k] = v end
    return client:wait_for_response(client:request("textDocument/" .. method, params))
end

local api = [[local record Api
   enum Direction
      --- Northbound.
      "north"
      "south"
      "due-west"
      "end"
   end
end
return Api
]]

enum_test("qualified enum members retain definition and identity across imports and aliases", function()
    local uri = open({
        ["compass.tl"] = api,
        ["main.tl"] = [[local api = require("compass")
local type D = api.Direction
local n: D = api.Direction.north
local m: D = D.north
local enum Other "north" end
local other = Other.north
local raw = "north"
return n, m, raw, other
]],
    })
    local hover = client:get_hover(uri, 3, 16).result.contents.value
    assert(hover:find("Direction.north", 1, true) and hover:find("Northbound.", 1, true), hover)
    local def = client:get_definition(uri, 2, 28).result
    assert(def.uri:match("/compass.tl$") and def.range.start.line == 3 and def.range.start.character == 7)
    local refs = request(uri, "references", 3, 16, { context = { includeDeclaration = true } }).result
    assert(#refs == 3)
    assert(refs[1].uri == def.uri and refs[2].range.start.line == 2 and refs[3].range.start.line == 3)
    local rename = request(uri, "rename", 3, 16, { newName = "up" })
    assert(rename.error and rename.error.message:find("serialized", 1, true))
end)

enum_test("enum completion uses the type receiver and filters unspellable members", function()
    local prefix = 'local api = require("compass")\nlocal type D = api.Direction\nlocal n: D = "north"\n'
    local uri = open({ ["main.tl"] = prefix .. "return n", ["compass.tl"] = api })
    for i, receiver in ipairs({ "D.", "api.Direction.", "n." }) do
        local line = "return " .. receiver
        client:change_document(uri, prefix .. line, i + 1)
        local result = client:get_completions_triggered(uri, 3, #line, ".").result
        local names = {}
        for _, item in ipairs(type(result) == "table" and result.items or {}) do
            if item.kind == 20 then names[#names + 1] = item.label end
        end
        table.sort(names)
        local expected = i == 3 and "" or "north south"
        assert(table.concat(names, " ") == expected, receiver .. table.concat(names, " "))
    end
end)

enum_test("enum declaration, references, highlighting and diagnostics use the current buffer", function()
    local src = [[local enum Direction
   --- Northbound.
   "north"
end
local m = Direction.north
return m
]]
    local uri = open({ ["main.tl"] = src })
    local decl = client:get_hover(uri, 2, 5).result
    assert(decl.contents.value:find("Northbound.", 1, true))
    local refs = request(uri, "references", 2, 5, { context = { includeDeclaration = false } }).result
    assert(#refs == 1 and refs[1].range.start.line == 4)
    local data = request(uri, "semanticTokens/full", 0, 0).result.data
    tested.assert({ given = "semantic tokens", should = "highlight both identifiers", expected = {2,4,5,1,0,2,20,5,1,0}, actual = data })
    client:change_document(uri, (src:gsub("Direction.north", "Direction.nroth")), 2)
    local errors = client:wait_for_notification("textDocument/publishDiagnostics").diagnostics
    for _, d in ipairs(errors) do
        if d.message:find("unknown enum member: nroth", 1, true) then
            assert(d.range.start.line == 4 and d.range.start.character == 20)
            return
        end
    end
    error("missing unknown member diagnostic")
end)

enum_test("extended enums complete inherited values and navigate to the original declaration", function()
    local prefix = 'local api = require("compass")\nlocal enum Way is api.Direction\n   "east"\nend\n'
    local uri = open({ ["main.tl"] = prefix .. 'return Way.north', ["compass.tl"] = api })
    local outline = request(uri, "documentSymbol", 0, 0).result
    local way
    for _, symbol in ipairs(outline) do
        if symbol.name == "Way" then way = symbol end
    end
    assert(way and #way.children == 1 and way.children[1].name == "east")
    local hover = client:get_hover(uri, 4, 12).result.contents.value
    assert(hover:find("Northbound.", 1, true), hover)
    local def = client:get_definition(uri, 4, 12).result
    assert(def.uri:match("/compass.tl$") and def.range.start.line == 3 and def.range.start.character == 7)
    local line = "return Way."
    client:change_document(uri, prefix .. line, 2)
    local result = client:get_completions_triggered(uri, 4, #line, ".").result
    local names = {}
    for _, item in ipairs(result.items) do
        if item.kind == 20 then names[#names + 1] = item.label end
    end
    table.sort(names)
    assert(table.concat(names, " ") == "east north south", table.concat(names, " "))
end)

return tested
