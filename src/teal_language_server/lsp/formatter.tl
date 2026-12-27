local tl <const> = require("tl")

local Document <const> = require("teal_language_server.analysis.document")

local record lsp_formatter
   record Documentation
      kind: string
      value: string
   end

   record SignatureHelp
      record SignatureParameter
         label: {integer, integer} | string
         documentation: Documentation
      end

      record Signature
         label: string
         parameters: {SignatureParameter}
         documentation: Documentation
         activeParameter: integer
      end

      signatures: {Signature}
      activeSignature: integer
      activeParameter: integer
   end
end

-- Byte ranges [start, end) of the top-level parameters. Type arguments,
-- tables and function-typed parameters can each contain commas of their own.
function lsp_formatter.label_parameter_ranges(label: string): {{integer, integer}}
   local ranges: {{integer, integer}} = {}
   local open: integer
   local angle = 0
   for i = 1, #label do
      local c = label:sub(i, i)
      if c == "<" then angle = angle + 1
      elseif c == ">" then angle = angle - 1
      elseif c == "(" and angle == 0 then
         open = i
         break
      end
   end
   if open == nil then
      return ranges
   end
   local depth = 0
   local start = open + 1
   for i = start, #label do
      local c = label:sub(i, i)
      if depth == 0 and (c == ")" or c == ",") then
         local first, last = start, i
         while first < last and label:sub(first, first):match("%s") do first = first + 1 end
         while first < last and label:sub(last - 1, last - 1):match("%s") do last = last - 1 end
         if first < last then table.insert(ranges, { first, last }) end
         if c == ")" then break end
         start = i + 1
      elseif c == "(" or c == "{" or c == "<" then
         depth = depth + 1
      elseif c == ")" or c == "}" or c == ">" then
         depth = depth - 1
      end
   end
   return ranges
end

function lsp_formatter.create_function_string(type_string: string, arg_names: {string}, tk?: string, omit_receiver?: boolean): string
   local types, args, returns = type_string:match("^function(.-)(%b())(.-)$")
   if args == nil then
      return type_string
   end
   local parameters: {string} = {}
   for i, range in ipairs(lsp_formatter.label_parameter_ranges(args)) do
      if not (omit_receiver and i == 1) then
         local parameter = args:sub(range[1], range[2] - 1)
         local name = arg_names and arg_names[i]
         if name and name ~= "_" and name ~= "..." and parameter ~= name then
            parameter = name .. ": " .. parameter
         end
         table.insert(parameters, parameter)
      end
   end
   return (tk or "function") .. types .. "(" .. table.concat(parameters, ", ") .. ")" .. returns
end

local record StringBuilder
   strings: {string}

   build: function(self): string = macroexp(self: StringBuilder): string
      return table.concat(self.strings, "\n")
   end

   add: function(self, line: string): nil = macroexp(self: StringBuilder, line: string): nil
      return table.insert(self.strings, line)
   end
end

function lsp_formatter.show_type(node_info: Document.NodeInfo, type_info: tl.TypeInfo, doc: Document): lsp_formatter.Documentation
   local output: lsp_formatter.Documentation = {kind="markdown"}
   local sb: StringBuilder = {strings = {}}
   sb:add("```teal")

   -- `str` can be nil for some type reports (e.g. `self` used outside a method),
   -- which would crash the concatenations below; fall back to the source text.
   local safe_str <const> = type_info.str or node_info.source

   local label = node_info.source
   -- Keep the module or receiver on a declared method and simple field calls.
   -- Do not copy arbitrary expressions (e.g. chained calls) into the signature.
   local parent = node_info.parent_type
   if parent == "function_name" or parent == "index" or parent == "method_index" then
      local qualified = node_info.parent_source
      if qualified:match("^[%a_][%w_%.:]*[%.:]" .. label .. "$") then
         label = qualified
      end
   end

   if type_info.t == tl.typecodes.FUNCTION then
      local args = doc:get_function_args_string(type_info)
      if args ~= nil then
         sb:add("function " .. lsp_formatter.create_function_string(safe_str, args, label))
      else
         sb:add(label .. ": " .. safe_str)
      end

   elseif type_info.t == tl.typecodes.POLY then
      for i, type_ref in ipairs(type_info.types) do
         local func_info = doc:resolve_type_ref(type_ref)
         if func_info and func_info.str then
            local args = doc:get_function_args_string(func_info)
            if args ~= nil then
               sb:add("function " .. lsp_formatter.create_function_string(func_info.str, args, label))
            else
               local replaced_function = func_info.str:gsub("^function", label)
               sb:add(replaced_function)
            end
            if i < #type_info.types then
               sb:add("```")
               sb:add("or")
               sb:add("```teal")
            end
         end
      end

   elseif type_info.t == tl.typecodes.ENUM then
      sb:add("enum " .. safe_str)
      for _, _enum in ipairs(type_info.enums) do
         sb:add('   "' .. _enum .. '"')
      end
      sb:add("end")

   elseif type_info.t == tl.typecodes.RECORD then
      sb:add("record " .. safe_str)
      local keys: {string} = {}
      for key in pairs(type_info.fields) do
         table.insert(keys, key)
      end
      table.sort(keys)
      for _, key in ipairs(keys) do
         local type_ref_info = doc:resolve_type_ref(type_info.fields[key])
         if type_ref_info and type_ref_info.str then
            sb:add('   ' .. key .. ': ' .. type_ref_info.str)
         end
      end
      sb:add("end")

   else
      sb:add(node_info.source .. ": " .. safe_str)
   end
   sb:add("```")
   output.value = sb:build()
   return output
end

return lsp_formatter
