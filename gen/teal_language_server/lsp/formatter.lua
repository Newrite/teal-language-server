local _tl_compat; if (tonumber((_VERSION or ''):match('[%d.]*$')) or 0) < 5.3 then local p, m = pcall(require, 'compat53.module'); if p then _tl_compat = m end end; local ipairs = _tl_compat and _tl_compat.ipairs or ipairs; local pairs = _tl_compat and _tl_compat.pairs or pairs; local string = _tl_compat and _tl_compat.string or string; local table = _tl_compat and _tl_compat.table or table; local tl = require("tl")

local Document = require("teal_language_server.analysis.document")

local lsp_formatter = { Documentation = {}, SignatureHelp = { SignatureParameter = {}, Signature = {} } }


























function lsp_formatter.label_parameter_ranges(label)
   local ranges = {}
   local open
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

function lsp_formatter.create_function_string(type_string, arg_names, tk, omit_receiver)
   local types, args, returns = type_string:match("^function(.-)(%b())(.-)$")
   if args == nil then
      return type_string
   end
   local parameters = {}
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













function lsp_formatter.show_type(node_info, type_info, doc)
   local output = { kind = "markdown" }
   local sb = { strings = {} }
   table.insert(sb.strings, "```teal")



   local safe_str = type_info.str or node_info.source

   local label = node_info.source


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
         table.insert(sb.strings, "function " .. lsp_formatter.create_function_string(safe_str, args, label))
      else
         table.insert(sb.strings, label .. ": " .. safe_str)
      end

   elseif type_info.t == tl.typecodes.POLY then
      for i, type_ref in ipairs(type_info.types) do
         local func_info = doc:resolve_type_ref(type_ref)
         if func_info and func_info.str then
            local args = doc:get_function_args_string(func_info)
            if args ~= nil then
               table.insert(sb.strings, "function " .. lsp_formatter.create_function_string(func_info.str, args, label))
            else
               local replaced_function = func_info.str:gsub("^function", label)
               table.insert(sb.strings, replaced_function)
            end
            if i < #type_info.types then
               table.insert(sb.strings, "```")
               table.insert(sb.strings, "or")
               table.insert(sb.strings, "```teal")
            end
         end
      end

   elseif type_info.t == tl.typecodes.ENUM then
      table.insert(sb.strings, "enum " .. safe_str)
      for _, _enum in ipairs(type_info.enums) do
         table.insert(sb.strings, '   "' .. _enum .. '"')
      end
      table.insert(sb.strings, "end")

   elseif type_info.t == tl.typecodes.RECORD then
      table.insert(sb.strings, "record " .. safe_str)
      local keys = {}
      for key in pairs(type_info.fields) do
         table.insert(keys, key)
      end
      table.sort(keys)
      for _, key in ipairs(keys) do
         local type_ref_info = doc:resolve_type_ref(type_info.fields[key])
         if type_ref_info and type_ref_info.str then
            table.insert(sb.strings, '   ' .. key .. ': ' .. type_ref_info.str)
         end
      end
      table.insert(sb.strings, "end")

   else
      table.insert(sb.strings, node_info.source .. ": " .. safe_str)
   end
   table.insert(sb.strings, "```")
   output.value = table.concat(sb.strings, "\n")
   return output
end

return lsp_formatter
