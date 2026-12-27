local tested = require("tested")
local tl = require("tl")
local symbols = require("teal_language_server.analysis.symbols")
local references = require("teal_language_server.analysis.references")

local function declarations(field)
    local source = table.concat({
        "local record Brain",
        field,
        "end",
        "function Brain.run() end",
        "return Brain",
    }, "\n")
    local result = tl.check_string(source)
    assert(#result.type_errors == 0 and #result.syntax_errors == 0)
    local outline = symbols.document_symbols(tl.lex(source), result.ast)
    local record = outline[1]
    local target = {
        kind = "field", name = "run",
        owner_key = string.format("brain.tl:%d:%d", record.y, record.x),
    }
    return references.declarations(target, function() return outline end)
end

tested.test("a method inferred from its implementation has one declaration", function()
    local found = declarations("")
    tested.assert({ given = "inferred run", should = "have one destination", expected = 1, actual = #found })
    tested.assert({ given = "inferred run", should = "declare itself", expected = "decl", actual = found[1].kind })
    tested.assert({ given = "inferred run", should = "point to the function", expected = 4, actual = found[1].y })
end)

tested.test("an explicit field and its implementation remain separate destinations", function()
    local found = declarations("    run: function()")
    tested.assert({ given = "explicit run", should = "keep both destinations", expected = 2, actual = #found })
    tested.assert({ given = "explicit run", should = "declare the field first", expected = "decl", actual = found[1].kind })
    tested.assert({ given = "explicit run", should = "point to the field", expected = 2, actual = found[1].y })
    tested.assert({ given = "explicit run", should = "keep the implementation", expected = "impl", actual = found[2].kind })
    tested.assert({ given = "explicit run", should = "point to the function", expected = 4, actual = found[2].y })
end)

return tested
