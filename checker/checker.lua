-- checker/checker.lua — the Soleil type checker
-- Tree-walking, no execution. Walks the AST the parser produced, infers
-- expression types, and checks them against declarations (SPEC §2-§5).
-- Loud by contract: every violation raises with a line number.

local stdlib = require("checker.stdlib")
local headers = require("checker.headers")
local ads = require("annotations.annotations")
local dbg_tb = debug and debug.traceback -- header for stdlib type checking
local Checker = {}

-- ===========================================================================
-- 4. SCOPE CHAIN — block-structured symbol table
-- ===========================================================================

local function new_scope(parent, in_loop, fn_ret)
    return { vars = {}, parent = parent, in_loop = in_loop or false, fn_ret = fn_ret }
end

local function current_ret(scope)
    local s = scope
    while s do
        if s.fn_ret ~= nil then return s.fn_ret, s end
        s = s.parent
    end
    return nil, nil
end -- Deprecated, but still stay for compatibility

local function current_rets(scope)
    local s = scope
    while s do
        if s.fn_ret ~= nil then return s.fn_ret end     -- fn_ret now holds the list
        s = s.parent
    end
    return nil
end 

local function current_class(scope)
    local s = scope
    while s do
        if s.current_class_type then return s.current_class_type end
        s = s.parent
    end
    return nil
end

