local _tl_compat; if (tonumber((_VERSION or ''):match('[%d.]*$')) or 0) < 5.3 then local p, m = pcall(require, 'compat53.module'); if p then _tl_compat = m end end; local ipairs = _tl_compat and _tl_compat.ipairs or ipairs; local math = _tl_compat and _tl_compat.math or math; local _tl_math_maxinteger = math.maxinteger or math.pow(2, 53); local pairs = _tl_compat and _tl_compat.pairs or pairs; local pcall = _tl_compat and _tl_compat.pcall or pcall; local string = _tl_compat and _tl_compat.string or string; local table = _tl_compat and _tl_compat.table or table; local _module_name = "handlers.language_feature"

local handler_helper = require("teal_language_server.handlers.handler_helper")
local DocumentManager = require("teal_language_server.analysis.document_manager")
local ServerState = require("teal_language_server.server_state")
local workspace_index = require("teal_language_server.analysis.workspace_index")
local position = require("teal_language_server.util.position")
local ast_walk = require("teal_language_server.analysis.diagnostics.ast_walk")
local inlay_hints = require("teal_language_server.analysis.inlay_hints")
local completion = require("teal_language_server.analysis.completion")
local semantic = require("teal_language_server.analysis.semantic")
local references = require("teal_language_server.analysis.references")
local symbols = require("teal_language_server.analysis.symbols")
local Document = require("teal_language_server.analysis.document")
local LspReaderWriter = require("teal_language_server.lsp.reader_writer")
local LspEventsManager = require("teal_language_server.lsp.events_manager")
local lsp = require("teal_language_server.lsp.protocol")
local Uri = require("teal_language_server.util.uri")
local logging = require("teal_language_server.logging")
local class = require("teal_language_server.util.class")
local tl = require("tl")
local lsp_formatter = require("teal_language_server.lsp.formatter")
local json = require("cjson")

local logger = logging.get_logger(_module_name)

local LanguageFeatureHandlers = {}








function LanguageFeatureHandlers:__init(lsp_events_manager, lsp_reader_writer, document_manager, server_state)
   self._lsp_events_manager = lsp_events_manager
   self._lsp_reader_writer = lsp_reader_writer
   self._document_manager = document_manager
   self._server_state = server_state
end

local function is_callable(ti)
   return ti.t == tl.typecodes.FUNCTION or ti.t == tl.typecodes.POLY
end


local function snippet_escape(s)
   return (s:gsub("[%$}\\]", "\\%0"))
end






