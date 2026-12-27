local _tl_compat; if (tonumber((_VERSION or ''):match('[%d.]*$')) or 0) < 5.3 then local p, m = pcall(require, 'compat53.module'); if p then _tl_compat = m end end; local ipairs = _tl_compat and _tl_compat.ipairs or ipairs; local math = _tl_compat and _tl_compat.math or math; local package = _tl_compat and _tl_compat.package or package; local pairs = _tl_compat and _tl_compat.pairs or pairs; local pcall = _tl_compat and _tl_compat.pcall or pcall; local string = _tl_compat and _tl_compat.string or string; local table = _tl_compat and _tl_compat.table or table; local type = type; local _module_name = "server_state"


local asserts = require("teal_language_server.util.asserts")
local lsp = require("teal_language_server.lsp.protocol")
local Path = require("teal_language_server.util.path")
local lfs = require("lfs")
local tl = require("tl")
local logging = require("teal_language_server.logging")
local class = require("teal_language_server.util.class")
local rule_registry = require("teal_language_server.analysis.diagnostics.rule_registry")
local workspace_index = require("teal_language_server.analysis.workspace_index")
local json = require("cjson")

local logger = logging.get_logger(_module_name)

local ServerState = { TealProjectConfig = {} }















































function ServerState:__init()
   self._has_initialized = false
end

local capabilities = {

   textDocumentSync = {
      openClose = true,
      change = lsp.sync_kind.Full,
      save = {
         includeText = true,
      },
   },
   hoverProvider = true,
   definitionProvider = true,
   typeDefinitionProvider = true,
   completionProvider = {
      triggerCharacters = { ".", ":", "\"", "'" },
      resolveProvider = true,
   },
   signatureHelpProvider = {
      triggerCharacters = { "(", "," },
   },
   documentSymbolProvider = true,
   referencesProvider = true,
   implementationProvider = true,
   documentHighlightProvider = true,
   workspaceSymbolProvider = true,
   inlayHintProvider = true,
   semanticTokensProvider = {
      legend = {
         tokenTypes = { "parameter", "enumMember" },
         tokenModifiers = setmetatable({}, json.empty_array_mt),
      },
      full = true,
   },
   renameProvider = {
      prepareProvider = true,
   },
   codeActionProvider = {
      codeActionKinds = { "quickfix", "source.fixAll.teal" },
   },
}

