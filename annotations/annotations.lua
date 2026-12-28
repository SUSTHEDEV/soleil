-- annotations/annotations.lua — the .ads registry parser (Phase 1)
-- registry location: self-located from this module's own file path —
-- independent of arg[0] (whoever runs first) and of the caller's CWD
local BASE = (debug.getinfo(1, "S").source:sub(2):match("^(.*)/") or ".")
local Ads = {}

local KINDS = { warn = true, err = true, info = true }
local registry, import_registry = nil, nil

-- tagged line record: { tag = "import", module } |
--                     { tag = "annotation", name, payloads, kind } |
--                     nil (unrecognized)
local function parse_line(line)
    local mod = line:match('^import%s+"([%w_%.%/]+)"%s*$')
    if mod then return { tag = "import", module = mod:gsub("/", ".") } end

    local name, payloads, kind = line:match(
        "^%s*annotation%s+([%w_]+)%s*(%b())%s*:%s*([%w_]+)%s*$")
    if name then
        return { tag = "annotation", name = name, payloads = payloads:sub(2, -2), kind = kind }
    end

    name, kind = line:match("^%s*annotation%s+([%w_]+)%s*:%s*([%w_]+)%s*$")
    if name then
        return { tag = "annotation", name = name, payloads = "", kind = kind }
    end

    return nil
end

local function parse_payloads(str, lineno, path)
    if str == "" then return {} end
    local params = {}
    local depth, cur = 0, ""
    local parts = {}
    for i = 1, #str do                                    -- bracket-aware split
        local c = str:sub(i, i)
        if c == "[" or c == "(" then depth = depth + 1
        elseif c == "]" or c == ")" then depth = depth - 1 end
        if c == "," and depth == 0 then parts[#parts + 1] = cur; cur = ""
        else cur = cur .. c end
    end
    if cur:match("%S") then parts[#parts + 1] = cur end
    for _, part in ipairs(parts) do
        local pname, ptype = part:match("^%s*([%w_]+)%s*:%s*(.-)%s*$")
        if not pname then
            error(string.format("%s:%d: bad payload '%s'", path, lineno, part))
        end
        local ok, tast = pcall(require("parser.parser").parse_type_string, ptype)
        if not ok then
            error(string.format("%s:%d: bad type '%s' in payload '%s'",
                path, lineno, ptype, pname))
        end
        params[#params + 1] = { name = pname, type = tast }
    end
    return params
end

function Ads.load(path)
    path = path or BASE .. "/stdanot.ads"
    local fh = io.open(path, "r")
    if not fh then error("cannot open annotation registry: " .. path) end
    local reg = { annotations = {}, imports = {} }
    local lineno = 0
    for line in fh:lines() do
        lineno = lineno + 1
        local trimmed = line:match("^%s*(.-)%s*$") or ""
        if trimmed ~= "" and trimmed:sub(1, 2) ~= "--" then
            trimmed = trimmed:match("^(.-)%s*%-%-.*$") or trimmed   -- trailing comment
            local rec = parse_line(trimmed)
            if not rec then
                fh:close()
                error(string.format("%s:%d: unrecognized line: %s", path, lineno, trimmed))
            end
            if rec.tag == "import" then
                if reg.imports[rec.module] then
                    fh:close()
                    error(string.format("%s:%d: duplicate import '%s'",
                        path, lineno, rec.module))
                end
                table.insert(reg.imports, rec.module)
            else
                if not KINDS[rec.kind] then
                    fh:close()
                    error(string.format("%s:%d: unknown annotation kind '%s'",
                        path, lineno, rec.kind))
                end
                if reg.annotations[rec.name] then
                    fh:close()
                    error(string.format("%s:%d: duplicate annotation '%s'",
                        path, lineno, rec.name))
                end
                reg.annotations[rec.name] = {
                    params = parse_payloads(rec.payloads, lineno, path),
                    kind = rec.kind, line = lineno,
                }
            end
        end
    end
    fh:close()
    registry, import_registry = reg, reg.imports
    return reg
end

function Ads.get(name)
    if not registry then Ads.load() end
    return registry and registry.annotations[name] or nil
end

return Ads