local function class_chain(scope)                 -- all enclosing classes, nearest first
    local chain, s = {}, scope
    while s do
        if s.current_class_type then chain[#chain + 1] = s.current_class_type end
        s = s.parent
    end
    return chain
end

local function find_member(ct, table_name, member_name)
    local c = ct
    while c do
        if c.class_type ~= "interface" then
            local mem = c[table_name][member_name]
            if mem then return mem end
        end
        c = c.base_class
    end
    return nil
end

local function declare(scope, name, t)
    scope.vars[name] = t
end

local function lookup(scope, name)
    local s = scope
    while s do
        local t = s.vars[name]
        if t then return t end
        s = s.parent
    end
    return nil
end

-- dotted-lvalue canonical key ("self.v") — for field-level narrowing shadows
local function lvalue_key(node)
    if node.type == "Identifier" then return node.name end
    if node.type == "TableIndex" and node.via_dot then
        local base = lvalue_key(node.table)
        if base then return base .. "." .. node.index.name end
    end
    return nil
end

local function lookup_field_narrow(scope, key)
    local s = scope
    while s do
        if s.field_narrows and s.field_narrows[key] then return s.field_narrows[key] end
        s = s.parent
    end
    return nil
end

local function lookup_owner(scope, name)     -- which scope declared it (nil = none)
    local s = scope
    while s do
        if s.vars[name] then return s end
        s = s.parent
    end
    return nil
end

local function mark_unassigned(scope, name)
    scope.unassigned = scope.unassigned or {}
    scope.unassigned[name] = true
end

local type_error               -- from_ast's unknown-type errors carry node lines

local function check_unassigned(scope, name, node)
    local owner = lookup_owner(scope, name)
    if owner and owner.unassigned and owner.unassigned[name] then
        type_error("'" .. name .. "' used before assignment — initialize at "
            .. "declaration or declare it nullable", node)
    end
end

local function clear_unassigned(scope, name)
    local owner = lookup_owner(scope, name)
    if owner == scope and owner.unassigned then   -- straight-line only
        owner.unassigned[name] = nil
    end
end

-- ===========================================================================
-- 1. TYPE MODEL (internal — converted from AST type nodes, never reused raw)
--    T := { kind = "primitive", name = "number"|"string"|"boolean"|"nil"|"any" }
--       | { kind = "table", form = "array"|"map"|"any", key = T, value = T }
--       | { kind = "function", params = {T,...}, ret = T, varargs = boolean }
--       | { kind = "union", members = {T,...} }        -- nil-ness lives in members
--       | { kind = "class", name = string }            -- §4, future
--       | { kind = "record", fields = {name -> T}} -- reserved for header files
-- ===========================================================================

local function prim(name) return { kind = "primitive", name = name } end
local T_NUMBER, T_STRING, T_BOOLEAN = prim("number"), prim("string"), prim("boolean")
local T_NIL, T_ANY, T_UNKNOWN = prim("nil"), prim("any"), prim("unknown")

-- structural type key: two identically-shaped types dedupe to one union
-- member (tostring-based identity collapsed distinct-but-equal function
-- types, leaving union{fn, fn} that calls rejected)
local function type_key(t)
    if t.kind == "primitive" then return "p:" .. t.name end
    if t.kind == "union" then
        local keys = {}
        for _, m in ipairs(t.members) do keys[#keys + 1] = type_key(m) end
        table.sort(keys)
        return "u:[" .. table.concat(keys, "|") .. "]"
    end
    if t.kind == "table" then
        return "t:" .. tostring(t.form) .. ":" .. type_key(t.key) .. ":" .. type_key(t.value)
    end
    if t.kind == "function" then
        local ps, rs = {}, {}
        for _, p in ipairs(t.params or {}) do ps[#ps + 1] = type_key(p) end
        for _, r in ipairs(t.rets or (t.ret and { t.ret } or {})) do rs[#rs + 1] = type_key(r) end
        return "f:[" .. table.concat(ps, ",") .. "]->[" .. table.concat(rs, ",") .. "]"
    end
    if t.kind == "class" then return "c:" .. tostring(t.qname or t.name) end
    return tostring(t)      -- records: pointer identity IS their semantics
end

local function union(members)
    -- flatten nested unions (index reads wrap the WHOLE element union in nil-
    -- removal guards, producing union(union(C,S), nil)) and dedupe members
    local flat, seen = {}, {}
    local function add(m)
        if m.kind == "union" then
            for _, n in ipairs(m.members) do add(n) end
            return
        end
        local key = type_key(m)
        if not seen[key] then
            seen[key] = true
            flat[#flat + 1] = m
        end
    end
    for _, m in ipairs(members) do add(m) end
    if #flat == 1 then return flat[1] end       -- a union of one is just the type
    return { kind = "union", members = flat }
end
local function has_nil_member(t)
    for _, m in ipairs(t.members) do
        if m.kind == "primitive" and m.name == "nil" then return true end
    end
    return false
end
local function strip_nil(t)
    if t.kind ~= "union" then return t end
    local kept = {}
    for _, m in ipairs(t.members) do
        if not (m.kind == "primitive" and m.name == "nil") then
            kept[#kept + 1] = m
        end
    end
    if #kept == #t.members then return t end
    if #kept == 0 then return T_NIL end
    if #kept == 1 then return kept[1] end
    return union(kept)
end
local function record(fields) return { kind = "record", fields = fields } end -- kind of internal, not the same as data classes
local function class(name, class_type, abstract, fields, methods, base_class) return { 
    kind = "class",
    name = name,
    class_type = class_type, -- valid types are: class, interface, object and data
    abstract = abstract, -- is it abstract (reminder: data classes, objects and interfaces cannot be abstract)?
    fields = fields, 
    methods = methods, 
    base_class = base_class -- the base class's table that this class extends
} end

-- Soleil.toml wiring is deferred; until it returns, defaults hold the line.
-- (options.allow_incomplete = true is the lenient-INCOMPLETE mode, settable
-- via the API once config lands)
local options = { allow_incomplete = false }

local describe  -- forward
-- unknownish: the dynamic quarantine in any shape — bare unknown/any, or a
-- union carrying them (unknown? is union(unknown, nil))
local function unknownish(t)
    if t.kind == "primitive" and (t.name == "unknown" or t.name == "any") then return true end
    if t.kind == "union" then
        for _, m in ipairs(t.members) do
            if m.kind == "primitive" and (m.name == "unknown" or m.name == "any") then return true end
        end
    end
    return false
end

describe = function(t)
    if t.kind == "primitive" then return t.name end
    if t.kind == "table" then
        return "table[" .. describe(t.key) .. ", " .. describe(t.value) .. "]"
    end
    if t.kind == "union" then
        local parts = {}
        for _, m in ipairs(t.members) do parts[#parts + 1] = describe(m) end
        return table.concat(parts, " | ")
    end
    if t.kind == "function" then return "function" end

    if t.kind == "record" then return "record" end

    if t.kind == "class" then return t.name end
    return t.kind
end

local function is_nil(t)
    return t.kind == "primitive" and t.name == "nil"
end

local function contains_nil(t)
    if t.kind ~= "union" then return is_nil(t) end
    for _, m in ipairs(t.members) do
        if is_nil(m) then return true end
    end
    return false
end

local function contains_break(node)
    if type(node) ~= "table" then return false end
    if node.type then
        if node.type == "BreakStatement" then return true end
        for k, v in pairs(node) do
            if k ~= "type" and type(v) == "table" and contains_break(v) then return true end
        end
    else
        for _, v in ipairs(node) do
            if contains_break(v) then return true end
        end
    end
    return false
end

local function definitely_returns(stmts, scope) -- very trust me bro feature, indeed
    for _, s in ipairs(stmts) do
        if s.type == "ReturnStatement" then return true end
        if s.type == "Block" and definitely_returns(s.statements, scope) then return true end
        -- `while true do ... end` never falls through: it returns somewhere or
        -- loops forever — either way control cannot exit past it. (A break
        -- would be an escape hatch; without one this is terminal.)
        if s.type == "WhileLoop" and s.condition.type == "Boolean"
              and s.condition.value == true
              and not contains_break(s.body) then
            return true
        end
        if s.type == "FunctionCall" and s.func.type == "Identifier" then
            -- error() terminates; so does any declared noreturn function
            -- (Kotlin's Nothing: a helper that always raises is a terminator)
            if s.func.name == "error" then
                return true
            end
            if scope then
                local callee = lookup(scope, s.func.name)
                if callee and callee.kind == "function" and callee.noreturn then
                    return true
                end
            end
        end
        if s.type == "IfStatement" and s.elseBlock then
            -- both branches must provably return; elseif chains nest in elseBlock
            if definitely_returns(s.thenBlock.statements, scope)
               and (s.elseBlock.type ~= "Block"          -- nested elseif chain
                    or definitely_returns(s.elseBlock.statements, scope)) then
                return true
            end
        end
    end
    return false
end

-- ===========================================================================
-- 2. AST TYPE NODE -> INTERNAL TYPE
--    Nullable is normalized away: T? becomes union{T, nil} — the one
--    canonical representation decided for nullability.
-- ===========================================================================
local class_registry = {}
local checker_warn             -- defined with type_error; used by from_ast warns
local checker_info               -- info-tier diagnostics: style hints, never gating
local qname_taken = {}       -- unique flat names for emitted classes

local function from_ast(node, scope, any_ok)
    if not node then return T_ANY end
    if node.type == "Type" then
        local name = node.type_name
        local base
        if name == "number" or name == "string" or name == "boolean"
           or name == "nil" or name == "any" or name == "unknown" then
            if name == "any" then
                if not any_ok then
                    type_error("`any` is deprecated — declare dynamic tables as"
                        .. " table[K, V] with unknown, and route dynamic values"
                        .. " through unknown", node)
                end
                checker_warn("`any` is deprecated — declare this table as"
                    .. " table[K, V] with unknown instead", node)
            end
            base = prim(name)
        else
            local ct = lookup(scope, name)        -- classes resolve through scopes now
            if not ct then
                type_error("unknown type '" .. name .. "'"
                    .. (name == "int" and " — did you mean 'number'?" or ""), node)
            end
            base = ct
        end
        if node.nullable then
            return union({ base, T_NIL })
        end
        return base
    elseif node.type == "TableType" then
        -- the brackets are any's one legal home
        local kt = from_ast(node.key, scope, true)
        -- keys cannot be nil: Lua throws on t[nil] = v, so a nullable key
        -- declares an unsatisfiable contract — rejected at the declaration
        if kt.kind == "primitive" and kt.name == "nil" then
            type_error("table keys cannot be nil — remove the nullability"
                .. " from the key type", node)
        end
        if kt.kind == "union" and has_nil_member(kt) then
            type_error("table keys cannot be nullable — nil is not a storable"
                .. " key (declare the key without '?')", node)
        end
        -- boolean is the only finite primitive: 2 storable keys, ever
        if kt.kind == "primitive" and kt.name == "boolean" then
            checker_warn("boolean-keyed tables hold at most two entries —"
                .. " prefer two nullable fields or a class", node)
        end
        return { kind = "table", form = node.form,
                 key = kt,
                 value = from_ast(node.value, scope, true) }
    elseif node.type == "UnionType" then
        local members = {}
        for _, m in ipairs(node.types) do
            members[#members + 1] = from_ast(m, scope, any_ok)
        end
        return union(members)
    elseif node.type == "FunctionType" then
        -- (params) -> (rets): the internal function kind already exists —
        -- declarations and arrows are the same type. rets is always a list;
        -- () = void (empty list), (nil) = one nil value. varargs: the '...'
        -- flag rides through — compatible() enforces parity on assignment.
        local params, rets = {}, {}
        for _, p in ipairs(node.params) do
            params[#params + 1] = from_ast(p, scope, any_ok)
        end
        for _, r in ipairs(node.rets) do
            rets[#rets + 1] = from_ast(r, scope, any_ok)
        end
        return { kind = "function", params = params, rets = rets,
                 varargs = node.varargs or false }
    end
    error("checker: cannot convert AST node '" .. tostring(node.type) .. "' to a type")
end

-- ===========================================================================
-- 3. COMPATIBILITY — can a value of type `src` be used where `dst` is expected?
--    same primitive -> yes | any -> yes (both directions)
--    union dst -> some member accepts src
--    union src -> every member is accepted
--    table -> structural on form/key/value
-- ===========================================================================

local compatible  -- forward: table case recurses

compatible = function(src, dst)
    if dst.kind == "primitive" and dst.name == "any" then return true end
    if src.kind == "primitive" and src.name == "any" then return true end

    if src.kind == "union" then
        for _, m in ipairs(src.members) do
            if not compatible(m, dst) then return false end
        end
        return true
    end
    if dst.kind == "union" then
        for _, m in ipairs(dst.members) do
            if compatible(src, m) then return true end
        end
        return false
    end
    if src.kind == "primitive" and src.name == "unknown" then
        return dst.name == "unknown" or dst.name == "any"   -- out only to itself or any
    end
    if dst.kind == "primitive" and dst.name == "unknown" then
        -- unknown is non-nullable: nullability is a trait, and nil is only
        -- welcome where it was invited (unknown?, unions, any, nil itself)
        if src.kind == "primitive" and src.name == "nil" then return false end
        return true                                          -- everything else flows in
    end
    if src.kind == "primitive" and dst.kind == "primitive" then
        return src.name == dst.name
    end

    if src.kind == "table" and dst.kind == "table" then
        if dst.form == "any" or src.form == "any" then return true end
        -- form is USAGE discipline (ipairs vs pairs), not runtime structure:
        -- array[number, V] and map[number, V] are the same tables. Keys decide.
        if not compatible(src.key, dst.key) then return false end
        return compatible(src.value, dst.value)
    end
    if src.kind == "record" or dst.kind == "record" then return src == dst end
    if src.kind == "class" and dst.kind == "class" then
        if dst.class_type == "interface" and src.class_type ~= "interface" then
            -- SPEC §9: bounded structural conformance — the source must cover
            -- every interface member (this is how 'implements' types flow)
            for fname, ftype in pairs(dst.fields) do
                local provided = find_member(src, "fields", fname)
                if not provided or not compatible(ftype, provided) then return false end
            end
            for mname, im in pairs(dst.methods) do
                local impl = find_member(src, "methods", mname)
                if not impl and im.is_default then
                    -- default methods satisfy themselves
                elseif not impl or #impl.params ~= #im.params then
                    return false
                elseif impl.ret and im.ret and not compatible(impl.ret, im.ret) then
                    return false
                end
            end
            return true
        end
        local c = src
        while c do
            if c.name == dst.name or (dst.qname and c.qname == dst.qname) then return true end
            c = c.base_class
        end
        return false
    end
    if src.kind == "function" and dst.kind == "function" then
        -- function subtyping: params CONTRAvariant (the implementation must
        -- accept whatever the contract's callers pass), rets COvariant (it
        -- must hand back what they expect). Arity: params exact; rets — the
        -- implementation may return MORE (Lua truncates), never fewer.
        -- stdlib entries carry singular ret; declarations carry rets lists.
        if (src.varargs or false) ~= (dst.varargs or false) then return false end
        local srets = src.rets or (src.ret and { src.ret } or {})
        local drets = dst.rets or (dst.ret and { dst.ret } or {})
        if #src.params ~= #dst.params then return false end
        for i = 1, #dst.params do
            if not compatible(dst.params[i], src.params[i]) then return false end
        end
        if #srets < #drets then return false end
        for i = 1, #drets do
            if not compatible(srets[i], drets[i]) then return false end
        end
        return true
    end
    return false
end


local check_stmt, infer_expr  -- mutually recursive
local check_stmt_raw          -- depth-capped body of check_stmt

local check_diagnostics = nil   -- set by check_diagnostics(): LSP feed mode

local LITERAL_TYPES = { String = T_STRING, Number = T_NUMBER, Boolean = T_BOOLEAN, Nil = T_NIL }
local function validate_annotations(node, fn_type, scope)
    if not node.annotations then return end
    for _, ann in ipairs(node.annotations) do
        local entry = ads.get(ann.name)
        if not entry then
            type_error("unknown annotation '@" .. ann.name .. "'", node)
        end
        if #ann.args > #entry.params then
            type_error("annotation '@" .. ann.name .. "' takes at most "
                .. #entry.params .. " payload(s)", node)
        end
        local message
        for i, arg in ipairs(ann.args) do
            local lt = LITERAL_TYPES[arg.type]
            -- registry types are parse_type_string ASTs: convert to the
            -- internal model before compatible/describe (they expect it)
            local pt = from_ast(entry.params[i].type, scope)
            if lt and not compatible(lt, pt) then
                type_error("payload '" .. entry.params[i].name .. "' of '@" .. ann.name
                    .. "': expected " .. describe(pt), node)
            end
            if arg.type == "String" and not message then message = arg.value end
        end
        -- diagnostic presets on functions ride the fn_type (use-site firing)
        if fn_type and (entry.kind == "warn" or entry.kind == "err" or entry.kind == "info") then
            fn_type.diagnostics = fn_type.diagnostics or {}
            table.insert(fn_type.diagnostics, { kind = entry.kind,
                message = message or ("@" .. ann.name .. " marks this function") })
        end
    end
end

checker_warn = function(msg, node)
    local where = ""
    if node and node.line then where = " (line " .. node.line .. ")" end
    if check_diagnostics then
        check_diagnostics[#check_diagnostics + 1] =
            { severity = "warning", message = msg .. where, line = node and node.line }
    end
    parse_warn(msg .. where)
end

checker_info = function(msg, node)
    local where = ""
    if node and node.line then where = " (line " .. node.line .. ")" end
    if check_diagnostics then
        check_diagnostics[#check_diagnostics + 1] =
            { severity = "info", message = msg .. where, line = node and node.line }
    end
    lint_info(msg .. where, "linter hint")     -- CLI: "Parse Info:" prefix, info severity
end

local check_diagnostics_handled = false

type_error = function(msg, node)
    local where = ""
    if node and node.line then where = " at line " .. node.line end
    if check_diagnostics then
        check_diagnostics[#check_diagnostics + 1] =
            { severity = "error", message = msg .. where, line = node and node.line }
        check_diagnostics_handled = true
    end
    error("type error" .. where .. ": " .. msg)
end

-- access-modifier enforcement. accessing = the class chain enclosing the
-- access site; declaring = the class owning the member.
--   local (private): declaring class (or a class nested inside it)
--   protected:       declaring class or any of its subclasses
--   none/global:     unrestricted
local function visibility_ok(accessing_chain, declaring, vis)
    if not vis or vis == "global" then return true end
    if not accessing_chain then return false end
    local in_declaring = false
    for _, c in ipairs(accessing_chain) do
        if c == declaring then in_declaring = true end
    end
    if vis == "local" then return in_declaring end
    if vis == "protected" then
        if in_declaring then return true end
        local c = accessing_chain[1]                 -- nearest enclosing class
        while c do
            if c == declaring then return true end
            c = c.base_class
        end
        return false
    end
    return true
end

local function check_fn_body(node, fn_type, parent_scope)
    fn_type.rets = {}
    for _, rt in ipairs(node.return_types or {}) do
        fn_type.rets[#fn_type.rets + 1] = from_ast(rt, parent_scope)
    end
    -- no declared returns = promises nothing = implicit nil (honest typing)
    fn_type.ret = fn_type.rets[1] or T_NIL
    local fn_scope = new_scope(parent_scope, false, fn_type.rets)
    for _, p in ipairs(node.parameters) do
        if p.type == "Param" then
            if not p.param_type then
                type_error("parameter '" .. p.name.name
                    .. "' has no type — parameters must be annotated"
                    .. " (use : unknown for dynamic values)", p)
            end
            local pt = p.param_type and from_ast(p.param_type, parent_scope) or T_ANY
            fn_type.params[#fn_type.params + 1] = pt
            declare(fn_scope, p.name.name, pt)
        else
            fn_type.varargs = true
            fn_scope.in_varargs = true
            checker_warn("varargs is the dynamic boundary — the tail is unknown and "
            .. "dynamic callers bypass all checks; prefer fixed typed parameters "
            .. "when the arity is known", node)
        end
    end
    if not node.body or fn_type.signature_only then
        return    -- signature: params collected above, nothing further to check
    end
    for _, s in ipairs(node.body.statements) do
        check_stmt(s, fn_scope)
    end
    -- noreturn stamp: the last statement always raises (directly or through
    -- another noreturn function) — callers treat this fn as a terminator
    local last = node.body.statements[#node.body.statements]
    if last and last.type == "FunctionCall" and last.func.type == "Identifier" then
        if last.func.name == "error" then
            fn_type.noreturn = true
        else
            local callee = lookup(fn_scope, last.func.name)
            if callee and callee.kind == "function" and callee.noreturn then
                fn_type.noreturn = true
            end
        end
    end
    if fn_type.rets[1] and not contains_nil(fn_type.rets[1])
        and not (fn_type.rets[1].kind == "primitive" and fn_type.rets[1].name == "any") then
        if not definitely_returns(node.body.statements, fn_scope) then
            type_error("declared return type requires all paths to return a value", node)
        end
    end
end

local function in_loop(scope)
    local s = scope
    while s do
        if s.in_loop then return true end
        s = s.parent
    end
    return false
end

-- ===========================================================================
-- 5. ERRORS — loud, line-anchored
-- ===========================================================================


-- ===========================================================================
-- 6. THE WALK
-- ===========================================================================


-- infer_expr(node, scope) -> T  — the type of an expression, or raise
infer_expr = function(node, scope, allow_type)
    local kind = node.type

    if kind == "Number" then return T_NUMBER end
    if kind == "String" then return T_STRING end
    if kind == "Boolean" then return T_BOOLEAN end
    if kind == "Nil" then return T_NIL end
    if kind == "VarArgs" then
        if not scope.in_varargs then
            type_error("'...' used outside a varargs function", node)
        end
        return T_UNKNOWN   -- varargs contents are unknowable: the quarantine
    end

    if kind == "Identifier" then
        local t = lookup(scope, node.name)
        if not t then
            type_error("undefined variable '" .. node.name .. "'", node)
        end
        check_unassigned(scope, node.name, node)
        if t.kind == "class" and t.class_type ~= "object" and not allow_type then
            local owner = lookup_owner(scope, node.name)
            if owner.type_bindings and owner.type_bindings[node.name] then
                type_error("cannot use type '" .. node.name .. "' as a value", node)
            end
        end
        return t
    end

    if kind == "BinaryOp" then
        -- type(x) == number  →  the Kotlin-is habit: comparisons are against
        -- a STRING, and a bare primitive name is not a value
        if node.operator == "==" or node.operator == "~=" then
            local call, bare, nil_side
            if node.left.type == "FunctionCall" and node.left.func.type == "Identifier"
                  and node.left.func.name == "type" then
                call = node.left
                if node.right.type == "Identifier" then bare = node.right.name end
                if node.right.type == "Nil" then nil_side = true end
            elseif node.right.type == "FunctionCall" and node.right.func.type == "Identifier"
                  and node.right.func.name == "type" then
                call = node.right
                if node.left.type == "Identifier" then bare = node.left.name end
                if node.left.type == "Nil" then nil_side = true end
            end
            if call and bare then
                local bound = lookup(scope, bare)
                local prims = { number = true, string = true, boolean = true,
                                table = true, ["nil"] = true }
                -- two ways to get this wrong: bare primitives are undefined
                -- (`number`), and stdlib namespaces are records (`string`,
                -- `table`). Comparing a type() result against either is
                -- always-false dead code.
                local is_unbound_primitive = (not bound) and prims[bare]
                local is_stdlib_namespace = bound and bound.kind == "record"
                if is_unbound_primitive or is_stdlib_namespace then
                    type_error("type comparisons use a string — write type("
                        .. call.arguments[1].name .. ") == \"" .. bare .. "\""
                        .. " (a bare '" .. bare .. "' is not a type value)", node)
                end
            end
            -- type(x) == nil is ALWAYS false: type() returns a string, and a
            -- string is never nil. The intent is almost certainly the value
            -- check `x == nil`.
            if call and nil_side then
                type_error("a type() result is never nil — this comparison is"
                    .. " always false; did you mean `" .. call.arguments[1].name
                    .. " == nil`?", node)
            end
        end
        local lt = infer_expr(node.left, scope)
        local rt = infer_expr(node.right, scope)
        local op = node.operator
        if op == "+" or op == "-" or op == "*" or op == "/" or op == "%" or op == "^" then
            if not compatible(lt, T_NUMBER) or not compatible(rt, T_NUMBER) then
                type_error("arithmetic '" .. op .. "' needs numbers, got "
                    .. describe(lt) .. " and " .. describe(rt), node)
            end
            return T_NUMBER
        end
        if op == ".." then
            if not compatible(lt, T_STRING) or not compatible(rt, T_STRING) then
                type_error("concat '..' needs strings", node)
            end
            return T_STRING
        end
        if op == "==" or op == "~=" or op == "<" or op == ">" or op == "<=" or op == ">=" then
            return T_BOOLEAN
        end
        if op == "and" or op == "or" then
            return union({ lt, rt })
        end
    end

    if kind == "UnaryOp" then
        local ot = infer_expr(node.operand, scope)
        if node.operator == "not" then return T_BOOLEAN end
        if node.operator == "-" then
            if not compatible(ot, T_NUMBER) then
                type_error("unary '-' needs a number", node)
            end
            return T_NUMBER
        end
        if node.operator == "#" then return T_NUMBER end
    end

    if kind == "TableConstruction" then
        -- positional-only -> array of the element union; named/computed keys -> map;
        -- mixed -> any. Element union makes container inits strict:
        -- { Circle(1), Square(1) } : table[number, Circle | Square]
        local has_named, has_positional = false, false
        local elems = {}
        for _, f in ipairs(node.fields) do
            if f.name then has_named = true else has_positional = true end
            local et = infer_expr(f.value, scope)
            if not has_named then elems[#elems + 1] = et end
        end
        if has_named and not has_positional then
            return { kind = "table", form = "map", key = T_STRING, value = T_ANY }
        elseif has_positional and not has_named then
            return { kind = "table", form = "array", key = T_NUMBER,
                     value = #elems > 0 and union(elems) or T_ANY }
        else
            return { kind = "table", form = "any", key = T_ANY, value = T_ANY }
        end
    end

    if kind == "TableIndex" then
        -- Qualified nested-class references on a TYPE receiver:
        --   Outer.Seal            -> the nested class type (ctor-able)
        --   Outer.Seal.v          -> a member resolved statically (flat-callable)
        -- The receiver is a TYPE (not a value), so only these are reachable.
        if node.via_dot and lvalue_key(node) then
            local root_name = lvalue_key(node):match("^[^.]+")   -- chains root at an identifier
            local owner = root_name and lookup_owner(scope, root_name)
            local bt = owner and owner.vars[root_name]
            if bt and bt.kind == "class"
                  and owner.type_bindings and owner.type_bindings[root_name] then
                -- the ROOT class itself may be private/protected: accessing
                -- Outer.Seal from outside Outer requires Outer-visible access
                local chain = class_chain(scope)
                if bt.visibility and bt.visibility ~= "global"
                      and not visibility_ok(chain, bt, bt.visibility) then
                    type_error("class '" .. bt.name .. "' is " .. bt.visibility
                        .. " — not accessible here", node)
                end
                local parts = {}
                for part in lvalue_key(node):gmatch("[^.]+") do
                    parts[#parts + 1] = part
                end
                local cur = bt
                for i = 2, #parts do
                    local nm = parts[i]
                    local nested = cur.nested and cur.nested[nm]
                    if nested and nested.visibility and nested.visibility ~= "global"
                          and not visibility_ok(chain, cur, nested.visibility) then
                        type_error("class '" .. nested.name .. "' is "
                            .. nested.visibility .. " — not accessible here", node)
                    end
                    if i == #parts and not nested then
                        -- final segment may be a MEMBER (nearest ancestor wins)
                        local c, mem = cur, nil
                        while c do
                            mem = c.methods[nm]
                            if mem then break end
                            c = c.base_class
                        end
                        if mem then
                            node.static_owner = cur.qname or cur.name
                            node.static_name = nm
                            return mem                  -- the member's fn_type
                        end
                        type_error("no nested class or method '" .. nm
                            .. "' in class '" .. cur.name .. "'", node)
                    elseif nested then
                        cur = nested
                    else
                        type_error("no nested class '" .. nm
                            .. "' in class '" .. cur.name .. "'", node)
                    end
                end
                return cur                              -- a plain nested-class reference
            end
        end
        -- flow-narrowed field reads (type(self.v) == "number" guards)
        if node.via_dot then
            local key = lvalue_key(node)
            if key then
                local shadow = lookup_field_narrow(scope, key)
                if shadow then return shadow end
            end
        end
        -- §3: reads of tables yield the value type WRAPPED NULLABLE
        local t = infer_expr(node.table, scope)
        if t and t.kind == "table" and node.via_dot then
            -- m.a implicitly keys with the STRING "a" — string must flow into K
            if not compatible(T_STRING, t.key) then
                type_error("dot access requires string keys (table keys are "
                    .. describe(t.key) .. ")", node)
            end
        end
        if not node.via_dot then
            infer_expr(node.index, scope)   -- t[k]: the index is a real expression
        end                                  -- t.k: the index is a literal key name
        if t.kind == "primitive" and t.name == "any" then
            return T_ANY       -- deprecated escape: any-index flows as any
        end
        if unknownish(t) then
            return t           -- dynamic quarantine (incl. unknown?): flows through
        end
        if t.kind == "record" then
            if node.via_dot then
                local member = t.fields[node.index.name]
                if not member then
                    type_error("no such member '" .. node.index.name .. "'", node)
                end
                return member
            end
            return T_ANY   -- record["expr"]: conservative, can't know the key
        end
        if t.kind == "class" then
            local c, field = t, nil
            while c do
                field = c.fields[node.index.name]
                if field then break end
                c = c.base_class
            end
            if not field then
                type_error("no such field '" .. node.index.name .. "' in class '"
                    .. t.name .. "'", node)
            end
            return field                                  -- §4.5 trust: inherited too
        end
        if t.kind == "table" then
            if contains_nil(t.value) then return t.value end
            return union({ t.value, T_NIL })
        end
        type_error("cannot index a non-table value", node)
    end

    if kind == "FunctionCall" then
        -- select is tuple-aware, not a plain function:
        --   select("#", ...) -> number | select(n, ...) -> (n-1) values
        if node.func.type == "Identifier" and node.func.name == "select" then
            local a1 = node.arguments[1]
            if a1 and a1.type == "String" and a1.value == "#" then
                for i = 2, #node.arguments do infer_expr(node.arguments[i], scope) end
                return T_NUMBER
            end
            for _, a in ipairs(node.arguments) do infer_expr(a, scope) end
            return T_UNKNOWN
        end
        -- .hds header resolution: require("x") with a matching header declares
        -- the module's type through the whole pipeline; without one, the
        -- stdlib unknown boundary applies (require returns unknown)
        if node.func.type == "Identifier" and node.func.name == "require"
            and #node.arguments == 1 and node.arguments[1].type == "String" then
            infer_expr(node.arguments[1], scope)
            local fields, hit = headers.resolve(node.arguments[1].value, options.header_dirs)
            if hit and hit.error then
                type_error("module header '" .. node.arguments[1].value .. ".hds': "
                    .. hit.error, node)
            end
            if hit and hit.incomplete and hit.incomplete > 0 and not options.allow_incomplete then
                type_error("module header '" .. node.arguments[1].value
                    .. ".hds' is marked INCOMPLETE (" .. hit.incomplete
                    .. " marker(s)) — fix or set allow_incomplete", node)
            end
            if fields then
                local hfields = {}
                for fname, sig in pairs(fields) do
                    local params = {}
                    for _, p in ipairs(sig.params) do params[#params + 1] = from_ast(p) end
                    hfields[fname] = { kind = "function", params = params,
                        ret = sig.ret and from_ast(sig.ret) or nil,
                        varargs = sig.varargs or false }
                end
                return record(hfields)
            end
            -- Teal convention: .hds outranks .lua; a plain .lua module next to
            -- the source infers member existence + arity (types stay unknown);
            -- .luac / nothing → the stdlib unknown boundary
            local ifields = headers.infer(node.arguments[1].value, options.header_dirs)
            if ifields then
                local hfields = {}
                for fname, sig in pairs(ifields) do
                    local params = {}
                    for _, p in ipairs(sig.params) do params[#params + 1] = from_ast(p) end
                    hfields[fname] = { kind = "function", params = params,
                        ret = sig.ret and from_ast(sig.ret) or nil,
                        varargs = sig.varargs or false }
                end
                return record(hfields)
            end
        end
        local ft = infer_expr(node.func, scope, true)
        if ft.kind ~= "function" then
            if unknownish(ft) then
                for _, a in ipairs(node.arguments) do infer_expr(a, scope) end
                return T_UNKNOWN                 -- dynamic callee: check args, quarantine result
            end
            if ft.kind == "primitive" and ft.name == "any" then
                for _, a in ipairs(node.arguments) do infer_expr(a, scope) end
                return T_ANY                     -- untyped callee: check args, trust result
            end
            if ft.kind == "class" then
                if ft.singleton or ft.abstract or ft.class_type == "interface" then
                    type_error(ft.name .. " cannot be instantiated", node)   -- per-kind rules
                end
                node.ctor_class = ft.qname or ft.name
                -- data: params required (parser enforced ≥1, checker enforces presence here)
                if #node.arguments ~= #ft.ctor_params then
                    type_error("expected " .. #ft.ctor_params .. " constructor arguments", node)
                end
                for i, cp in ipairs(ft.ctor_params) do
                    local at = infer_expr(node.arguments[i], scope)
                    if not at or not compatible(at, cp.ptype) then
                        type_error("constructor argument '" .. cp.name .. "' type mismatch", node)
                    end
                end
                return ft                                  -- the instance IS the class type
            end
            type_error("calling a non-function value (" .. describe(ft) .. ")", node)
        end
        if not ft.varargs then
            if #node.arguments > #ft.params then
                type_error("too many arguments: expected " .. #ft.params, node)
            end
            -- missing arguments pass nil: legal only for nullable/any params
            for i = #node.arguments + 1, #ft.params do
                local pt = ft.params[i]
                if not (pt.kind == "primitive" and pt.name == "any") and not contains_nil(pt) then
                    type_error("missing argument " .. i, node)
                end
            end
        end
        for i, a in ipairs(node.arguments) do
            if ft.params[i] and not compatible(infer_expr(a, scope), ft.params[i]) then
                type_error("argument " .. i .. " type mismatch", node)
            end
        end
        for _, d in ipairs(ft.diagnostics or {}) do
            if d.kind == "err" then type_error(d.message, node)
            elseif d.kind == "info" then lint_info(d.message, "linter hint")
            else checker_warn(d.message, node) end
        end
        return ft.ret or T_ANY
    end

    if kind == "MethodCall" then
        local obj_t = infer_expr(node.object, scope)
        local mt = obj_t
        local ns = nil
        if obj_t.kind == "record" then
            ns = obj_t                                    -- namespace object itself
        elseif obj_t.kind == "primitive" and obj_t.name == "string" then
            ns = lookup(scope, "string")                  -- string methods live in the string record
        end
        if ns and ns.kind == "record" then
            local member = ns.fields[node.method_name.name]
            if not member then
                type_error("no such member '" .. node.method_name.name .. "'", node)
            end
            if member.kind == "function" then
                if not member.varargs and #node.arguments + 1 > #member.params then
                    type_error("too many arguments", node)
                end
                for i, a in ipairs(node.arguments) do
                    local ptype = member.params[i + 1]   -- param 1 = the receiver
                    if ptype and not compatible(infer_expr(a, scope), ptype) then
                        type_error("argument " .. i .. " type mismatch", node)
                    end
                end
                return member.ret or T_ANY
            end
            return member.ret or T_ANY                   -- non-function member value
        end
        if mt.kind == "table" then
            mt = mt.value                        -- method = the value stored under the key
        end
        if unknownish(obj_t) then
            for _, a in ipairs(node.arguments) do infer_expr(a, scope) end
            return obj_t                         -- dynamic receiver: check args, quarantine result
        end
        if obj_t.kind == "class" then
            local c, m, declaring = obj_t, nil, nil
            while c do                                  -- walk the extends chain
                m = c.methods[node.method_name.name]
                if m then declaring = c break end
                c = c.base_class
            end
            if not m and obj_t.implements then
                -- interface v2 defaults: the method may live on an interface
                for _, iface in ipairs(obj_t.implements) do
                    m = iface.methods[node.method_name.name]
                    if m then declaring = iface break end
                end
            end
            if not m then
                type_error("no such method '" .. node.method_name.name
                    .. "' in class '" .. obj_t.name .. "'", node)
            end
            -- access-modifier enforcement
            if declaring and m.visibility and m.visibility ~= "global" then
                local chain = class_chain(scope)
                if not visibility_ok(chain, declaring, m.visibility) then
                    type_error("member '" .. node.method_name.name .. "' of class '"
                        .. declaring.name .. "' is " .. m.visibility
                        .. " — not accessible here", node)
                end
            end
            -- annotation diagnostics: fire per the method's declared preset
            -- (attached at member validation: validate_annotations → fn_type.diagnostic)
            for _, d in ipairs(m.diagnostics or {}) do
                if d.kind == "err" then
                    type_error(d.message, node)
                elseif d.kind == "info" then
                    lint_info(d.message, "linter hint")
                else
                    checker_warn(d.message, node)
                end
            end
            -- devirtualization stamp: the nearest CLASS providing the method
            -- (interfaces are contracts; the emitter needs a concrete owner).
            -- §8 soundness: only safe when the method is MONOMORPHIC — if any
            -- other class declares the same name, a base-typed receiver could
            -- hold an override, and static dispatch would run the wrong body.
            local owner = obj_t
            local w = obj_t
            while w do
                if w.class_type ~= "interface" and w.methods[node.method_name.name] then
                    owner = w
                    break
                end
                w = w.base_class
            end
            if owner == obj_t and not obj_t.methods[node.method_name.name] then
                -- no class in the chain provides it: an interface default does
                for _, iface in ipairs(obj_t.implements or {}) do
                    if iface.methods[node.method_name.name] then
                        owner = iface
                        break
                    end
                end
            end
            local declarers = 0
            for _, k in pairs(class_registry) do
                if k.class_type ~= "interface" and k.methods[node.method_name.name] then
                    declarers = declarers + 1
                end
            end
            if (declarers <= 1 or obj_t.is_final) and obj_t.class_type ~= "interface" then
                node.devirt_owner = owner.qname or owner.name
            end
            if m.kind == "function" then
                if not m.varargs and #node.arguments + 1 > #m.params then
                    type_error("too many arguments", node)
                end
                for i, a in ipairs(node.arguments) do
                    local ptype = m.params[i + 1]       -- +1: self occupies param 1
                    if ptype and not compatible(infer_expr(a, scope), ptype) then
                        type_error("argument " .. i .. " type mismatch", node)
                    end
                end
                return m.ret or T_ANY
            end
            return T_ANY
        end
        if obj_t.kind == "union" then
            -- union receiver: polymorphic dispatch. EVERY member must resolve the
            -- method (structural); nil members make the call possibly-nil (§3).
            local common = nil
            for _, mem in ipairs(obj_t.members) do
                if mem.kind == "primitive" and mem.name == "nil" then
                    type_error("possibly-nil receiver — guard with 'if x ~= nil'", node)
                end
                local c, m = mem, nil
                while c and c.kind == "class" do
                    m = c.methods[node.method_name.name]
                    if m then break end
                    c = c.base_class
                end
                if mem.kind ~= "class" or not m then
                    type_error("no such method '" .. node.method_name.name
                        .. "' on a union member", node)
                end
                if m.kind ~= "function" then
                    type_error("method '" .. node.method_name.name .. "' is not a function", node)
                end
                if not m.varargs and #node.arguments + 1 > #m.params then
                    type_error("too many arguments", node)
                end
                for i, a in ipairs(node.arguments) do
                    local ptype = m.params[i + 1]
                    if ptype and not compatible(infer_expr(a, scope), ptype) then
                        type_error("argument " .. i .. " type mismatch", node)
                    end
                end
                local r = m.ret or T_ANY
                if common and not (compatible(r, common) or compatible(common, r)) then
                    type_error("union members disagree on '"
                        .. node.method_name.name .. "' return type", node)
                end
                common = common or r
            end
            return common or T_ANY
        end
        if mt.kind ~= "function" then
            if unknownish(mt) then
                for _, a in ipairs(node.arguments) do infer_expr(a, scope) end
                return T_UNKNOWN   -- dynamic container: method access flows through
            end
            if mt.kind == "primitive" and mt.name == "any" then
                for _, a in ipairs(node.arguments) do infer_expr(a, scope) end
                return T_ANY
            end
            type_error("method '" .. node.method_name.name .. "' is not a function", node)
        end
        if not mt.varargs and #node.arguments + 1 > #mt.params then
            type_error("too many arguments: expected " .. (#mt.params - 1) ..
                       ", got " .. #node.arguments, node)
        end
        for i, a in ipairs(node.arguments) do
            local ptype = mt.params[i + 1]       -- +1 skips implicit self (param 1)
            if ptype and not compatible(infer_expr(a, scope), ptype) then
                type_error("argument " .. i .. " type mismatch", node)
            end
        end
        local fn_type = { kind = "function", params = {}, rets = {},
                          ret = node.return_types and from_ast(node.return_types[1], scope) or T_ANY,
                          varargs = false }
        for _, rt in ipairs(node.return_types or {}) do
            fn_type.rets[#fn_type.rets + 1] = from_ast(rt, scope)
        end
        fn_type.ret = fn_type.rets[1] or T_NIL
    end

    if kind == "FunctionDeclaration" then
        local fn_type = { kind = "function", params = {}, rets = {}, varargs = false }
        validate_annotations(node, fn_type, scope)
        check_fn_body(node, fn_type, scope)
        return fn_type                                          -- the type IS the result
    end

    if kind == "ClassDeclaration" then
        local fn_type = {kind = "class"}
    end

    if kind == "Paren" then
        return infer_expr(node.expr, scope)     -- typing passes through
    end

    if kind == "NotNullAssertion" then
        local t = infer_expr(node.operand, scope)
        if not (t.kind == "union" and has_nil_member(t)) then
            type_error("assertion on a non-nullable value", node)   -- fail-fast
        end
        return strip_nil(t)
    end

    if kind == "Elvis" then
        local lt = infer_expr(node.left, scope)
        local rt = infer_expr(node.right, scope)
        local lnn = strip_nil(lt)
        if lnn == lt then type_error("elvis on a non-nullable left", node) end
        return union({ lnn, rt })        -- union() dedupes; `x ?: 0` (number? ?: number) collapses to number
    end

    if kind == "SafeAccess" then
        -- p?.member — receiver may be nil (that is the point). Resolve the
        -- member lookup per access form, then wrap the result nullable.
        local acc = node.access
        local recv = (acc.type == "TableIndex") and acc.table or acc.object
        local obj_t = infer_expr(recv, scope)
        local function args_ok(m)
            if not m.varargs and #acc.arguments + 1 > #m.params then
                type_error("too many arguments", node)
            end
            for i, a in ipairs(acc.arguments) do
                local ptype = m.params[i + 1]       -- +1: receiver
                if ptype and not compatible(infer_expr(a, scope), ptype) then
                    type_error("argument " .. i .. " type mismatch", node)
                end
            end
        end
        if acc.type == "TableIndex" then
            if obj_t.kind == "primitive" and (obj_t.name == "nil") then
                return T_NIL                        -- p is definitely nil
            end
            if obj_t.kind == "union" then
                -- every non-nil member must resolve the field; nil folds in
                local results = {}
                for _, mem in ipairs(obj_t.members) do
                    if not (mem.kind == "primitive" and mem.name == "nil") then
                        if mem.kind == "class" then
                            local f = mem.fields[acc.index.name]
                            if not f then
                                type_error("no such field '" .. acc.index.name
                                    .. "' in class '" .. mem.name .. "'", node)
                            end
                            results[#results + 1] = f
                        elseif mem.kind == "record" then
                            local f = mem.fields[acc.index.name]
                            if not f then type_error("no such member '" .. acc.index.name .. "'", node) end
                            results[#results + 1] = f
                        elseif mem.kind == "table" then
                            results[#results + 1] = mem.value
                        else
                            type_error("cannot safe-access into " .. describe(mem), node)
                        end
                    end
                end
                results[#results + 1] = T_NIL
                return union(results)
            end
            if obj_t.kind == "class" then
                local f = obj_t.fields[acc.index.name]
                if not f then
                    type_error("no such field '" .. acc.index.name
                        .. "' in class '" .. obj_t.name .. "'", node)
                end
                return union({ f, T_NIL })
            end
            if obj_t.kind == "record" then
                local f = obj_t.fields[acc.index.name]
                if not f then type_error("no such member '" .. acc.index.name .. "'", node) end
                return union({ f, T_NIL })
            end
            if obj_t.kind == "table" then
                if not compatible(T_STRING, obj_t.key) then
                    type_error("dot access requires string keys (table keys are "
                        .. describe(obj_t.key) .. ")", node)
                end
                infer_expr(acc.index, scope)
                return union({ obj_t.value, T_NIL })
            end
            if obj_t.kind == "primitive" and (obj_t.name == "any" or obj_t.name == "unknown") then
                infer_expr(acc.index, scope)
                return T_ANY
            end
            type_error("cannot safe-access into " .. describe(obj_t), node)
        elseif acc.type == "MethodCall" then
            if obj_t.kind == "class" then
                local c, m = obj_t, nil
                while c do
                    m = c.methods[acc.method_name.name]
                    if m then break end
                    c = c.base_class
                end
                if not m then
                    type_error("no such method '" .. acc.method_name.name
                        .. "' in class '" .. obj_t.name .. "'", node)
                end
                if m.kind ~= "function" then return union({ T_ANY, T_NIL }) end
                args_ok(m)
                return union({ m.ret or T_ANY, T_NIL })
            end
            if obj_t.kind == "union" then
                -- every non-nil member must resolve; nil members fold into the result
                local common = nil
                for _, mem in ipairs(obj_t.members) do
                    if mem.kind == "primitive" and mem.name == "string" then
                        local ns = lookup(scope, "string")
                        local member = ns and ns.kind == "record" and ns.fields[acc.method_name.name]
                        if not member then
                            type_error("no such member '" .. acc.method_name.name
                                .. "' on string", node)
                        end
                        if member.kind == "function" then args_ok(member) end
                        local r = member.ret or T_ANY
                        if common and not (compatible(r, common) or compatible(common, r)) then
                            type_error("union members disagree on '"
                                .. acc.method_name.name .. "' return type", node)
                        end
                        common = common or r
                    elseif not (mem.kind == "primitive" and mem.name == "nil") then
                        local c, m = mem, nil
                        while c and c.kind == "class" do
                            m = c.methods[acc.method_name.name]
                            if m then break end
                            c = c.base_class
                        end
                        if mem.kind ~= "class" or not m then
                            type_error("no such method '" .. acc.method_name.name
                                .. "' on a union member", node)
                        end
                        if m.kind ~= "function" then
                            type_error("method '" .. acc.method_name.name .. "' is not a function", node)
                        end
                        args_ok(m)
                        local r = m.ret or T_ANY
                        if common and not (compatible(r, common) or compatible(common, r)) then
                            type_error("union members disagree on '"
                                .. acc.method_name.name .. "' return type", node)
                        end
                        common = common or r
                    end
                end
                return union({ common or T_ANY, T_NIL })
            end
            if obj_t.kind == "primitive" and obj_t.name == "string" then
                local ns = lookup(scope, "string")
                local member = ns and ns.kind == "record" and ns.fields[acc.method_name.name]
                if not member then type_error("no such member '" .. acc.method_name.name .. "'", node) end
                if member.kind == "function" then args_ok(member) end
                return union({ member.ret or T_ANY, T_NIL })
            end
            if obj_t.kind == "primitive" and (obj_t.name == "any" or obj_t.name == "unknown") then
                for _, a in ipairs(acc.arguments) do infer_expr(a, scope) end
                return T_ANY
            end
            if obj_t.kind == "primitive" and obj_t.name == "nil" then
                return T_NIL
            end
            type_error("cannot safe-call on " .. describe(obj_t), node)
        else
            type_error("checker: unsupported safe access form '" .. acc.type .. "'", node)
        end
    end

    if kind == "SuperCall" then
        local ct = current_class(scope)
        if not ct then type_error("'super' used outside of a class", node) end
        local base = ct.base_class
        if not base then
            type_error("class '" .. ct.name .. "' has no superclass", node)
        end
        local m = nil
        local c = base
        local declaring = nil
        while c do                                       -- nearest ancestor wins
            m = c.methods[node.method_name.name]
            if m then declaring = c break end
            c = c.base_class
        end
        if not m then
            type_error("no method '" .. node.method_name.name .. "' to call via super", node)
        end
        if declaring and m.visibility == "local" then
            local chain = class_chain(scope)
            if not visibility_ok(chain, declaring, "local") then
                type_error("member '" .. node.method_name.name .. "' of class '"
                    .. declaring.name .. "' is local (private) — not accessible"
                    .. " via super from '" .. current_class(scope).name .. "'", node)
            end
        end
        -- self is EXPLICIT in super calls: args map params[1..], no +1 skip
        if not m.varargs and #node.arguments ~= #m.params then
            type_error("super." .. node.method_name.name .. " expects " ..
                #m.params .. " arguments, got " .. #node.arguments, node)
        end
        for i, a in ipairs(node.arguments) do
            if m.params[i] and not compatible(infer_expr(a, scope), m.params[i]) then
                type_error("argument " .. i .. " type mismatch", node)
            end
        end
        return m.ret or T_ANY
    end
    type_error("checker: cannot infer expression type '" .. kind .. "'", node)
end

local function call_rets(node, scope)
    -- only CALLS spread: a local function declaration value must NOT be
    -- inferred here (it would check the body before the name is declared,
    -- breaking self-recursion — the LocalDeclaration branch handles it)
    if node.type ~= "FunctionCall" and node.type ~= "Paren" and node.type ~= "MethodCall" then
        return nil
    end
    infer_expr(node, scope)                       -- full call check: arity + args
    if node.type == "Paren" then node = node.expr end   -- (f()) truncates to one ret
    -- select(n, a1..ak) spreads a(n+1)..ak — the ACTUAL argument types —
    -- into the assignment targets. A varargs tail types as unknown:
    -- the arity is unknowable → zero known rets, honestly conservative.
    if node.type == "FunctionCall" and node.func.type == "Identifier"
          and node.func.name == "select"
          and node.arguments[1] and node.arguments[1].type == "Number" then
        local rets = {}
        local n = math.floor(node.arguments[1].value)
        for i = n + 1, #node.arguments do
            rets[#rets + 1] = infer_expr(node.arguments[i], scope)
        end
        return rets
    end
    if node.type == "FunctionCall" and node.func.type == "Identifier"
          and (node.func.name == "pcall" or node.func.name == "xpcall") then
        return { T_BOOLEAN, T_UNKNOWN }
    end
    if node.type == "FunctionCall" then
        local ft = infer_expr(node.func, scope, true)   -- callee's function type → rets
        if ft.kind == "function" and ft.rets and #ft.rets > 0 then
            return ft.rets
        end
    end
    return nil
end

-- check_stmt(node, scope) — statements produce nothing; they constrain
local check_depth = 0

check_stmt = function(node, scope)
    check_depth = check_depth + 1
    if check_depth > 1500 then
        check_depth = check_depth - 1
        type_error("nesting too deep (limit 1500)", node)
    end
    check_stmt_raw(node, scope)
    check_depth = check_depth - 1
end

check_stmt_raw = function(node, scope)
    local kind = node.type


     if kind == "LocalDeclaration" or kind == "GlobalDeclaration" then
        if kind == "GlobalDeclaration" and scope.parent then
            type_error("global declarations belong at file scope", node)
        end
        if kind == "GlobalDeclaration" then
            -- redeclaration: globals are file-scoped single bindings, not
            -- last-wins overwrites (mirrors the duplicate-class rule)
            for _, name_node in ipairs(node.names) do
                if lookup_owner(scope, name_node.name) == scope then
                    type_error("global '" .. name_node.name
                        .. "' is already declared in this file", name_node)
                end
            end
        end
        -- shadow guard: a top-level local re-declaring an exported global's
        -- name would silently swap the export surface's binding (the return
        -- table resolves to the shadow) — reject it loudly
        if kind == "LocalDeclaration" and scope.parent == nil and options.exported then
            for _, name_node in ipairs(node.names) do
                if options.exported[name_node.name] then
                    type_error("cannot shadow global export '" .. name_node.name
                        .. "' with a local declaration", name_node)
                end
            end
        end
        local declared = node.declaration_type and from_ast(node.declaration_type, scope) or nil
        local spread = #node.values == 1 and call_rets(node.values[1], scope)
        if spread then
            for i, name_node in ipairs(node.names) do
                local t = spread[i]
                if declared then
                    if t and not compatible(t, declared) then
                        type_error("cannot initialize '" .. name_node.name .. "'", node)
                    elseif not t and not contains_nil(declared) then
                        -- missing spread values are nil; the declaration must accept nil
                        type_error("cannot initialize '" .. name_node.name
                            .. "' — value " .. i .. " is missing (nil)", node)
                    end
                end
                declare(scope, name_node.name, t or T_NIL)   -- missing rets = nil, honestly typed
            end
            return
        end
        -- aligned check: name[i] vs values[i] (extra values ignored, Lua semantics)
        for i, name_node in ipairs(node.names) do
            local value_node = node.values[i]
            local inferred = nil
            -- local-function self-recursion: `local function f() ... f() ... end`
            -- must see its own name while the body checks — declare the shell
            -- first, check the body against it, then use the completed type
            -- (the FunctionDeclaration statement form already does this; the
            -- sugar desugars to a LocalDeclaration, so it gets the same order)
            if value_node and value_node.type == "FunctionDeclaration" and #node.names == 1 then
                local fn_type = { kind = "function", params = {}, rets = {}, varargs = false }
                declare(scope, name_node.name, fn_type)
                validate_annotations(node, fn_type, scope)
                check_fn_body(value_node, fn_type, scope)
                inferred = fn_type
            elseif value_node then
                inferred = infer_expr(value_node, scope)
            end
            if declared then
                -- split unions: number | string with 2 names -> per-name check
                -- (v1: single declared type applies to every name)
                if inferred and not compatible(inferred, declared) then
                    type_error("cannot initialize '" .. name_node.name
                        .. "': expected a compatible type", node)
                end
                declare(scope, name_node.name, declared)
                -- DFA (§6.1's rule applied to locals): a non-nullable
                -- declaration without an initializer is legal but flagged —
                -- reads before a straight-line assignment error at the read
                -- site, where the proof actually lives
                if not value_node and not contains_nil(declared) then
                    mark_unassigned(scope, name_node.name)
                end
            else
                -- no annotation: infer from the value. NO initializer and NO
                -- annotation = no known shape — the type MUST be known.
                if not value_node then
                    type_error("declaration '" .. name_node.name
                        .. "' needs a type or an initializer", node)
                end
                -- an EMPTY table literal has nothing to infer from either
                if value_node and value_node.type == "TableConstruction"
                    and #(value_node.fields or {}) == 0 then
                    type_error("empty table literal has no inferable type — annotate it"
                        .. " (e.g. : table[string, unknown])", node)
                end
                declare(scope, name_node.name, inferred or T_UNKNOWN)
            end
        end
        return
    end

    if kind == "Assignment" then
        -- Name : Type = value — an annotated declaration: declares the name
        -- (into the current scope) with the annotated type, or checks against
        -- an existing declaration. Globals declare themselves here: this is
        -- the only way a global comes into existence.
        if node.value_type then
            local dt = from_ast(node.value_type, scope)
            for i, target in ipairs(node.variables) do
                if target.type ~= "Identifier" then
                    type_error("cannot declare a non-identifier", target)
                end
                local existing = lookup(scope, target.name)
                local vt = node.values[i] and infer_expr(node.values[i], scope)
                if vt and not compatible(vt, dt) then
                    type_error("cannot initialize '" .. target.name
                        .. "': expected " .. describe(dt) .. ", got "
                        .. describe(vt), node)
                end
                if existing then
                    if not compatible(dt, existing) then
                        type_error("re-declaring '" .. target.name
                            .. "' with an incompatible type", node)
                    end
                    clear_unassigned(scope, target.name)   -- x : T = v discharges the flag
                else
                    declare(scope, target.name, dt)
                end
            end
            return
        end
        if #node.values == 1 then
            local spread = call_rets(node.values[1], scope)
            if spread then
                for i, target in ipairs(node.variables) do
                    local t = spread[i]
                    if not t then
                        type_error("missing value for assignment target " .. i, node)
                    elseif target.type == "Identifier" then
                        local declared = lookup(scope, target.name)
                        if declared and not compatible(t, declared) then
                            type_error("cannot assign: types do not match", node)
                        end
                        clear_unassigned(scope, target.name)
                    elseif target.type == "TableIndex" then
                        local tt = infer_expr(target.table, scope)
                        if tt and tt.kind == "table" then
                            if target.via_dot then
                                if not compatible(T_STRING, tt.key) then
                                    type_error("dot access requires string keys (table keys are "
                                        .. describe(tt.key) .. ")", node)
                                end
                            else
                                local kt = infer_expr(target.index, scope)
                                if kt and not compatible(kt, tt.key) then
                                    type_error("key type mismatch — table keys are "
                                        .. (tt.key and (tt.key.kind == "primitive" and tt.key.name or "table") or "?"), node)
                                end
                            end
                            if not compatible(t, tt.value) then
                                type_error("cannot store this value in the table", node)
                            end
                        end
                    end
                end
                return
            end
        end
        for i, target in ipairs(node.variables) do
            local t = lookup(scope, target.name or "")
            if target.type == "TableIndex" then
                -- t[k] = v — check value against the table's value type
                local tt = infer_expr(target.table, scope)
                local vt = node.values[i] and infer_expr(node.values[i], scope)
                if tt.kind == "union" then
                    type_error("cannot index a possibly nil value", node)
                end
                if tt.kind == "class" then
                    -- §4 rule 3 write-half: only declared fields, only compatible values
                    local field = tt.fields[target.index.name]
                    if not field then
                        type_error("no such field '" .. target.index.name
                            .. "' in class '" .. tt.name .. "'", node)
                    end
                    if vt and not compatible(vt, field) then
                        type_error("cannot assign: field type mismatch in class '"
                            .. tt.name .. "'", node)
                    end
                elseif tt and tt.kind == "table" and vt then
                    -- keys are checked too: the write must respect K and V
                    if target.via_dot then
                        -- m.a implicitly keys with the STRING "a"
                        if not compatible(T_STRING, tt.key) then
                            type_error("dot access requires string keys (table keys are "
                                .. describe(tt.key) .. ")", node)
                        end
                    else
                        local kt = infer_expr(target.index, scope)
                        if kt and not compatible(kt, tt.key) then
                            type_error("key type mismatch — table keys are "
                                .. (tt.key and (tt.key.kind == "primitive" and tt.key.name or "table") or "?"), node)
                        end
                    end
                    if not compatible(vt, tt.value) then
                        type_error("cannot store this value in the table", node)
                    end
                end
            elseif target.type == "Identifier" then
                if not t then
                    type_error("assignment to undefined variable '" .. target.name .. "'", node)
                end
                local vt = node.values[i] and infer_expr(node.values[i], scope)
                if vt and not compatible(vt, t) then
                    type_error("cannot assign: types do not match", node)
                end
                clear_unassigned(scope, target.name)
            else
                type_error("cannot assign to this expression", node)
            end
        end
        return
    end

    if kind == "WhileLoop" or kind == "RepeatLoop" then
        if kind ~= "RepeatLoop" then
            infer_expr(node.condition, scope)
        end
        local body_scope = new_scope(scope, kind ~= "IfStatement")  -- loop bodies carry the flag
        for _, s in ipairs(node.thenBlock and node.thenBlock.statements or node.body and node.body.statements or {}) do
            check_stmt(s, body_scope)
        end
        return
    end

    if kind == "IfStatement" then
        infer_expr(node.condition, scope)
        -- flow narrowing: derive per-branch refinements from the condition.
        --   x ~= nil / x == nil   -> nil-strip (either branch)
        --   type(x) == "lit"      -> union member pick (either branch)
        -- Assignments to the name inside a branch cancel that branch's shadow.
        local cond = node.condition
        local function assigns_key(block, key)
            local function walk(node)
                if type(node) ~= "table" then return false end
                if node.type then
                    if node.type == "Assignment" and node.variables then
                        for _, tgt in ipairs(node.variables) do
                            if lvalue_key(tgt) == key then
                                return true
                            end
                        end
                    end
                    for k, v in pairs(node) do
                        if k ~= "type" and type(v) == "table" and walk(v) then
                            return true
                        end
                    end
                else
                    for _, v in ipairs(node) do
                        if walk(v) then return true end
                    end
                end
                return false
            end
            return walk(block)
        end

        -- flow narrowing over a CONJUNCTION: each `and`-linked check narrows
        -- independently in the then-block. else-branch shadows apply only for
        -- a single condition — the negation of an `and` chain leaves every
        -- variable ambiguous. Assignments inside a branch cancel their shadow.
        local conjuncts = {}
        local function split_and(c)
            if c.type == "BinaryOp" and c.operator == "and" then
                split_and(c.left)
                split_and(c.right)
            else
                conjuncts[#conjuncts + 1] = c
            end
        end
        split_and(cond)

        local proof = {
            ["string"]  = prim("string"),
            ["number"]  = prim("number"),
            ["boolean"] = prim("boolean"),
            ["nil"]     = T_NIL,
            ["table"]   = { kind = "table", form = "map",
                            key = prim("unknown"), value = prim("unknown") },
        }

        local narrows = {}   -- { key, is_var, then_t, else_t } per conjunct
        for _, part in ipairs(conjuncts) do
            local narrow_key, narrow_is_var, then_t, else_t

            if part.type == "BinaryOp" and (part.operator == "~=" or part.operator == "==") then
                local lv = nil
                if part.left.type == "Identifier" or part.left.type == "TableIndex" then
                    lv = part.left
                elseif part.right.type == "Identifier" or part.right.type == "TableIndex" then
                    lv = part.right
                end
                if lv and (part.right.type == "Nil" or part.left.type == "Nil") then
                    local key = lvalue_key(lv)
                    if key then
                        local t = infer_expr(lv, scope)
                        local notnil = strip_nil(t)
                        narrow_key, narrow_is_var = key, lv.type == "Identifier"
                        if part.operator == "~=" then
                            then_t, else_t = notnil, T_NIL        -- else: x IS nil
                        else
                            then_t, else_t = T_NIL, notnil        -- then: x IS nil
                        end
                    end
                end
            end

            if not narrow_key and part.type == "BinaryOp"
                  and (part.operator == "==" or part.operator == "~=") then
                local call, lit
                if part.left.type == "FunctionCall" and part.left.func.type == "Identifier"
                      and part.left.func.name == "type" and #part.left.arguments == 1
                      and part.right.type == "String" then
                    call, lit = part.left, part.right.value
                elseif part.right.type == "FunctionCall" and part.right.func.type == "Identifier"
                      and part.right.func.name == "type" and #part.right.arguments == 1
                      and part.left.type == "String" then
                    call, lit = part.right, part.left.value
                end
                if call then
                    local lv = call.arguments[1]
                    local key = lvalue_key(lv)
                    if key then
                        local t = infer_expr(lv, scope)
                        -- the Kotlin-Any proof step for unknown values:
                        -- table -> table[unknown, unknown] (recursive-dynamic),
                        -- primitives -> themselves. The complement of unknown
                        -- is unknown: unknown-proofs carry no else shadow.
                        if t and t.kind == "union" then
                            local yes, no, has_unknown = {}, {}, false
                            for _, mem in ipairs(t.members) do
                                if mem.kind == "primitive" and mem.name == lit then
                                    yes[#yes + 1] = mem
                                elseif mem.kind == "primitive" and mem.name == "unknown" then
                                    has_unknown = true
                                else
                                    no[#no + 1] = mem
                                end
                            end
                            if #yes > 0 then
                                narrow_key, narrow_is_var = key, lv.type == "Identifier"
                                then_t = (#yes == 1) and yes[1] or union(yes)
                                else_t = (#no == 1) and no[1] or ((#no > 1) and union(no) or T_NIL)
                            elseif has_unknown and proof[lit] then
                                narrow_key, narrow_is_var = key, lv.type == "Identifier"
                                then_t = proof[lit]
                            end
                        elseif t and t.kind == "primitive" and t.name == "unknown" then
                            if proof[lit] then
                                narrow_key, narrow_is_var = key, lv.type == "Identifier"
                                then_t = proof[lit]
                            end
                        end
                    end
                end
            end

            if narrow_key then
                narrows[#narrows + 1] = {
                    key = narrow_key, is_var = narrow_is_var,
                    then_t = then_t, else_t = else_t,
                }
            end
        end

        local function apply_shadow(target_scope, nr)
            if nr.is_var then
                local t0 = lookup(target_scope, nr.key)
                if t0 ~= nr.then_t then declare(target_scope, nr.key, nr.then_t) end
            else
                target_scope.field_narrows = target_scope.field_narrows or {}
                target_scope.field_narrows[nr.key] = nr.then_t
            end
        end

        local then_scope = new_scope(scope)
        for _, nr in ipairs(narrows) do
            if not assigns_key(node.thenBlock, nr.key) then
                apply_shadow(then_scope, nr)
            end
        end
        for _, s in ipairs(node.thenBlock.statements) do
            check_stmt(s, then_scope)
        end
        if node.elseBlock then
            if node.elseBlock.type == "Block" then
                local else_scope = new_scope(scope)
                if #narrows == 1 then
                    local nr = narrows[1]
                    local else_only = { key = nr.key, is_var = nr.is_var, then_t = nr.else_t }
                    if not assigns_key(node.elseBlock, nr.key) then
                        apply_shadow(else_scope, else_only)
                    end
                end
                for _, s in ipairs(node.elseBlock.statements) do
                    check_stmt(s, else_scope)
                end
            else
                check_stmt(node.elseBlock, scope)
            end
        end

        -- early-return narrowing: a TERMINAL then-branch (return/error) means
        -- the code after the if runs only in the else-case — apply the else
        -- shadows to the enclosing scope (Kotlin's `if (x == null) return`
        -- leaves x non-null below). Sound: reaching the continuation proves
        -- the condition was false. Assignments in the branch cancel shadows.
        if not node.elseBlock and #narrows > 0
              and node.thenBlock.type == "Block"
              and definitely_returns(node.thenBlock.statements, scope) then
            for _, nr in ipairs(narrows) do
                if not assigns_key(node.thenBlock, nr.key) and nr.else_t then
                    if nr.is_var then
                        local t0 = lookup(scope, nr.key)
                        if t0 ~= nr.else_t then
                            declare(scope, nr.key, nr.else_t)
                        end
                    else
                        scope.field_narrows = scope.field_narrows or {}
                        scope.field_narrows[nr.key] = nr.else_t
                    end
                end
            end
        end
        return
    end

    if kind == "ForLoop" then
        local body_scope = new_scope(scope, true)
        declare(body_scope, node.variable.name, T_NUMBER)   -- the loop var is a number
        for _, s in ipairs(node.body.statements) do
            check_stmt(s, body_scope)
        end
        return
    end

    if kind == "ForInLoop" then
        -- generic/unknown iterators quarantine their variables: unknown,
        -- provable through type() — never any (the last implicit-any)
        local kt, vt = T_UNKNOWN, T_UNKNOWN
        local first = node.iterators[1]
        if first and first.type == "FunctionCall" and first.func.type == "Identifier"
           and (first.func.name == "ipairs" or first.func.name == "pairs") then
            local tt = first.arguments[1] and infer_expr(first.arguments[1], scope)
            if tt and tt.kind == "table" then
                if first.func.name == "ipairs" then
                    kt, vt = T_NUMBER, tt.value
                    if tt.form == "map" then
                        type_error("ipairs requires an array table", first)
                    end
                else
                    kt, vt = tt.key, tt.value
                end
            end
        else
            for _, it in ipairs(node.iterators) do infer_expr(it, scope) end
        end
        local body_scope = new_scope(scope, true)
        local var_types = { kt, vt }
        for i, v in ipairs(node.variables) do
            declare(body_scope, v.name, var_types[i] or T_NIL)   -- 3rd+ vars are always nil
        end
        for _, s in ipairs(node.body.statements) do
            check_stmt(s, body_scope)
        end
        return
    end
    if kind == "Block" then
        local body_scope = new_scope(scope)
        for _, s in ipairs(node.statements) do
            check_stmt(s, body_scope)
        end
        return
    end

    if kind == "ReturnStatement" then
        local rets = current_rets(scope)
        -- a function that promises nothing cannot return anything
        if rets and #rets == 0 and #node.values > 0 then
            type_error("this function declares no return types — it cannot return values;"
                .. " add return types or return nothing", node)
        end
        -- chunk-level export-table hint: a re-export return earns an info
        -- pointing at `global` markers (factories are never hinted)
        if not rets and #node.values == 1 then
            local v = node.values[1]
            local hits
            if v.type == "TableConstruction" and #(v.fields or {}) > 0 then
                hits = {}
                for _, f in ipairs(v.fields) do
                    local fv = f.value
                    if not (fv and fv.type == "Identifier" and lookup(scope, fv.name)) then
                        hits = nil
                        break
                    end
                    hits[#hits + 1] = fv.name
                end
            elseif v.type == "Identifier" then
                local t = lookup(scope, v.name)
                if t and t.kind == "table" then hits = { v.name } end
            end
            if hits then
                checker_info("this module re-exports its API through an explicit "
                    .. "return table — mark the declarations with `global` instead and "
                    .. "the compiler generates the export table and .hds header for you, "
                    .. "e.g.: global function " .. hits[1] .. "()", node)
            end
        end
        if rets and #node.values == 1 then
            local spread = call_rets(node.values[1], scope)
            if spread then
                for i = 1, #rets do
                    local t = spread[i]
                    if not t then
                        if not contains_nil(rets[i]) then
                            type_error("missing return value " .. i, node)
                        end
                    elseif not compatible(t, rets[i]) then
                        type_error("return " .. i .. " type mismatch", node)
                    end
                end
                return                      -- propagation handled; positional path skipped
            end
        end
        if rets then
            for i = 1, #rets do
                local v = node.values[i]
                if v then
                    if not compatible(infer_expr(v, scope), rets[i]) then
                        type_error("return " .. i .. " type mismatch", node)
                    end
                elseif not contains_nil(rets[i]) then
                    type_error("missing return value " .. i, node)
                end
            end
            -- the signature is a contract in BOTH directions: no untyped extras
            if #node.values > #rets then
                type_error("too many return values: declared " .. #rets
                    .. ", got " .. #node.values
                    .. " — add return types or drop the extras", node)
            end
        end
        return
    end

    if kind == "BreakStatement" then
        -- TODO: verify we are inside a loop (the deferred scope check)
        if not in_loop(scope) then
            type_error("'break' outside of a loop", node)
        end
        return
    end

    if kind == "FunctionDeclaration" then
        -- named function: build type, declare, then check body via the shared helper
        local fn_type = { kind = "function", params = {}, varargs = false }
        if node.global_export and node.name and node.name.type == "Identifier" then
            if lookup_owner(scope, node.name.name) == scope then
                type_error("global function '" .. node.name.name
                    .. "' is already declared in this file", node)
            end
        end
        if node.name and node.name.type ~= "Identifier" then
            -- dotted declaration: function t.f(...) end == t.f = function(...) end.
            -- The base must be a known table/record; the key follows the dot-key
            -- rules; the fn type must flow into the field's declared value type.
            local nm = node.name
            if nm.type ~= "TableIndex" or not nm.table then
                type_error("unsupported function name form", node)
                return
            end
            local fname = nm.index and (nm.index.name or nm.index.value) or "?"
            local base_t = infer_expr(nm.table, scope)
            if not base_t or (base_t.kind ~= "table" and base_t.kind ~= "record") then
                type_error("dotted function declarations need a table or record base", node)
                return
            end
            if base_t.kind == "table" and not compatible(T_STRING, base_t.key) then
                type_error("dot access requires string keys (table keys are "
                    .. describe(base_t.key) .. ")", node)
            end
            check_fn_body(node, fn_type, scope)
            if base_t.kind == "table" then
                local vt = base_t.value
                if vt and not compatible(fn_type, vt) then
                    type_error("cannot assign the function to field '" .. fname
                        .. "': expected " .. describe(vt), node)
                end
            elseif base_t.kind == "record" then
                local member = base_t.fields[fname]
                if member and not compatible(fn_type, member) then
                    type_error("cannot assign the function to member '" .. fname
                        .. "': expected " .. describe(member), node)
                end
            end
            return
        end
        if node.name then
            declare(scope, node.name.name, fn_type)
        end
        validate_annotations(node, fn_type, scope)
        check_fn_body(node, fn_type, scope)
        return
    end

    if kind == "FunctionCall" or kind == "MethodCall" or kind == "SuperCall" then
        infer_expr(node, scope)  -- expression statement: still infer for side-effect errors
        return
    end

    if kind == "ClassDeclaration" then
        validate_annotations(node, nil, scope)
        local ct = class_registry[node.name.name]               -- top-level: the pre-pass shell
        if not ct then
            if scope.vars[node.name.name] then
                type_error("duplicate class name '" .. node.name.name
                    .. "' in the same scope", node)             -- function-local: no silent shadow
            end
            ct = class(node.name.name, node.class_type, node.abstract, {}, {}, nil)
            ct.line = node.line                                 -- function-local: fresh type
            local qn = node.name.name
            local bump = 2
            while qname_taken[qn] do qn = node.name.name .. "_" .. bump; bump = bump + 1 end
            qname_taken[qn] = true
            ct.qname = qn                                       -- emitter-safe flat name
        end
        ct.qname = ct.qname or node.name.name
        ct.is_final = node.is_final
        if ct.abstract and ct.is_final then
            type_error("'final abstract' is contradictory (SPEC §6.6)", node)
        end
        ct.visibility = node.visibility
        node.qname = ct.qname
        local implements_ifaces = {}
        if node.extends_name then
            local base = lookup(scope, node.extends_name.name)
            if not base or base.kind ~= "class" then
                type_error("unknown superclass '" .. node.extends_name.name .. "'", node)
            end
            if base.class_type == "interface" then
                type_error("interfaces are implemented, not extended — use 'implements' for '"
                    .. base.name .. "'", node)
            end
            if base.is_final then
                type_error("cannot extend final class '" .. base.name .. "'", node)
            end
            ct.base_class = base
            node.extends_qname = base.qname or base.name
            -- SUPER-ARGUMENT CONTRACT (Java-style): a base whose constructor
            -- takes parameters must receive them through the extends clause —
            -- silently-nil base fields are not an outcome this language allows.
            local param_scope = new_scope(scope)
            for _, p in ipairs(node.params) do
                if p.type == "Param" then
                    declare(param_scope, p.name.name,
                        p.param_type and from_ast(p.param_type, scope) or T_ANY)
                end
            end
            local expected = base.ctor_params and #base.ctor_params or 0
            local given = node.extends_args and #node.extends_args or 0
            if expected > 0 and given == 0 then
                type_error("class '" .. node.name.name
                    .. "' must pass constructor arguments to '" .. base.name
                    .. "' (expects " .. expected .. ")", node)
            elseif given ~= expected then
                type_error("'extends " .. base.name .. "' expects " .. expected
                    .. " constructor argument(s), got " .. given, node)
            end
            for i, cp in ipairs(base.ctor_params or {}) do
                local arg = node.extends_args and node.extends_args[i]
                if arg then
                    local at = infer_expr(arg, param_scope)
                    if not compatible(at, cp.ptype) then
                        type_error("super constructor argument " .. i
                            .. " type mismatch", node)
                    end
                end
            end
        end
        for _, iname in ipairs(node.implements_list or {}) do
            local iface = lookup(scope, iname.name)
            if not iface or iface.kind ~= "class" or iface.class_type ~= "interface" then
                type_error("'" .. iname.name .. "' is not an interface", node)
            end
            implements_ifaces[#implements_ifaces + 1] = iface
        end
        ct.implements = implements_ifaces                       -- method resolution reads this
        node.implements_qnames = {}
        for _, iface in ipairs(implements_ifaces) do
            node.implements_qnames[#node.implements_qnames + 1] = iface.qname or iface.name
        end

        -- member walk: fields, ctor_params, methods, bodies (fills the type)
        -- interface params are ctor MANDATES only — they never become fields
        if node.class_type ~= "interface" then
            for _, p in ipairs(node.params) do
                ct.fields[p.name.name] = p.param_type
                    and from_ast(p.param_type, scope) or T_ANY
            end
        end
        ct.ctor_params = {}
        for _, p in ipairs(node.params) do
            ct.ctor_params[#ct.ctor_params + 1] = {
                name = p.name.name,
                ptype = p.param_type
                    and from_ast(p.param_type, scope) or T_ANY,
            }
        end
        declare(scope, node.name.name, ct)                      -- the name enters scope
        scope.type_bindings = scope.type_bindings or {}
        scope.type_bindings[node.name.name] = true              -- bare-name use = type, not value
        local class_scope = new_scope(scope)                    -- member bodies check against this
        class_scope.current_class_type = ct                     -- super resolution reads this
        local seen = {}                                         -- duplicate-method guard
        for _, m in ipairs(node.body.statements) do
            if m.type == "ClassDeclaration" then
                check_stmt(m, class_scope)      -- nested class: full class-branch treatment
                ct.nested = ct.nested or {}
                ct.nested[m.name.name] = class_scope.vars[m.name.name]
            else
                local fn_type = { kind = "function", params = {}, rets = {}, varargs = false }
                ct.methods[m.name.name] = fn_type
                fn_type.overrides = m.overrides
                fn_type.is_default = m.is_default
                fn_type.visibility = m.visibility
                fn_type.line = m.line
                if m.is_default then
                    if not m.body or #m.body.statements == 0 then
                        type_error("default function '" .. m.name.name .. "' requires a body", m)
                    end
                elseif kind == "interface"
                   or (node.abstract and (not m.body or #m.body.statements == 0))
                   or m.abstract then
                    fn_type.signature_only = true
                end
                validate_annotations(m, fn_type, scope)
                check_fn_body(m, fn_type, class_scope)
                seen[m.name.name] = true
            end
        end

        -- rule 7: each own method against the nearest class ancestor
        for mname, m in pairs(ct.methods) do
            local found, ancestor_m = false, nil
            local c = ct.base_class
            while c do
                if c.class_type ~= "interface" and c.methods[mname] then
                    found, ancestor_m = true, c.methods[mname]
                    break
                end
                c = c.base_class
            end
            if m.overrides and not found then
                type_error("method '" .. mname .. "' overrides nothing", m)
            end
            if found and not m.overrides
               and not (m.signature_only or m.abstract) then
                type_error("method '" .. mname .. "' must be declared with 'override'", m)
            end
            if found and m.overrides then
                if #m.params ~= #ancestor_m.params then
                    type_error("override of '" .. mname .. "' has a different parameter count", m)
                end
                for i = 1, math.min(#m.rets or {}, #ancestor_m.rets or {}) do
                    if not compatible(m.rets[i], ancestor_m.rets[i]) then
                        type_error("override of '" .. mname .. "' return " .. i .. " type mismatch", m)
                    end
                end
                -- rule 2: self may narrow, never widen
                local s_self, a_self = m.params[1], ancestor_m.params[1]
                if s_self and a_self and not compatible(s_self, a_self) then
                    type_error("override of '" .. mname .. "' has an incompatible self type", m)
                end
                -- param positions: match-or-widen — the base's argument must
                -- flow into the override's parameter (contravariant-ish)
                for i = 2, math.min(#m.params, #ancestor_m.params) do
                    local s_p, a_p = m.params[i], ancestor_m.params[i]
                    if s_p and a_p and not compatible(a_p, s_p) then
                        type_error("override of '" .. mname .. "' parameter " .. (i - 1)
                            .. " type mismatch", m)
                    end
                end
            end
        end

        -- satisfaction: interfaces in the chain, once each, plus 'implements'
        local satisfied = {}
        local function check_iface(c)
            if satisfied[c] then return end
            satisfied[c] = true
            do
                for fname, ftype in pairs(c.fields) do
                    local provided = find_member(ct, "fields", fname)
                    if not provided then
                        type_error("class '" .. ct.name .. "' does not implement field '"
                            .. fname .. "' from interface '" .. c.name .. "'", node)
                    elseif not compatible(ftype, provided) then
                        type_error("field '" .. fname .. "' has an incompatible type for interface '"
                            .. c.name .. "'", node)
                    end
                end
                for mname, im in pairs(c.methods) do
                    local impl = find_member(ct, "methods", mname)
                    if not impl and im.is_default then
                        -- default methods satisfy themselves
                    elseif not impl then
                        type_error("class '" .. ct.name .. "' does not implement method '"
                            .. mname .. "' from interface '" .. c.name .. "'", node)
                    elseif #impl.params ~= #im.params then
                        type_error("method '" .. mname .. "' has a different parameter count than interface '"
                            .. c.name .. "'", node)
                    elseif impl.ret and im.ret and not compatible(impl.ret, im.ret) then
                        type_error("method '" .. mname .. "' has an incompatible return type for interface '"
                            .. c.name .. "'", node)
                    end
                end
                -- interface v2 ctor MANDATES: name-based — the class must have a
                -- parameter of that name whose type accepts the mandated type
                for _, mp in ipairs(c.ctor_params or {}) do
                    local cpp = nil
                    for _, cp in ipairs(ct.ctor_params or {}) do
                        if cp.name == mp.name then cpp = cp break end
                    end
                    if not cpp then
                        type_error("class '" .. ct.name .. "' needs a constructor parameter '"
                            .. mp.name .. "' (mandated by interface '" .. c.name .. "')", node)
                    elseif not compatible(mp.ptype, cpp.ptype) then
                        type_error("constructor parameter '" .. mp.name .. "' of '" .. ct.name
                            .. "' must accept " .. (mp.ptype and describe(mp.ptype) or "any")
                            .. " (mandated by interface '" .. c.name .. "')", node)
                    end
                end
            end
        end
        local c = ct.base_class
        while c do
            if c.class_type == "interface" then check_iface(c) end
            c = c.base_class
        end
        for _, iface in ipairs(implements_ifaces) do check_iface(iface) end

        declare(scope, node.name.name, ct)                      -- LAST: declare after validation
        return
    end




    type_error("checker: unknown statement '" .. tostring(kind) .. "'", node)
end

-- Checker.check_diagnostics(ast_nodes, meta) — LSP mode: return every
-- warning plus the first type error, instead of aborting on it
function Checker.check_diagnostics(ast_nodes, meta)
    check_diagnostics = {}
    check_diagnostics_handled = false
    local ok, err = pcall(Checker.check, ast_nodes, meta)
    local list = check_diagnostics
    check_diagnostics = nil
    -- type_error appended its own entry; only NON-type errors (from_ast
    -- guards, internal guards) still need recording here
    if not ok and err and not check_diagnostics_handled then
        list[#list + 1] = { severity = "error", message = tostring(err):gsub("^.-: ", "") }
    end
    return list
end

-- Checker.check(ast_nodes) — entry point: a list of top-level statements
function Checker.check(ast_nodes, meta)
    -- conflict rule: explicit return owns the module surface — markers are dead.
    -- "explicit" = terminator analysis (mirrors codegen's chunk_terminates):
    -- last-statement return, terminating do-block, or fully-terminating
    -- if/elseif/else chain. Conditional returns fall through — no conflict.
    local ret_node, marked = nil, {}
    local function chunk_terminates(stmts)
        local last = stmts and stmts[#stmts]
        if not last then return false, nil end
        if last.type == "ReturnStatement" then return true, last end
        if last.type == "Block" then return chunk_terminates(last.statements) end
        if last.type == "IfStatement" then
            local node, first_ret = last, nil
            while node do
                if not node.thenBlock then return false, nil end
                local t, r = chunk_terminates(node.thenBlock.statements)
                if not t then return false, nil end
                first_ret = first_ret or r
                if not node.elseBlock then return false, nil end
                if node.elseBlock.type ~= "IfStatement" then
                    local t2, r2 = chunk_terminates(node.elseBlock.statements)
                    return t2, (t2 and (first_ret or r2)) or nil
                end
                node = node.elseBlock
            end
        end
        return false, nil
    end
    local chunk_terminates_v, ret_node_v = chunk_terminates(ast_nodes)
    ret_node = ret_node_v
    for _, stmt in ipairs(ast_nodes) do
        if stmt.type == "GlobalDeclaration" then
            for _, n in ipairs(stmt.names) do marked[#marked + 1] = n.name end
        elseif stmt.global_export and stmt.name and stmt.name.type == "Identifier" then
            marked[#marked + 1] = stmt.name.name
        end
    end
    -- exported names are guarded bindings: a top-level `local` re-declaring
    -- one would shadow the export silently (the return table would export the
    -- wrong binding) — reject it loudly
    options.exported = {}
    for _, name in ipairs(marked) do options.exported[name] = true end
    if chunk_terminates_v and #marked > 0 and ret_node then
        checker_warn("explicit return owns this module's surface — global markers"
            .. " here are ignored ('" .. table.concat(marked, "', '")
            .. "' will not be exported or emitted to .hds)", ret_node)
    end
    local global_scope = new_scope(nil)
    options.header_dirs = meta and meta.header_dirs or nil   -- per-check: no stale dirs
    for name, t in pairs(stdlib) do
        declare(global_scope, name, t)
    end
    if meta and meta.incomplete and #meta.incomplete > 0 then
        if not options.allow_incomplete then
            local first = meta.incomplete[1]
            error("refusing to fully check: file is marked INCOMPLETE (" ..
                #meta.incomplete .. " marker(s), first at line " .. first.line .. ")")
        end
        -- lenient mode: report, don't refuse
        for _, m in ipairs(meta.incomplete) do
            checker_warn("incomplete: " .. (m.reason or "no reason given") .. " (line " .. m.line .. ")",
                { line = m.line })
        end
    end
     -- Step 5: class registry — collect, build, wire
    local class_types = {}
    for k in pairs(qname_taken) do qname_taken[k] = nil end
    for _, stmt in ipairs(ast_nodes) do
        if stmt.type == "ClassDeclaration" then
            local primitives = { number = true, string = true, boolean = true,
                                 ["nil"] = true, any = true, unknown = true }
            if primitives[stmt.name.name] then
                type_error("cannot use primitive type name '" .. stmt.name.name .. "' as a class name", stmt)
            end
            if stdlib[stmt.name.name] then
                type_error("class name '" .. stmt.name.name .. "' conflicts with the standard library", stmt)
            end
            if class_types[stmt.name.name] then                     -- ← T1c: ADD
                type_error("duplicate class '" .. stmt.name.name .. "'", stmt)
            end
            local shell = class(stmt.name.name, stmt.class_type,
                stmt.abstract, {}, {}, nil)                     -- ← REPLACES lines 903-919
            shell.line = stmt.line
            shell.qname = stmt.name.name                        -- top-level: qname == name
            qname_taken[stmt.name.name] = true
            class_types[stmt.name.name] = shell
            declare(global_scope, stmt.name.name, shell)        -- ← NEW: the forward-ref line
            global_scope.type_bindings = global_scope.type_bindings or {}
            global_scope.type_bindings[stmt.name.name] = true
        end
    end
    for _, stmt in ipairs(ast_nodes) do           -- pass 2: wire inheritance pointers
        if stmt.type == "ClassDeclaration" and stmt.extends_name then
            local base = class_types[stmt.extends_name.name]
            if not base then
                type_error("unknown superclass '" .. stmt.extends_name.name .. "'", stmt)
            end
            class_types[stmt.name.name].base_class = base
        end
    end
    for name, ct in pairs(class_types) do
        local seen = { [ct] = true }
        local c = ct.base_class
        while c do
            if seen[c] then
                type_error("cyclic inheritance involving '" .. name .. "'", ct)
            end
            seen[c] = true
            c = c.base_class
        end
    end
    class_registry = class_types
    for _, stmt in ipairs(ast_nodes) do
        check_stmt(stmt, global_scope)
    end
end

return Checker