function LanguageFeatureHandlers:_completion_item(doc, key, ti, colon_access, followed_by_call)
   local item = {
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
         local placeholders = {}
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


local function quote_content(text, quote)
   return (text:gsub(".", function(c)
      if c == quote or c == "\\" then
         return "\\" .. c
      elseif c:match("%c") then
         return string.format("\\%03d", c:byte())
      end
      return c
   end))
end

function LanguageFeatureHandlers:_project_modules()
   return workspace_index.modules(self._server_state:get_workspace_index(),
   function(path) return self._server_state:absolute_path(path) end,
   self._server_state:get_env())
end

function LanguageFeatureHandlers:_require_items(doc, ctx)
   local range = doc:to_lsp_range(ctx.literal.y, ctx.content_x, ctx.literal.y, ctx.content_xend)
   local quote = ctx.literal.tk:sub(1, 1)
   local items = {}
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

local candidate_kind_to_lsp = {
   field = lsp.completion_item_kind.Field,
   method = lsp.completion_item_kind.Method,
   ["function"] = lsp.completion_item_kind.Function,
   variable = lsp.completion_item_kind.Variable,
   keyword = lsp.completion_item_kind.Keyword,
   enum_member = lsp.completion_item_kind.EnumMember,
   module = lsp.completion_item_kind.Module,
}

local function type_kind_to_lsp(ti)
   if ti and ti.t == tl.typecodes.ENUM then
      return lsp.completion_item_kind.Enum
   elseif ti and ti.t == tl.typecodes.INTERFACE then
      return lsp.completion_item_kind.Interface
   end
   return lsp.completion_item_kind.Class
end











local function expression_type(doc, key, names_only)
   if not names_only then
      local ti = doc:type_of_expression(key)
      if ti then
         return ti
      end
   end
   local tokens = doc:get_tokens()
   local names = {}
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




function LanguageFeatureHandlers:_auto_import_candidates(doc, ctx, in_scope)
   if ctx.prefix == "" then
      return {}
   end
   local visible = {}
   for _, c in ipairs(in_scope) do
      visible[c.label] = true
   end
   local tokens = doc:get_tokens()
   completion.reserve_other_names(tokens, ctx, visible)
   local modules = {}
   for _, m in ipairs(self:_project_modules()) do
      table.insert(modules, { name = m.name, path = m.path })
   end
   return completion.auto_import_candidates(modules, doc.uri.path,
   completion.required_modules(tokens), visible, ctx.prefix)
end



function LanguageFeatureHandlers:_import_edit(doc, name, module)
   local line = completion.import_insertion_line(doc:get_tokens()) - 1
   local text = string.format("local %s = require(\"%s\")", name, quote_content(module, "\""))
   local newline = doc.content:find("\r\n", 1, true) and "\r\n" or "\n"
   local line_count = #position.split_lines(doc.content)
   if line >= line_count and doc.content:sub(-1) ~= "\n" then

      local last = line_count - 1
      local at = doc:byte_to_lsp_position(last, #doc:get_line(last))
      return { range = { start = at, ["end"] = at }, newText = newline .. text }
   end
   local at = lsp.position(line, 0)
   return { range = { start = at, ["end"] = at }, newText = text .. newline }
end


local function literal_expected_types(doc, ctx)
   local report = doc:get_type_report()
   local tokens = doc:get_tokens()
   if ctx.literal_source == "argument" then
      local callee = semantic.expression_key(tokens, ctx.call_paren - 1)
      local fn = callee and expression_type(doc, callee, false)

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




function LanguageFeatureHandlers:_literal_items(doc, ctx)
   local report = doc:get_type_report()
   local values = {}
   local seen = {}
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
   local range = {
      start = doc:to_lsp_position(y, ctx.content_x),
      ["end"] = doc:to_lsp_position(y, ctx.content_xend),
   }
   local items = {}
   for _, v in ipairs(values) do
      table.insert(items, {
         label = v,
         kind = lsp.completion_item_kind.EnumMember,

         filterText = v,
         sortText = string.format("%02d_%s", completion.tiers.member_field, v),
         textEdit = { range = range, newText = quote_content(v, ctx.literal.tk:sub(1, 1)) },
      })
   end
   return items
end




local function constructor_type(doc, ctx)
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
      while tokens[first] and tokens[first].y == prior.y and tokens[first].tk ~= "local" and tokens[first].tk ~= "global" and
         tokens[first].tk ~= "=" and tokens[first].tk ~= ";" do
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

function LanguageFeatureHandlers:_on_completion(params, id)
   local doc = handler_helper.get_document(self._document_manager, params)
   if doc == nil then
      self._lsp_reader_writer:send_rpc(id, nil)
      return
   end
   local pos = doc:to_byte_position(params.position)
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
      setmetatable(literal_items, json.empty_array_mt)
      self._lsp_reader_writer:send_rpc(id, { isIncomplete = false, items = literal_items })
      return
   end

   local report = doc:get_type_report()
   local path = doc.uri.path
   local candidates

   local member_receiver
   local enum_receiver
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



   local owner_key
   do
      if member_receiver and (member_receiver.t == tl.typecodes.RECORD or member_receiver.t == tl.typecodes.INTERFACE) and
         member_receiver.y and member_receiver.x then
         owner_key = self._server_state:absolute_path((member_receiver.file and member_receiver.file ~= "") and member_receiver.file or path) ..
         ":" .. member_receiver.y .. ":" .. member_receiver.x
      end
   end
   local scope_decls = {}
   if ctx.kind == "scope" or ctx.kind == "type" then
      for _, sym in ipairs(semantic.visible_symbols(report, path, pos.line + 1, pos.character + 1)) do
         scope_decls[sym.name] = sym.y
      end
   end

   local edit_range = doc:to_lsp_range(ctx.prefix_y, ctx.prefix_x, ctx.prefix_y, ctx.prefix_xend)
   local items = {}
   for _, c in ipairs(completion.sort(candidates)) do
      local import_edit = c.kind == "auto_import" and self:_import_edit(doc, c.label, c.module)
      if import_edit then
         local import_range = import_edit.range
         local insertion = import_range.start

         if insertion.line == edit_range.start.line and insertion.character >= edit_range.start.character and
            insertion.character <= edit_range["end"].character then
            goto continue
         end
      end
      local item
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
         local decl_file, decl_line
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

   setmetatable(items, json.empty_array_mt)
   logger:debug("Sending %d back to client", #items)
   self._lsp_reader_writer:send_rpc(id, {

      isIncomplete = ctx.kind == "scope",
      items = items,
   })
end




function LanguageFeatureHandlers:_doc_at(doc, file, y)
   file = (file == nil or file == "") and doc.uri.path or self._server_state:absolute_path(file)
   local open_doc = self._document_manager:get(Uri.uri_from_path(file))
   local tokens = open_doc and open_doc:get_tokens() or doc:_tokens_of_file(file)
   return tokens and semantic.doc_comment(tokens, y)
end

function LanguageFeatureHandlers:_on_signature_help(params, id)
   local pos = handler_helper.byte_position(self._document_manager, params)
   local doc = handler_helper.get_document(self._document_manager, params)
   if doc == nil then
      self._lsp_reader_writer:send_rpc(id, nil)
      return
   end



   local tokens = doc:get_tokens()
   local paren, active_arg, method_call = semantic.enclosing_call(tokens, pos.line + 1, pos.character + 1)
   local lookup
   if paren then
      lookup = lsp.position(paren.y - 1, paren.x - 1)
   else
      lookup = lsp.position(pos.line, pos.character - 1)
      active_arg = 0
   end



   local type_info
   local callee_name
   if paren then
      local key = semantic.expression_key(tokens, ast_walk.token_index_at(tokens, paren.y, paren.x) - 1)
      if key then
         type_info = expression_type(doc, key, false)

         local parts = {}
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

   local candidates = {}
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
   "textDocument", "signatureHelp", "signatureInformation", "documentationFormat")
   local doc_format = "plaintext"
   if formats and formats[1] == "markdown" then doc_format = "markdown" end
   local output = { signatures = {}, activeSignature = 0 }
   for _, candidate in ipairs(candidates) do
      if candidate and candidate.str then
         local args = doc:get_function_args_string(candidate)
         local label = lsp_formatter.create_function_string(candidate.str, args, callee_name, method_call)
         local parameters = {}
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
         local documentation
         if candidate.y and candidate.y > 0 and candidate.file and candidate.file ~= "" then
            local text = self:_doc_at(doc, candidate.file, candidate.y)
            if text then
               documentation = { kind = doc_format, value = text }
            end
         end
         table.insert(output.signatures, {
            label = label,
            parameters = setmetatable(parameters, json.empty_array_mt),
            documentation = documentation,
            activeParameter = per_signature_active and active or nil,
         })
      end
   end

   if #output.signatures == 0 then
      self._lsp_reader_writer:send_rpc(id, nil)
      return
   end
   self._lsp_reader_writer:send_rpc(id, output)
end



function LanguageFeatureHandlers:_field_doc(doc, owner_key, name)
   local loader = function(p) return handler_helper.load_symbols(self._document_manager, p) end
   local target = { kind = "field", name = name, owner_key = owner_key }
   for _, decl in ipairs(references.declarations(target, loader)) do
      local text = self:_doc_at(doc, decl.file, decl.y)
      if text then
         return text
      end
   end
   return nil
end

function LanguageFeatureHandlers:_declaration_doc(doc, pos, type_info)
   local normalize = function(p) return self._server_state:absolute_path(p) end
   local loader = function(p) return handler_helper.load_symbols(self._document_manager, p) end
   local function doc_at(file, y)
      return self:_doc_at(doc, file, y)
   end
   local ok, target = pcall(references.resolve_target, handler_helper.view(doc), normalize, pos.line + 1, pos.character + 1)
   if not ok or target == nil then
      return nil
   end
   local decls = references.declarations(target, loader)
   for _, decl in ipairs(decls) do
      local text = doc_at(decl.file, decl.y)
      if text then
         return text
      end
   end
   if #decls == 0 and (target).kind == "field" and type_info and
      type_info.t == tl.typecodes.FUNCTION and type_info.y then
      return doc_at(type_info.file, type_info.y)
   end
   return nil
end

function LanguageFeatureHandlers:_on_hover(params, id)
   local pos = handler_helper.byte_position(self._document_manager, params)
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

   local node_range = {
      start = doc:byte_to_lsp_position(node_info.start_line, node_info.start_col),
      ["end"] = doc:byte_to_lsp_position(node_info.end_line, node_info.end_col),
   }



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

   local tks = {}
   local quick_type_info
   if node_info.type == "identifier" then


      if node_info.bypos_y then
         quick_type_info = doc:type_information_for_position(node_info.bypos_y, node_info.bypos_x)
      end

      if quick_type_info == nil then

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

   local type_str = lsp_formatter.show_type(node_info, type_info, doc)
   local documentation = self:_declaration_doc(doc, pos, type_info)
   if documentation then
      type_str.value = type_str.value .. "\n\n" .. documentation
   end
   self._lsp_reader_writer:send_rpc(id, {
      contents = type_str,
      range = node_range,
   })
end

function LanguageFeatureHandlers:_inlay_hints_enabled()
   local externals = (self._server_state.config or {}).externals
   local ours = externals and (externals).teal_language_server
   return not (type(ours) == "table" and (ours).inlay_hints == false)
end

function LanguageFeatureHandlers:_on_inlay_hint(params, id)
   local doc = handler_helper.get_document(self._document_manager, params)
   local result = {}
   if doc and self:_inlay_hints_enabled() then
      local range = params.range
      local first_line = range and range.start.line + 1 or 1
      local last_line = range and range["end"].line + 1 or _tl_math_maxinteger
      local report = doc:get_type_report()
      local by_pos = report.by_pos[doc.uri.path]
      local function type_str_at(y, x)
         local row = by_pos and by_pos[y]
         local type_id = row and row[x]
         local ti = type_id and report.types[type_id]
         return ti and ti.str
      end
      local ast = doc:get_ast()
      for _, h in ipairs(inlay_hints.compute(doc:get_tokens(), ast, type_str_at, first_line, last_line)) do
         table.insert(result, {
            position = doc:to_lsp_position(h.y, h.x),
            label = h.label,
            kind = 1,
         })
      end
   end
   setmetatable(result, json.empty_array_mt)
   self._lsp_reader_writer:send_rpc(id, result)
end




function LanguageFeatureHandlers:_on_completion_resolve(params, id)
   local item = params
   local data = item.data
   if type(data) == "table" and type(data.uri) == "string" then
      local doc = self._document_manager:get(Uri.parse(data.uri))
      local text
      if doc and data.version == doc.version then
         if type(data.owner) == "string" and type(data.name) == "string" then
            text = self:_field_doc(doc, data.owner, data.name)
         end
         if text == nil and type(data.line) == "number" then
            text = self:_doc_at(doc, data.file, math.floor(data.line))
         end
      end
      if text then
         local existing = item.documentation
         if type(existing) == "table" and type(existing.value) == "string" then
            existing.value = (existing.value) .. "\n\n" .. text
         else
            item.documentation = { kind = "markdown", value = text }
         end
      end
   end
   self._lsp_reader_writer:send_rpc(id, item)
end

function LanguageFeatureHandlers:_on_semantic_tokens(params, id)
   local doc = handler_helper.get_document(self._document_manager, params)
   local data = {}
   if doc then
      local previous_line, previous_start = 0, 0
      for _, loc in ipairs(references.semantic_locations(handler_helper.view(doc, true))) do
         local range = doc:to_lsp_range(loc.y, loc.x, loc.yend, loc.xend)
         local line, start = range.start.line, range.start.character
         table.insert(data, line - previous_line)
         table.insert(data, line == previous_line and start - previous_start or start)
         table.insert(data, range["end"].character - start)
         table.insert(data, loc.enum_member and 1 or 0)
         table.insert(data, 0)
         previous_line, previous_start = line, start
      end
   end
   setmetatable(data, json.empty_array_mt)
   self._lsp_reader_writer:send_rpc(id, { data = data })
end

function LanguageFeatureHandlers:initialize()
   self._lsp_events_manager:set_handler("textDocument/semanticTokens/full", function(params, id) self:_on_semantic_tokens(params, id) end)
   self._lsp_events_manager:set_handler("completionItem/resolve", function(params, id) self:_on_completion_resolve(params, id) end)
   self._lsp_events_manager:set_handler("textDocument/completion", function(params, id) self:_on_completion(params, id) end)
   self._lsp_events_manager:set_handler("textDocument/signatureHelp", function(params, id) self:_on_signature_help(params, id) end)
   self._lsp_events_manager:set_handler("textDocument/hover", function(params, id) self:_on_hover(params, id) end)
   self._lsp_events_manager:set_handler("textDocument/inlayHint", function(params, id) self:_on_inlay_hint(params, id) end)
end

class.setup(LanguageFeatureHandlers, "LanguageFeatureHandlers", {})

return LanguageFeatureHandlers
