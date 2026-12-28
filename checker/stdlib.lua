-- the signature / built-in header for standard libraries so that checker can have something to freaking check to (basically the Root of Trust for stdlibs types).
local function fn(params, ret, varargs)
    return { kind = "function", params = params, ret = ret, varargs = varargs or false }
end

local S = { kind = "primitive", name = "string" }
local N = { kind = "primitive", name = "number" }
local NIL = { kind = "primitive", name = "nil" }
local B = { kind = "primitive", name = "boolean" }

local function opt(t) return { kind = "union", members = { t, NIL } } end

local UN = { kind = "primitive", name = "unknown" }
local U = opt(UN)   -- unknown? — the stdlib accepts anything, nil included
local function array(v) return { kind = "table", form = "array", key = N, value = v } end
local function map(k, v) return { kind = "table", form = "map", key = k, value = v } end
local function record(fields) return { kind = "record", fields = fields } end

local base = {
    -- base library
    ["print"] = fn({ U }, NIL, true),
    ["select"] = fn({ U }, U, true),   -- tuple-awareness is special-cased in the checker
    ["type"]  = fn({ U }, S),
    ["require"] = fn({ S }, U),        -- loaded modules are dynamic values
    ["assert"] = fn({ U }, U, true),
    ["unpack"] = fn({ array(U) }, U, true),
    ["next"] = fn({ map(U, U) }, U, true),
    ["rawget"] = fn({ map(U, U), U }, U),
    ["rawset"] = fn({ map(U, U), U, U }, map(U, U)),
    ["rawequal"] = fn({ U, U }, B),
    ["xpcall"] = fn({ U, U }, B, true),
    ["collectgarbage"] = fn({ opt(S) }, N),
    ["load"] = fn({ S }, opt(U)),
    ["loadstring"] = fn({ S }, opt(U)),
    ["dofile"] = fn({ S }, U, true),
    ["pairs"]  = fn({ map(U, U) }, U),     -- iterator magic is special-cased, see 4
    ["ipairs"] = fn({ array(U) }, U),
    ["tostring"] = fn({ U }, S),
    ["tonumber"] = fn({ U, opt(N) }, opt(N)),
    ["error"] = fn({ U }, NIL),
    ["pcall"] = fn({ U }, B, true),           -- v1: ret is just the boolean; results are any
    ["setmetatable"] = fn({ map(U, U), map(U, U) }, map(U, U)),   -- returns its (untyped) table argument
    ["getmetatable"] = fn({ U }, map(U, U)),

    ["package"] = record({
        path    = S,
        cpath   = S,
        loaded  = map(U, U),
        preload = map(U, U),
    }),

    ["string"] = record({
        sub    = fn({ S, N, opt(N) }, S),
        len    = fn({ S }, N),
        format = fn({ S }, S, true),
        rep    = fn({ S, N }, S),
        upper  = fn({ S }, S),
        lower  = fn({ S }, S),
        byte   = fn({ S, opt(N), opt(N) }, N, true),
        char   = fn({ N }, S, true),
        find   = fn({ S, S, opt(N), opt(B) }, opt(N)),
        match  = fn({ S, S }, opt(S)),
        gmatch = fn({ S, S }, U, true),
        gsub   = fn({ S, S, S }, S),
    }),

    ["math"] = record({
        abs    = fn({ N }, N),
        floor  = fn({ N }, N),
        ceil   = fn({ N }, N),
        sqrt   = fn({ N }, N),
        fmod   = fn({ N, N }, N),
        max    = fn({ N, N }, N),
        min    = fn({ N, N }, N),
        sin    = fn({ N }, N),
        cos    = fn({ N }, N),
        tan    = fn({ N }, N),
        random = fn({ opt(N), opt(N) }, N),
        pi     = N,
        huge   = N,
    }),

    ["table"] = record({
        insert = fn({ array(U), U }, NIL, true),
        concat = fn({ array(U), opt(S), opt(N), opt(N) }, S),
        remove = fn({ array(U), opt(N) }, opt(U)),
        sort   = fn({ array(U) }, NIL),
    }),

    ["os"] = record({
        time   = fn({ opt(map(U, U)) }, N),
        clock  = fn({}, N),
        date   = fn({ opt(S) }, S),
        getenv = fn({ S }, opt(S)),
        exit   = fn({ opt(U) }, NIL),
    }),

    ["io"] = record({
        open  = fn({ S, opt(S) }, opt(FILE)),
        write = fn({ U }, U, true),
        read  = fn({ S }, opt(S), true),
        lines = fn({ opt(S) }, U, true),
        close = fn({ U }, NIL),
    }),

}

-- the file handle returned by io.open (declared after the main table so
-- io.open can reference it; write returns the handle for chaining)
local FILE = record({
    write = fn({ U }, U, true),
    lines = fn({ opt(S) }, U, true),
    seek  = fn({ opt(S), opt(N) }, opt(N)),
})
-- record members declare their receiver explicitly (string-record convention):
-- the self-referential ones inject after the record exists
FILE.fields.read  = fn({ FILE, opt(S) }, opt(S), true)
FILE.fields.close = fn({ FILE }, NIL)
base["io"].fields.open = fn({ S, opt(S) }, opt(FILE))
return base
