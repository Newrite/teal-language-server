-- Creates throwaway project directories for tests that need a workspace root
-- (tlconfig.lua, multiple modules, ...).

local lfs = require("lfs")

local Uri = require("teal_language_server.util.uri")

local project = {}

-- A drive letter in file://C:/... is parsed as an authority, not a path.
function project.uri(path)
    return Uri.tostring(Uri.uri_from_path(path:gsub("\\", "/")))
end

function project.temp_uri(filename)
    local dir = "/tmp"
    if package.config:sub(1, 1) == "\\" then
        dir = os.getenv("TEMP") or os.getenv("TMP") or "C:/Windows/Temp"
    end
    return project.uri(dir .. "/" .. filename)
end

local function mkdir_p(path)
    local acc = path:match("^%a:") or ""
    path = path:sub(#acc + 1)
    for part in path:gmatch("[^/]+") do
        acc = acc .. "/" .. part
        if not lfs.attributes(acc) then
            assert(lfs.mkdir(acc))
        end
    end
end

-- `files` maps relative paths to contents. Returns the absolute directory path.
function project.create(files)
    local dir = os.tmpname():gsub("\\", "/")
    os.remove(dir)
    assert(lfs.mkdir(dir))
    for rel, content in pairs(files or {}) do
        local full = dir .. "/" .. rel
        local parent = full:match("^(.*)/[^/]+$")
        mkdir_p(parent)
        local f = assert(io.open(full, "w"))
        f:write(content)
        f:close()
    end
    return dir
end

function project.write(dir, rel, content)
    local f = assert(io.open(dir .. "/" .. rel, "w"))
    f:write(content)
    f:close()
end

function project.read(dir, rel)
    local f = assert(io.open(dir .. "/" .. rel, "r"))
    local content = f:read("*a")
    f:close()
    return content
end

function project.remove(dir)
    for entry in lfs.dir(dir) do
        if entry ~= "." and entry ~= ".." then
            local full = dir .. "/" .. entry
            if lfs.attributes(full, "mode") == "directory" then
                project.remove(full)
            else
                os.remove(full)
            end
        end
    end
    lfs.rmdir(dir)
end

return project
