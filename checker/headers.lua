-- checker/headers.lua — .hds module headers: typed declarations for required modules.
-- require("x") resolves x.hds in header_dirs → the declared record type;
-- no header → the stdlib unknown boundary applies (require returns unknown).
--
-- Header grammar (one declaration per line, comments with --):
--   function module.member(param : type, ...) : rettype[, ...] end
-- Empty bodies are external: the checker trusts these signatures.
-- `...` as the last param → varargs; `...` in the rets → varargs returns.

local parser = require("parser.parser")

local cache = {}   -- path → { modules = {...}, incomplete = N } | { error = msg } | false

-- split "a, table[string, number], b" on depth-0 commas (bracket-aware)
local function split_top(s)
    local parts, depth, cur = {}, 0, ""
    for i = 1, #s do
        local c = s:sub(i, i)
        if c == "[" or c == "(" then
            depth = depth + 1
        elseif c == "]" or c == ")" then
            depth = depth - 1
        end
        if c == "," and depth == 0 then
            parts[#parts + 1] = cur
            cur = ""
        else
            cur = cur .. c
        end
    end
    parts[#parts + 1] = cur
    return parts
end

-- parse a type string via the parser's single type grammar
local function read_type(text, path, lineno)
    local ok, t = pcall(parser.parse_type_string, text)
    if not ok then
        error(path .. ":" .. lineno .. ": bad type '" .. text .. "' ("
            .. tostring(t):gsub("^.-: ", "") .. ")")
    end
    return t
end

-- parse one header's text → { modules = { name = { field = sig } }, incomplete = N }
-- signatures stay AST-typed; the checker converts them via from_ast at require time
local function parse_header(text, path)
    local modules = {}
    local incomplete = 0
    local lineno = 0
    for line in (text .. "\n"):gmatch("(.-)\n") do
        lineno = lineno + 1
        local trimmed = line:match("^%s*(.-)%s*$")
        if trimmed == "" or trimmed:sub(1, 2) == "--" then
            -- comment / blank
        elseif trimmed:sub(1, 2) == "#!" then
            incomplete = incomplete + 1               -- #!INCOMPLETE marker
        else
            local qual, params, rets = trimmed:match(
                "^function%s+([%w_/]+[%w_./]*)%s*%((.*)%)%s*(.-)%s*end%s*$")
            if not qual then
                error(path .. ":" .. lineno
                    .. ": expected 'function module.member(params) : ret end' — got: "
                    .. trimmed)
            end
            local parts = {}
            for p in qual:gmatch("[%w_/]+") do parts[#parts + 1] = p end
            if #parts < 2 then
                error(path .. ":" .. lineno
                    .. ": header declarations must be 'module.member' — got '" .. qual .. "'")
            end
            -- params: name : type | ...
            local ptypes = {}
            local varargs = false
            for _, raw in ipairs(split_top(params)) do
                local p = raw:match("^%s*(.-)%s*$")
                if p == "" then
                    -- trailing comma or empty param list
                elseif p == "..." then
                    varargs = true
                else
                    local pname, ptype = p:match("^([%w_]+)%s*:%s*(.+)$")
                    if not pname then
                        error(path .. ":" .. lineno .. ": param '" .. p
                            .. "' needs 'name : type'")
                    end
                    ptypes[#ptypes + 1] = read_type(ptype, path, lineno)
                end
            end
            -- rets: type | ... (first named ret wins; ... = varargs returns)
            local ret, ret_varargs = nil, false
            if rets and rets ~= "" then
                rets = rets:match("^:%s*(.-)%s*$")
                if not rets then
                    error(path .. ":" .. lineno .. ": malformed return clause")
                end
                for _, raw in ipairs(split_top(rets)) do
                    local r = raw:match("^%s*(.-)%s*$")
                    if r == "..." then
                        ret_varargs = true
                    elseif not ret then
                        ret = read_type(r, path, lineno)
                    end
                end
            end
            -- module = everything before the last dot; members nest under it.
            -- Slashed requires ("xmlhandler/tree") form nested module names.
            local modname = table.concat(parts, "/", 1, #parts - 1)
            local mod = modules[modname] or {}
            mod[parts[2]] = { kind = "function", params = ptypes,
                ret = ret, varargs = (varargs or ret_varargs) }
            modules[modname] = mod
        end
    end
    return { modules = modules, incomplete = incomplete }
end

-- resolve(name, dirs) → record_fields, hit | nil, nil
-- fields are { fname = sig } with AST-typed params/ret (checker converts).
-- A header that exists but fails to parse returns hit.error (loud, trusted input).
local function resolve(name, dirs)
    for _, d in ipairs(dirs or {}) do
        if type(d) == "string" and d ~= "" then
            local path = d .. "/" .. name .. ".hds"
            local hit = cache[path]
            if hit == nil then
                local fh = io.open(path, "r")
                if fh then
                    local text = fh:read("*a")
                    fh:close()
                    local ok, result = pcall(parse_header, text, path)
                    cache[path] = ok and result or { error = tostring(result):gsub("^.-: ", "") }
                else
                    cache[path] = false
                end
                hit = cache[path]
            end
            if hit then
                local mod = hit.modules and hit.modules[name]
                if mod then return mod, hit end
            end
        end
    end
    return nil, nil
end

-- Teal-style fallback: no .hds, but a plain .lua module exists next to the
-- source. Infer its shape (member existence + arity); param/ret types stay
-- unknown — plain Lua cannot prove them. Best effort: unparseable → nil.
local infer_cache = {}   -- path → fields | false

local function infer(name, dirs)
    local unknown_template = parser.parse_type_string("unknown")
    local function unknown_type()
        return { type = unknown_template.type, type_name = unknown_template.type_name, line = 1 }
    end
    for _, d in ipairs(dirs or {}) do
        if type(d) == "string" and d ~= "" then
            local path = d .. "/" .. name .. ".lua"
            local fields = infer_cache[path]
            if fields == nil then
                local fh = io.open(path, "r")
                if fh then
                    local text = fh:read("*a")
                    fh:close()
                    fields = false
                    local okp, nodes = pcall(parser.parse, parser.tokenize(text, "lua"))
                    if okp and type(nodes) == "table" then
                        local found = {}
                        local module_vars = {}   -- local tables presumed to be the module
                        -- template clone: the parser's own unknown Type node shape
                        local function add(fname, count)
                            if type(fname) == "string" and not found[fname] then
                                local ptypes = {}
                                for _ = 1, (count or 0) do
                                    ptypes[#ptypes + 1] = unknown_type()
                                end
                                found[fname] = { kind = "function", params = ptypes,
                                    ret = unknown_type(), varargs = false }
                            end
                        end
                        for _, stmt in ipairs(nodes) do
                            local st = stmt.type
                            if st == "LocalDeclaration" then
                                -- local M = { f = function(...) end, ... }
                                for i, name_node in ipairs(stmt.names or {}) do
                                    local val = stmt.values and stmt.values[i]
                                    if val and val.type == "TableConstruction" then
                                        module_vars[name_node.name] = true
                                        for _, f in ipairs(val.fields or {}) do
                                            local fname = f.name and (f.name.name or f.name.value)
                                            if fname and f.value
                                                and f.value.type == "FunctionDeclaration" then
                                                add(fname, #(f.value.parameters or {}))
                                            end
                                        end
                                    end
                                end
                            elseif st == "Assignment" then
                                -- M.f = function(...) end
                                for i, tgt in ipairs(stmt.variables or {}) do
                                    if tgt.type == "TableIndex" and tgt.table
                                        and tgt.table.type == "Identifier"
                                        and module_vars[tgt.table.name]
                                        and tgt.index
                                        and stmt.values and stmt.values[i]
                                        and stmt.values[i].type == "FunctionDeclaration" then
                                        add(tgt.index.name or tgt.index.value,
                                            #(stmt.values[i].parameters or {}))
                                    end
                                end
                            elseif st == "FunctionDeclaration" then
                                -- function M.f(...) end / function M:f(...)
                                local nm = stmt.name
                                if nm and nm.type == "TableIndex" and nm.table
                                    and nm.table.type == "Identifier"
                                    and module_vars[nm.table.name] and nm.index then
                                    add(nm.index.name or nm.index.value,
                                        #(stmt.parameters or {}))
                                end
                            elseif st == "ReturnStatement" then
                                -- return { f = function(...) end, ... }
                                local val = stmt.values and stmt.values[1]
                                if val and val.type == "TableConstruction" then
                                    for _, f in ipairs(val.fields or {}) do
                                        local fname = f.name and (f.name.name or f.name.value)
                                        if fname and f.value
                                            and f.value.type == "FunctionDeclaration" then
                                            add(fname, #(f.value.parameters or {}))
                                        end
                                    end
                                end
                            end
                        end
                        if next(found) then fields = found end
                    end
                else
                    fields = false
                end
                infer_cache[path] = fields
            end
            if fields then return fields end
        end
    end
    return nil
end

return { resolve = resolve, parse_header = parse_header, infer = infer }