function ServerState:_validate_config(c)
   asserts.that(type(c) == "table", "Expected table, got {}", type(c))

   local function sort_in_place(t, fn)
      table.sort(t, fn)
      return t
   end

   local function from(fn, ...)
      local t = {}
      for val in fn, ... do
         table.insert(t, val)
      end
      return t
   end

   local function keys(t)
      local k
      return function()
         k = next(t, k)
         return k
      end
   end

   local function string_list(value)
      if type(value) ~= "table" then return false end

      local count, last = 0, 0
      for key, entry in pairs(value) do
         if not (math.type(key) == "integer") or key < 1 or type(entry) ~= "string" then return false end
         count = count + 1
         if key > last then last = key end
      end
      return count == last
   end


   local function scripts_error(scripts)
      if type(scripts) ~= "table" then return "Expected scripts to be a table" end
      for command, hooks in pairs(scripts) do
         if not (type(command) == "string") then return "Expected scripts to use command names" end
         if type(hooks) ~= "table" then return "Expected scripts." .. command .. " to be a table" end
         for hook, paths in pairs(hooks) do
            if not (type(hook) == "string") then return "Expected scripts." .. command .. " to use hook names" end
            if type(paths) ~= "string" and not string_list(paths) then
               return "Expected scripts." .. command .. "." .. hook .. " to be a path or a list of paths"
            end
         end
      end
      return nil
   end

   local valid_keys = {
      build_dir = "string",
      source_dir = "string",
      module_name = "string",

      include = "{string}",
      exclude = "{string}",

      include_dir = "{string}",
      global_env_def = "string",
      dont_prune = "{string}",

      gen_compat = { ["off"] = true, ["optional"] = true, ["required"] = true },
      feat_arity = { ["on"] = true, ["off"] = true },
      gen_target = { ["5.1"] = true, ["5.3"] = true },

      disable_warnings = "{string}",
      warning_error = "{string}",
   }

   local errs = {}
   local warnings = {}

   for k, v in pairs(c) do
      if k == "scripts" then
         local problem = scripts_error(v)
         if problem then table.insert(errs, problem) end
      elseif k == "externals" then
         if type(v) ~= "table" then
            table.insert(errs, "Expected externals to be a table, got " .. type(v))
         end
      else
         local valid = valid_keys[k]
         if not valid then
            table.insert(warnings, string.format("Unknown key '%s'", k))
         elseif type(valid) == "table" then
            if not valid[v] then
               local sorted_keys = sort_in_place(from(keys(valid)))
               table.insert(errs, "Invalid value for " .. k .. ", expected one of: " .. table.concat(sorted_keys, ", "))
            end
         elseif valid == "{string}" then
            if not string_list(v) then
               table.insert(errs, "Expected " .. k .. " to be a list of strings")
            end
         elseif type(v) ~= valid then
            table.insert(errs, string.format("Expected %s to be a %s, got %s", k, valid, type(v)))
         end
      end
   end

   local function verify_non_absolute_path(key)
      local val = (c)[key]
      if type(val) ~= "string" then

         return
      end
      local as_path = Path(val)
      if as_path:is_absolute() then
         table.insert(errs, string.format("Expected a non-absolute path for %s, got %s", key, as_path.value))
      end
   end
   verify_non_absolute_path("source_dir")
   verify_non_absolute_path("build_dir")

   local function verify_warnings(key)
      local arr = (c)[key]
      if string_list(arr) then
         for _, warning in ipairs(arr) do
            if not tl.warning_kinds[warning] then
               table.insert(errs, string.format("Unknown warning in %s: %q", key, warning))
            end
         end
      end
   end
   verify_warnings("disable_warnings")
   verify_warnings("warning_error")

   asserts.that(#errs == 0, "Found {} errors and {} warnings in config:\n{}\n{}", #errs, #warnings,
   table.concat(errs, "\n"), table.concat(warnings, "\n"))

   if #warnings > 0 then
      logger:warning("Found %d warnings in config:\n%s", #warnings, table.concat(warnings, "\n"))
   end
end

function ServerState:_load_config(root_dir)
   local config_path = root_dir:join("tlconfig.lua")
   if config_path:exists() == false then
      return {}
   end

   local success, result = pcall(dofile, config_path.value)

   if success then
      local config = result
      self:_validate_config(config)
      return config
   end

   asserts.fail("Failed to parse tlconfig: {}", result)
end

function ServerState:set_env(env)
   asserts.is_not_nil(env)
   self._env = env
end

function ServerState:get_env()
   asserts.is_not_nil(self._env)
   return self._env
end

function ServerState:_resolve_lint_settings()
   local settings, warnings = rule_registry.resolve_from_config(self._config)
   self._lint_settings = settings
   self._config_warnings = warnings
   if #warnings > 0 then
      logger:warning("Lint configuration problems:\n%s", table.concat(warnings, "\n"))
   end
end



function ServerState:absolute_path(path)


   if path and package.config:sub(1, 1) == "\\" then
      path = path:gsub("\\", "/")
   end
   if path == nil or path == "" or Path(path):is_absolute() then
      return path
   end
   local rel = path:gsub("^%./", "")
   if self._teal_project_root_dir == nil then
      return rel
   end
   return self._teal_project_root_dir.value .. "/" .. rel
end


function ServerState:get_workspace_index()
   if self._workspace_index == nil then
      local config = self._config or {}
      local module_roots = {}
      if config.source_dir then
         table.insert(module_roots, config.source_dir)
      end
      for _, d in ipairs(config.include_dir or {}) do
         table.insert(module_roots, d)
      end
      local skip = {}
      if config.build_dir and config.build_dir ~= config.source_dir and config.build_dir ~= "." then
         table.insert(skip, config.build_dir)
      end
      local root = self._teal_project_root_dir and self._teal_project_root_dir.value or "."
      self._workspace_index = workspace_index.new(root, module_roots, skip)
   end
   return self._workspace_index
end

function ServerState:set_client_capabilities(caps)
   self._client_capabilities = caps or {}
end


function ServerState:client_capability(...)
   local node = self._client_capabilities
   for i = 1, select("#", ...) do
      if type(node) ~= "table" then
         return nil
      end
      node = (node)[(select(i, ...))]
   end
   return node
end

function ServerState:initialize(root_dir)
   asserts.that(not self._has_initialized)
   self._has_initialized = true

   self._teal_project_root_dir = root_dir
   asserts.that(lfs.chdir(root_dir.value), "unable to chdir into {}", root_dir.value)

   local ok, result = pcall(function() return self:_load_config(root_dir) end)
   if ok then
      self._config = result
   else

      self._config_error = tostring(result)
      self._config = {}
      logger:error("Invalid tlconfig.lua, using defaults: %s", self._config_error)
   end

   self:_resolve_lint_settings()
end



class.setup(ServerState, "ServerState", {
   getters = {
      capabilities = function()
         return capabilities
      end,
      name = function()
         return "teal-language-server"
      end,
      version = function()
         return "0.0.1"
      end,
      teal_project_root_dir = function(self)
         return self._teal_project_root_dir
      end,
      config = function(self)
         return self._config
      end,
      config_error = function(self)
         return self._config_error
      end,
      client_capabilities = function(self)
         return self._client_capabilities or {}
      end,
      config_warnings = function(self)
         return self._config_warnings or {}
      end,
      lint_settings = function(self)
         if not self._lint_settings then

            self._lint_settings = rule_registry.resolve_from_config({})
         end
         return self._lint_settings
      end,
   },
   nilable_members = {
      '_teal_project_root_dir', '_config', '_config_error', '_client_capabilities', '_workspace_index', '_config_warnings', '_lint_settings', '_env',
   },
})

return ServerState
