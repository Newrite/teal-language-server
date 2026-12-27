local _module_name = "handlers.language_feature"

local handler_helper <const> = require("teal_language_server.handlers.handler_helper")
local DocumentManager <const> = require("teal_language_server.analysis.document_manager")
local ServerState <const> = require("teal_language_server.server_state")
local workspace_index <const> = require("teal_language_server.analysis.workspace_index")
local position <const> = require("teal_language_server.util.position")
local ast_walk <const> = require("teal_language_server.analysis.diagnostics.ast_walk")
local inlay_hints <const> = require("teal_language_server.analysis.inlay_hints")
local completion <const> = require("teal_language_server.analysis.completion")
local semantic <const> = require("teal_language_server.analysis.semantic")
local references <const> = require("teal_language_server.analysis.references")
local symbols <const> = require("teal_language_server.analysis.symbols")
local Document <const> = require("teal_language_server.analysis.document")
local LspReaderWriter <const> = require("teal_language_server.lsp.reader_writer")
local LspEventsManager <const> = require("teal_language_server.lsp.events_manager")
local lsp <const> = require("teal_language_server.lsp.protocol")
local Uri <const> = require("teal_language_server.util.uri")
local logging <const> = require("teal_language_server.logging")
local class <const> = require("teal_language_server.util.class")
local tl <const> = require("tl")
local lsp_formatter <const> = require("teal_language_server.lsp.formatter")
local json <const> = require("cjson")

local logger = logging.get_logger(_module_name)

local record LanguageFeatureHandlers
   _document_manager: DocumentManager
   _server_state: ServerState
   _lsp_reader_writer: LspReaderWriter
   _lsp_events_manager: LspEventsManager

   metamethod __call: function(self: LanguageFeatureHandlers, lsp_events_manager: LspEventsManager, lsp_reader_writer: LspReaderWriter, document_manager: DocumentManager, server_state: ServerState): LanguageFeatureHandlers
end

function LanguageFeatureHandlers:__init(lsp_events_manager: LspEventsManager, lsp_reader_writer: LspReaderWriter, document_manager: DocumentManager, server_state: ServerState)
   self._lsp_events_manager = lsp_events_manager
   self._lsp_reader_writer = lsp_reader_writer
   self._document_manager = document_manager
   self._server_state = server_state
end

local function is_callable(ti: tl.TypeInfo): boolean
   return ti.t == tl.typecodes.FUNCTION or ti.t == tl.typecodes.POLY
end

-- Snippet escaping for placeholder text
local function snippet_escape(s: string): string
   return (s:gsub("[%$}\\]", "\\%0"))
end

