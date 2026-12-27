local tested = require("tested")
local ServerState = require("teal_language_server.server_state")

tested.test("Cyan command hooks and prune exclusions preserve project settings", function()
    local config = {
        source_dir = ".",
        include_dir = { "types", "library", "scenarios" },
        global_env_def = "headless",
        scripts = { build = { pre = "prepare.lua", post = { "copy.lua", "report.lua" } } },
        dont_prune = { "dist/scenarios/lib/**/*" },
    }
    local ok = pcall(ServerState._validate_config, ServerState, config)
    tested.assert({
        given = "Cyan build hooks and prune exclusions",
        should = "pass validation",
        expected = true,
        actual = ok,
    })
end)

tested.test("invalid Cyan values identify the offending key", function()
    local cases = {
        { { scripts = false }, "scripts" },
        { { scripts = { build = "prepare.lua" } }, "scripts.build" },
        { { scripts = { build = { post = { "one.lua", false } } } }, "scripts.build.post" },
        { { scripts = { build = { pre = { name = "one.lua" } } } }, "scripts.build.pre" },
        { { dont_prune = { [2] = "dist" } }, "dont_prune" },
        { { warning_error = false }, "warning_error" },
        { { gen_target = "9.9", unexpected_key = true }, "unexpected_key" },
    }
    for _, case in ipairs(cases) do
        local ok, message = pcall(ServerState._validate_config, ServerState, case[1])
        tested.assert({
            given = case[2],
            should = "show the key in the error message",
            expected = true,
            actual = not ok and message:find(case[2], 1, true) ~= nil,
        })
    end
end)

return tested