-- Builds a completion item for a field/variable `key` of type `ti`. Functions
-- get their signature as documentation and, when the client supports
-- snippets, an insert text with parameter placeholders (without `self` for
-- method calls through `:`). No parentheses are inserted when the text after
-- the cursor already opens a call.
function LanguageFeatureHandlers:_completion_item(doc: Document, key: string, ti: tl.TypeInfo, colon_access: boolean, followed_by_call?: boolean): {string:any}
   local item: {string:any} = {
      label = key,
      kind = lsp.typecodes_to_kind[ti.t],
      detail = ti.str,
   }
   if colon_access and is_callable(ti) then
      item.kind = lsp.completion_item_kind.Method
   end
   if ti.t == tl.typecodes.FUNCTION and ti.str then
      local args = doc:get_function_args_string(ti)
      item.documentation = {
         kind = "markdown",
         value = "```teal\n" .. lsp_formatter.create_function_string(ti.str, args, key, colon_access) .. "\n```",
      }
      if not followed_by_call and self._server_state:client_capability("textDocument", "completion", "completionItem", "snippetSupport") then
         local placeholders: {string} = {}
         local count = #(ti.args or {})
         for i = colon_access and 2 or 1, count do
            local name = args and args[i]
            if name == "..." or (ti.vararg and i == count and (name == nil or name == "_")) then
               name = "values"
            elseif name == nil or name == "_" then
               name = "arg" .. (#placeholders + 1)
            end
            table.insert(placeholders, "${" .. (#placeholders + 1) .. ":" .. snippet_escape(name) .. "}")
         end
         item.insertText = key .. "(" .. table.concat(placeholders, ", ") .. ")"
         item.insertTextFormat = 2
      end
   end
   return item
end

-- Completes the content of a short quoted string, preserving its delimiter.
local function quote_content(text: string, quote: string): string
   return (text:gsub(".", function(c: string): string
      if c == quote or c == "\\" then
         return "\\" .. c
      elseif c:match("%c") then
         return string.format("\\%03d", c:byte())
      end
      return c
   end))
end

function LanguageFeatureHandlers:_project_modules(): {workspace_index.Module}
   return workspace_index.modules(self._server_state:get_workspace_index(),
      function(path: string): string return self._server_state:absolute_path(path) end,
      self._server_state:get_env())
end

function LanguageFeatureHandlers:_require_items(doc: Document, ctx: completion.Context): {any}
   local range = doc:to_lsp_range(ctx.literal.y, ctx.content_x, ctx.literal.y, ctx.content_xend)
   local quote = ctx.literal.tk:sub(1, 1)
   local items: {any} = {}
   for _, module in ipairs(self:_project_modules()) do
      table.insert(items, {
         label = module.name,
         kind = lsp.completion_item_kind.Module,
         data = { module = module.name, modulePath = module.path },
         textEdit = { range = range, newText = quote_content(module.name, quote) },
      })
   end
   return items
end

local candidate_kind_to_lsp <const>: {completion.CandidateKind:integer} = {
   field = lsp.completion_item_kind.Field,
   method = lsp.completion_item_kind.Method,
   ["function"] = lsp.completion_item_kind.Function,
   variable = lsp.completion_item_kind.Variable,
   keyword = lsp.completion_item_kind.Keyword,
   enum_member = lsp.completion_item_kind.EnumMember,
   module = lsp.completion_item_kind.Module,
}

local function type_kind_to_lsp(ti: tl.TypeInfo): integer
   if ti and ti.t == tl.typecodes.ENUM then
      return lsp.completion_item_kind.Enum
   elseif ti and ti.t == tl.typecodes.INTERFACE then
      return lsp.completion_item_kind.Interface
   end
   return lsp.completion_item_kind.Class
end

-- Resolves the type of an expression (a member completion's receiver, the
-- target a literal is assigned to). The by_pos entry recorded by
-- tl is the answer; a plain name chain (`a.b.c`) whose position tl skipped
-- (for example in a statement the parser dropped) is resolved through the
-- current scope's symbols and record fields instead, which is still tl's own
-- data. Anything else yields nil: no members are guessed.
--
-- `names_only` skips by_pos where it does not hold the expression's declared
-- type: in a type position (`local x: m.T`) it holds the whole annotation at
-- its start, and at an assignment target the assigned value's type.
local function expression_type(doc: Document, key: semantic.ExprKey, names_only: boolean): tl.TypeInfo
   if not names_only then
      local ti = doc:type_of_expression(key)
      if ti then
         return ti
      end
   end
   local tokens = doc:get_tokens()
   local names: {string} = {}
   for i = key.first, key.last do
      local t = tokens[i]
      if t.kind == "identifier" then
         table.insert(names, t.tk)
      elseif t.tk ~= "." and t.tk ~= ":" then
         return nil
      end
   end
   local first = tokens[key.first]
   return doc:type_information_for_tokens(names, first.y - 1, first.x - 1)
end

-- Workspace modules to offer with an added `require` (see
-- completion.auto_import_candidates). `in_scope` are the scope candidates
-- already collected, so a name that is visible is not offered again.
function LanguageFeatureHandlers:_auto_import_candidates(doc: Document, ctx: completion.Context, in_scope: {completion.Candidate}): {completion.Candidate}
   if ctx.prefix == "" then
      return {}
   end
   local visible: {string:boolean} = {}
   for _, c in ipairs(in_scope) do
      visible[c.label] = true
   end
   local tokens = doc:get_tokens()
   completion.reserve_other_names(tokens, ctx, visible)
   local modules: {completion.ModuleRef} = {}
   for _, m in ipairs(self:_project_modules()) do
      table.insert(modules, { name = m.name, path = m.path })
   end
   return completion.auto_import_candidates(modules, doc.uri.path,
      completion.required_modules(tokens), visible, ctx.prefix)
end

-- The edit adding `local name = require("module")` with the file's other
-- requires (see completion.import_insertion_line).
function LanguageFeatureHandlers:_import_edit(doc: Document, name: string, module: string): {string:any}
   local line = completion.import_insertion_line(doc:get_tokens()) - 1
   local text = string.format("local %s = require(\"%s\")", name, quote_content(module, "\""))
   local newline = doc.content:find("\r\n", 1, true) and "\r\n" or "\n"
   local line_count = #position.split_lines(doc.content)
   if line >= line_count and doc.content:sub(-1) ~= "\n" then
      -- after a last line without a newline: append to it
      local last = line_count - 1
      local at = doc:byte_to_lsp_position(last, #doc:get_line(last))
      return { range = { start = at, ["end"] = at }, newText = newline .. text }
   end
   local at = lsp.position(line, 0)
   return { range = { start = at, ["end"] = at }, newText = text .. newline }
end

-- Types a string literal is expected to have, from where tl recorded them.
local function literal_expected_types(doc: Document, ctx: completion.Context): {tl.TypeInfo}
   local report = doc:get_type_report()
   local tokens = doc:get_tokens()
   if ctx.literal_source == "argument" then
      local callee = semantic.expression_key(tokens, ctx.call_paren - 1)
      local fn = callee and expression_type(doc, callee, false)
      -- a method call through ":" passes the receiver as the first argument
      local index = ctx.arg_index + 1 + (ctx.method_call and 1 or 0)
      return completion.parameter_types(report, fn, index)
   elseif ctx.literal_source == "expression" then
      return { expression_type(doc, ctx.target, ctx.target_assigned) }
   elseif ctx.literal_source == "constructor_field" then
      local table_type = semantic.type_at_key(report, doc.uri.path, ctx.table_open.y, ctx.table_open.x, 0)
      local field = table_type and table_type.fields and table_type.fields[ctx.field]
      return { field and semantic.resolve(report, field) }
   end
   return {}
end

-- Enum values for a string literal with a known expected type. Each item
-- replaces the literal's content, so the quotes the editor already
-- inserted are kept.
function LanguageFeatureHandlers:_literal_items(doc: Document, ctx: completion.Context): {any}
   local report = doc:get_type_report()
   local values: {string} = {}
   local seen: {string:boolean} = {}
   for _, ti in ipairs(literal_expected_types(doc, ctx)) do
      for _, v in ipairs(completion.enum_values(report, ti)) do
         if not seen[v] then
            seen[v] = true
            table.insert(values, v)
         end
      end
   end
   table.sort(values)
   local y = ctx.literal.y
   local range: lsp.Range = {
      start = doc:to_lsp_position(y, ctx.content_x),
      ["end"] = doc:to_lsp_position(y, ctx.content_xend),
   }
   local items: {any} = {}
   for _, v in ipairs(values) do
      table.insert(items, {
         label = v,
         kind = lsp.completion_item_kind.EnumMember,
         -- clients filter on the text the edit replaces, i.e. the typed content
         filterText = v,
         sortText = string.format("%02d_%s", completion.tiers.member_field, v),
         textEdit = { range = range, newText = quote_content(v, ctx.literal.tk:sub(1, 1)) },
      })
   end
   return items
end

-- A partial key such as { dep| } is parsed as a positional value. If
-- that hides the constructed record, recover its expected type from the
-- declaration, assignment target or call parameter recorded by Teal.
local function constructor_type(doc: Document, ctx: completion.Context): tl.TypeInfo
   local report = doc:get_type_report()
   local open = ctx.table_open
   local found = semantic.type_at_key(report, doc.uri.path, open.y, open.x, 0)
   if found and found.t == tl.typecodes.RECORD then
      return found
   end
   local tokens = doc:get_tokens()
   local i = ast_walk.token_index_at(tokens, open.y, open.x)
   local prior = tokens[i - 1]
   if prior and prior.tk == "=" then
      local first = i - 2
      while tokens[first] and tokens[first].y == prior.y and tokens[first].tk ~= "local" and tokens[first].tk ~= "global"
         and tokens[first].tk ~= "=" and tokens[first].tk ~= ";" do
         first = first - 1
      end
      if tokens[first] and (tokens[first].tk == "local" or tokens[first].tk == "global") then
         local name = tokens[first + 1]
         return name and semantic.type_at_key(report, doc.uri.path, name.y, name.x, 0)
      end
      local target = semantic.expression_key(tokens, i - 2)
      return target and expression_type(doc, target, true)
   elseif prior and (prior.tk == "(" or prior.tk == ",") then
      local paren, commas, method = semantic.enclosing_call(tokens, open.y, open.x)
      if paren then
         local opening = ast_walk.token_index_at(tokens, paren.y, paren.x)
         local callee = semantic.expression_key(tokens, opening - 1)
         local fn = callee and expression_type(doc, callee, false)
         local parameters = completion.parameter_types(report, fn, commas + (method and 2 or 1))
         if #parameters == 1 then return parameters[1] end
      end
   end
   return nil
end

function LanguageFeatureHandlers:_on_completion(params: lsp.Method.Params, id: integer): nil
   local doc = handler_helper.get_document(self._document_manager, params)
   if doc == nil then
      self._lsp_reader_writer:send_rpc(id, nil)
      return
   end
   local pos = doc:to_byte_position(params.position as lsp.Position)
   logger:info("Received request for completion at position: %s", pos)

   local line = doc:get_line(pos.line)
   local ctx = completion.context(doc:get_tokens(), pos.line + 1, pos.character + 1,
      doc:syntax_hint_at(pos.line, pos.character), line:sub(pos.character + 1))
   logger:debug("Completion context: %s (prefix %q)", ctx.kind, ctx.prefix)

   if ctx.kind == "none" then
      self._lsp_reader_writer:send_rpc(id, nil)
      return
   end

   if ctx.kind == "literal" or ctx.kind == "require" then
      local literal_items = ctx.kind == "require" and self:_require_items(doc, ctx) or self:_literal_items(doc, ctx)
      setmetatable(literal_items, json.empty_array_mt as metatable<{any}>)
      self._lsp_reader_writer:send_rpc(id, { isIncomplete = false, items = literal_items })
      return
   end

   local report = doc:get_type_report()
   local path = doc.uri.path
   local candidates: {completion.Candidate}
   -- the record whose fields are offered (member access, constructors)
   local member_receiver: tl.TypeInfo
   local enum_receiver: ast_walk.EnumOwner
   if ctx.kind == "member" then
      local receiver = expression_type(doc, ctx.receiver, ctx.in_type)
      member_receiver = receiver
      if receiver == nil then
         logger:info("Completion receiver has no recorded type")
      end
      if ctx.op == "." and not ctx.in_type and ctx.receiver.ret_depth == 0 then
         enum_receiver = references.enum_namespace(handler_helper.view(doc, true), ctx.receiver.y, ctx.receiver.x)
      end
      if enum_receiver then
         candidates = {}
         for name in pairs(enum_receiver.value_positions) do
            if references.is_valid_name(name) then
               table.insert(candidates, { label = name, kind = "enum_member", tier = completion.tiers.member_field })
            end
         end
      else
         candidates = completion.member_candidates(report, receiver, ctx.op, ctx.in_type)
      end
   elseif ctx.kind == "type" then
      candidates = completion.type_candidates(report, path, pos.line + 1, pos.character + 1, doc:get_type_positions())
   elseif ctx.kind == "declaration" then
      candidates = completion.keyword_candidates(completion.declaration_keywords)
   elseif ctx.kind == "constructor" then
      local table_type = constructor_type(doc, ctx)
      if table_type and table_type.t == tl.typecodes.RECORD then
         member_receiver = table_type
         candidates = completion.constructor_candidates(report, table_type, ctx.present_keys)
      else
         ctx.kind = "scope"
      end
   end
   if candidates == nil then
      candidates = completion.scope_candidates(report, path, pos.line + 1, pos.character + 1,
         doc:get_type_positions(), ctx.prefix_y, ctx.prefix_x)
      for _, c in ipairs(self:_auto_import_candidates(doc, ctx, candidates)) do
         table.insert(candidates, c)
      end
      for _, c in ipairs(completion.keyword_candidates(completion.keywords)) do
         table.insert(candidates, c)
      end
   end

   -- what completionItem/resolve needs to find a candidate's documentation:
   -- a local's declaration line, or the owning record of a member
   local owner_key: string
   do
      if member_receiver and (member_receiver.t == tl.typecodes.RECORD or member_receiver.t == tl.typecodes.INTERFACE)
         and member_receiver.y and member_receiver.x then
         owner_key = self._server_state:absolute_path((member_receiver.file and member_receiver.file ~= "") and member_receiver.file or path)
            .. ":" .. member_receiver.y .. ":" .. member_receiver.x
      end
   end
   local scope_decls: {string:integer} = {}
   if ctx.kind == "scope" or ctx.kind == "type" then
      for _, sym in ipairs(semantic.visible_symbols(report, path, pos.line + 1, pos.character + 1)) do
         scope_decls[sym.name] = sym.y
      end
   end

   local edit_range = doc:to_lsp_range(ctx.prefix_y, ctx.prefix_x, ctx.prefix_y, ctx.prefix_xend)
   local items: {any} = {}
   for _, c in ipairs(completion.sort(candidates)) do
      local import_edit = c.kind == "auto_import" and self:_import_edit(doc, c.label, c.module)
      if import_edit then
         local import_range = import_edit.range as lsp.Range
         local insertion = import_range.start
         -- LSP forbids an additional edit at the main completion's insertion point.
         if insertion.line == edit_range.start.line and insertion.character >= edit_range.start.character
            and insertion.character <= edit_range["end"].character then
            goto continue
         end
      end
      local item: {string:any}
      if c.type_info and c.kind ~= "keyword" then
         item = self:_completion_item(doc, c.label, c.type_info, c.colon_call or false, ctx.followed_by_call)
      else
         item = { label = c.label }
      end
      if c.kind == "auto_import" then
         item.kind = lsp.completion_item_kind.Module
         item.detail = string.format("require(\"%s\")", c.module)
         item.additionalTextEdits = { import_edit }
         item.data = { module = c.module, modulePath = c.module_path }
      elseif ctx.kind == "constructor" then
         item.kind = lsp.completion_item_kind.Field
         item.insertText = ctx.followed_by_assignment and c.label or (c.label .. " = ")
         item.insertTextFormat = nil
      elseif c.kind == "type" then
         item.kind = type_kind_to_lsp(c.type_info)
      else
         item.kind = candidate_kind_to_lsp[c.kind] or item.kind
      end
      item.sortText = string.format("%02d_%s", c.tier, c.label)
      if c.kind ~= "keyword" and c.kind ~= "auto_import" then
         local uri = Uri.tostring(doc.uri)
         local decl_file, decl_line: string, integer
         if enum_receiver then
            local token = enum_receiver.value_positions[c.label]
            decl_file, decl_line = token.f, token.y
            item.detail = enum_receiver.declname .. "." .. c.label
         elseif scope_decls[c.label] then
            decl_file, decl_line = path, scope_decls[c.label]
         elseif c.type_info and c.type_info.t == tl.typecodes.FUNCTION then
            decl_file, decl_line = self._server_state:absolute_path(c.type_info.file), c.type_info.y
         end
         if owner_key or (decl_file and decl_line and decl_line > 0) then
            item.data = {
               uri = uri, version = doc.version, owner = owner_key, name = c.label,
               file = decl_file, line = decl_line,
            }
         end
      end
      item.textEdit = { range = edit_range, newText = item.insertText or c.label }
      table.insert(items, item)
      ::continue::
   end

   setmetatable(items, json.empty_array_mt as metatable<{any}>)
   logger:debug("Sending %d back to client", #items)
   self._lsp_reader_writer:send_rpc(id, {
      -- Typing another prefix can change the set of auto-import proposals.
      isIncomplete = ctx.kind == "scope",
      items = items
   })
end

-- The documentation comment of a declaration on line `y` of `file` (the
-- current document's when `file` is empty). An open buffer's text wins over
-- the file on disk.
function LanguageFeatureHandlers:_doc_at(doc: Document, file: string, y: integer): string
   file = (file == nil or file == "") and doc.uri.path or self._server_state:absolute_path(file)
   local open_doc = self._document_manager:get(Uri.uri_from_path(file))
   local tokens = open_doc and open_doc:get_tokens() or doc:_tokens_of_file(file)
   return tokens and semantic.doc_comment(tokens, y)
end

function LanguageFeatureHandlers:_on_signature_help(params: lsp.Method.Params, id: integer): nil
   local pos = handler_helper.byte_position(self._document_manager, params)
   local doc = handler_helper.get_document(self._document_manager, params)
   if doc == nil then
      self._lsp_reader_writer:send_rpc(id, nil)
      return
   end

   -- locate the call around the cursor; fall back to "cursor right after (" for
   -- code the lexer cannot make sense of
   local tokens = doc:get_tokens()
   local paren, active_arg, method_call = semantic.enclosing_call(tokens, pos.line + 1, pos.character + 1)
   local lookup: lsp.Position
   if paren then
      lookup = lsp.position(paren.y - 1, paren.x - 1)
   else
      lookup = lsp.position(pos.line, pos.character - 1)
      active_arg = 0
   end

   -- the callee is located on tl's tokens, like a completion receiver, and
   -- its type read from where tl recorded it
   local type_info: tl.TypeInfo
   local callee_name: string
   if paren then
      local key = semantic.expression_key(tokens, ast_walk.token_index_at(tokens, paren.y, paren.x) - 1)
      if key then
         type_info = expression_type(doc, key, false)
         -- label `a.b:c(...)` for a name chain, else the last name
         local parts: {string} = {}
         for i = key.first, key.last do
            local t = tokens[i]
            if t.kind == "identifier" or t.tk == "." or t.tk == ":" then
               table.insert(parts, t.tk)
            else
               parts = {}
            end
         end
         if #parts > 0 and parts[1] ~= "." and parts[1] ~= ":" then
            callee_name = table.concat(parts)
         elseif tokens[key.last].kind == "identifier" then
            callee_name = tokens[key.last].tk
         end
      end
   end
   if type_info == nil then
      local node_info = handler_helper.get_node_info(self._document_manager, params, lookup)
      if node_info == nil or node_info.type ~= "(" then
         self._lsp_reader_writer:send_rpc(id, nil)
         return
      end
      logger:debug("Got nodeinfo: %s", node_info)
      type_info = doc:resolve_preceded_type(node_info, lookup)
      callee_name = node_info.preceded_by
   end
   if type_info == nil or not is_callable(type_info) then
      self._lsp_reader_writer:send_rpc(id, nil)
      return
   end

   local candidates: {tl.TypeInfo} = {}
   if type_info.t == tl.typecodes.POLY then
      for _, type_ref in ipairs(type_info.types) do
         table.insert(candidates, doc:resolve_type_ref(type_ref))
      end
   else
      table.insert(candidates, type_info)
   end

   local offset_labels = self._server_state:client_capability(
      "textDocument", "signatureHelp", "signatureInformation", "parameterInformation", "labelOffsetSupport")
   local per_signature_active = self._server_state:client_capability(
      "textDocument", "signatureHelp", "signatureInformation", "activeParameterSupport")
   local formats = self._server_state:client_capability(
      "textDocument", "signatureHelp", "signatureInformation", "documentationFormat") as {string}
   local doc_format = "plaintext"
   if formats and formats[1] == "markdown" then doc_format = "markdown" end
   local output: lsp_formatter.SignatureHelp = { signatures = {}, activeSignature = 0 }
   for _, candidate in ipairs(candidates) do
      if candidate and candidate.str then
         local args = doc:get_function_args_string(candidate)
         local label = lsp_formatter.create_function_string(candidate.str, args, callee_name, method_call)
         local parameters: {lsp_formatter.SignatureHelp.SignatureParameter} = {}
         for _, r in ipairs(lsp_formatter.label_parameter_ranges(label)) do
            if offset_labels then
               table.insert(parameters, {
                  label = { position.byte_to_utf16(label, r[1] - 1), position.byte_to_utf16(label, r[2] - 1) },
               })
            else
               table.insert(parameters, { label = label:sub(r[1], r[2] - 1) })
            end
         end
         local active = #parameters > 0 and math.min(active_arg, #parameters - 1) or nil
         if #output.signatures == 0 then
            output.activeParameter = active
         end
         local documentation: lsp_formatter.Documentation
         if candidate.y and candidate.y > 0 and candidate.file and candidate.file ~= "" then
            local text = self:_doc_at(doc, candidate.file, candidate.y)
            if text then
               documentation = { kind = doc_format, value = text }
            end
         end
         table.insert(output.signatures, {
            label = label,
            parameters = setmetatable(parameters, json.empty_array_mt as metatable<{lsp_formatter.SignatureHelp.SignatureParameter}>),
            documentation = documentation,
            activeParameter = per_signature_active and active or nil,
         })
      end
   end

   if #output.signatures == 0 then
      self._lsp_reader_writer:send_rpc(id, nil)
      return
   end
   self._lsp_reader_writer:send_rpc(id, output as {string:any})
end

-- The documentation comment of a record field or method, found through the
-- declarations of (record identity, name), as references does.
function LanguageFeatureHandlers:_field_doc(doc: Document, owner_key: string, name: string): string
   local loader = function(p: string): {symbols.Symbol} return handler_helper.load_symbols(self._document_manager, p) end
   local target: references.Target = { kind = "field", name = name, owner_key = owner_key }
   for _, decl in ipairs(references.declarations(target, loader)) do
      local text = self:_doc_at(doc, decl.file, decl.y)
      if text then
         return text
      end
   end
   return nil
end

function LanguageFeatureHandlers:_declaration_doc(doc: Document, pos: lsp.Position, type_info: tl.TypeInfo): string
   local normalize = function(p: string): string return self._server_state:absolute_path(p) end
   local loader = function(p: string): {symbols.Symbol} return handler_helper.load_symbols(self._document_manager, p) end
   local function doc_at(file: string, y: integer): string
      return self:_doc_at(doc, file, y)
   end
   local ok, target = pcall(references.resolve_target, handler_helper.view(doc), normalize, pos.line + 1, pos.character + 1)
   if not ok or target == nil then
      return nil
   end
   local decls = references.declarations(target as references.Target, loader)
   for _, decl in ipairs(decls) do
      local text = doc_at(decl.file, decl.y)
      if text then
         return text
      end
   end
   if #decls == 0 and (target as references.Target).kind == "field" and type_info
      and type_info.t == tl.typecodes.FUNCTION and type_info.y then
      return doc_at(type_info.file, type_info.y)
   end
   return nil
end

function LanguageFeatureHandlers:_on_hover(params: lsp.Method.Params, id: integer): nil
   local pos <const> = handler_helper.byte_position(self._document_manager, params)
   logger:trace("Received request for hover at position: %s", pos)
   local current = handler_helper.get_document(self._document_manager, params)
   if current then
      local member = references.enum_at(handler_helper.view(current, true), pos.line + 1, pos.character + 1)
      if member then
         local value = string.format("```teal\n%s.%s = %q\n```", member.enum_name, member.name, member.name)
         local comment = self:_doc_at(current, member.file, member.decl_y)
         if comment then value = value .. "\n\n" .. comment end
         self._lsp_reader_writer:send_rpc(id, {
            range = current:to_lsp_range(member.y, member.x, member.yend, member.xend),
            contents = { kind = "markdown", value = value },
         })
         return
      end
   end
   local node_info, doc = handler_helper.get_node_info(self._document_manager, params, pos)
   if node_info == nil then
      self._lsp_reader_writer:send_rpc(id, nil)
      return
   end

   local node_range: lsp.Range = {
      start = doc:byte_to_lsp_position(node_info.start_line, node_info.start_col),
      ["end"] = doc:byte_to_lsp_position(node_info.end_line, node_info.end_col),
   }

   -- tl's by_pos indexes field access but can omit the declaration key.
   -- Prefer the written type here, even when a local shadows the field name.
   if node_info.field_declaration then
      local text = "```teal\n" .. node_info.field_declaration .. "\n```"
      local comment = semantic.doc_comment(doc:get_tokens(), node_info.start_line + 1)
      if comment then
         text = text .. "\n\n" .. comment
      end
      self._lsp_reader_writer:send_rpc(id, {
         contents = { kind = "markdown", value = text },
         range = node_range,
      })
      return
   end

   local tks: {string} = {}
   local quick_type_info: tl.TypeInfo
   if node_info.type == "identifier" then
      -- resolve directly from by_pos at the identifier's position (works for
      -- locals/globals and, via the field-identifier store, for field access)
      if node_info.bypos_y then
         quick_type_info = doc:type_information_for_position(node_info.bypos_y, node_info.bypos_x)
      end
      -- only build the token-chain fallback when the by_pos lookup missed
      if quick_type_info == nil then
         -- parent types that show up with multiparts
         if handler_helper.indexable_parent_types[node_info.parent_type] then
            tks = Document.split_by_symbols(node_info.parent_source, node_info.self_type, node_info.source)
         else
            tks = Document.split_by_symbols(node_info.source, node_info.self_type)
         end
      end
   else
      logger:warning("Can't hover over anything that isn't an identifier atm: %s", node_info.type)
      self._lsp_reader_writer:send_rpc(id, {
         contents = { node_info.parent_type, ":", node_info.type },
         range = node_range,
      })
      return
   end

   local type_info = quick_type_info or doc:type_information_for_tokens(tks, pos.line, pos.character)

   if not type_info then
      self._lsp_reader_writer:send_rpc(id, nil)
      return
   end

   logger:debug("Successfully found type_info: %s", type_info)

   local type_str <const> = lsp_formatter.show_type(node_info, type_info, doc)
   local documentation = self:_declaration_doc(doc, pos, type_info)
   if documentation then
      type_str.value = type_str.value .. "\n\n" .. documentation
   end
   self._lsp_reader_writer:send_rpc(id, {
      contents = type_str,
      range = node_range,
   })
end

function LanguageFeatureHandlers:_inlay_hints_enabled(): boolean
   local externals = (self._server_state.config or {}).externals
   local ours = externals and (externals as {string:any}).teal_language_server
   return not (type(ours) == "table" and (ours as {string:any}).inlay_hints == false)
end

function LanguageFeatureHandlers:_on_inlay_hint(params: lsp.Method.Params, id: integer): nil
   local doc = handler_helper.get_document(self._document_manager, params)
   local result: {{string:any}} = {}
   if doc and self:_inlay_hints_enabled() then
      local range = params.range as lsp.Range
      local first_line = range and range.start.line + 1 or 1
      local last_line = range and range["end"].line + 1 or math.maxinteger
      local report = doc:get_type_report()
      local by_pos = report.by_pos[doc.uri.path]
      local function type_str_at(y: integer, x: integer): string
         local row = by_pos and by_pos[y]
         local type_id = row and row[x]
         local ti = type_id and report.types[type_id]
         return ti and ti.str
      end
      local ast = doc:get_ast()
      for _, h in ipairs(inlay_hints.compute(doc:get_tokens(), ast as ast_walk.AstNode, type_str_at, first_line, last_line)) do
         table.insert(result, {
            position = doc:to_lsp_position(h.y, h.x),
            label = h.label,
            kind = 1, -- InlayHintKind.Type
         })
      end
   end
   setmetatable(result, json.empty_array_mt as metatable<{{string:any}}>)
   self._lsp_reader_writer:send_rpc(id, result as {string:any})
end

-- completionItem/resolve: adds the documentation comment of the item's
-- declaration (see `data` in _on_completion). Other fields are returned as
-- they came.
function LanguageFeatureHandlers:_on_completion_resolve(params: lsp.Method.Params, id: integer): nil
   local item = params as {string:any}
   local data = item.data as {string:any}
   if type(data) == "table" and type(data.uri) == "string" then
      local doc = self._document_manager:get(Uri.parse(data.uri as string))
      local text: string
      if doc and data.version == doc.version then
         if type(data.owner) == "string" and type(data.name) == "string" then
            text = self:_field_doc(doc, data.owner as string, data.name as string)
         end
         if text == nil and type(data.line) == "number" then
            text = self:_doc_at(doc, data.file as string, math.floor(data.line as number))
         end
      end
      if text then
         local existing = item.documentation as {string:any}
         if type(existing) == "table" and type(existing.value) == "string" then
            existing.value = (existing.value as string) .. "\n\n" .. text
         else
            item.documentation = { kind = "markdown", value = text }
         end
      end
   end
   self._lsp_reader_writer:send_rpc(id, item)
end

function LanguageFeatureHandlers:_on_semantic_tokens(params: lsp.Method.Params, id: integer)
   local doc = handler_helper.get_document(self._document_manager, params)
   local data: {integer} = {}
   if doc then
      local previous_line, previous_start = 0, 0
      for _, loc in ipairs(references.semantic_locations(handler_helper.view(doc, true))) do
         local range = doc:to_lsp_range(loc.y, loc.x, loc.yend, loc.xend)
         local line, start = range.start.line, range.start.character
         table.insert(data, line - previous_line)
         table.insert(data, line == previous_line and start - previous_start or start)
         table.insert(data, range["end"].character - start)
         table.insert(data, loc.enum_member and 1 or 0) -- enumMember or parameter
         table.insert(data, 0) -- no modifiers
         previous_line, previous_start = line, start
      end
   end
   setmetatable(data, json.empty_array_mt as metatable<{integer}>)
   self._lsp_reader_writer:send_rpc(id, { data = data })
end

function LanguageFeatureHandlers:initialize()
   self._lsp_events_manager:set_handler("textDocument/semanticTokens/full", function(params: lsp.Method.Params, id: integer) self:_on_semantic_tokens(params, id) end)
   self._lsp_events_manager:set_handler("completionItem/resolve", function(params: lsp.Method.Params, id: integer) self:_on_completion_resolve(params, id) end)
   self._lsp_events_manager:set_handler("textDocument/completion", function(params: lsp.Method.Params, id: integer) self:_on_completion(params, id) end)
   self._lsp_events_manager:set_handler("textDocument/signatureHelp", function(params: lsp.Method.Params, id: integer) self:_on_signature_help(params, id) end)
   self._lsp_events_manager:set_handler("textDocument/hover", function(params: lsp.Method.Params, id: integer) self:_on_hover(params, id) end)
   self._lsp_events_manager:set_handler("textDocument/inlayHint", function(params: lsp.Method.Params, id: integer) self:_on_inlay_hint(params, id) end)
end

class.setup(LanguageFeatureHandlers, "LanguageFeatureHandlers", {})

return LanguageFeatureHandlers
