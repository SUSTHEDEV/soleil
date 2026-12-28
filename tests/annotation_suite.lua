-- tests/annotation_suite.lua — annotation subsystem lock (registry → @ → dispatch)
-- Run: lua5.1 tests/annotation_suite.lua
package.path = package.path .. ";./?.lua;./annotations/?.lua"
local parser = require("parser.parser")
local checker = require("checker.checker")
local codegen = require("codegen.codegen")

parser.parse_set_quiet(true)                 -- diagnostics asserted, not printed

local passed, failed = 0, 0
local failures = {}

-- returns (code|nil, diags, err) — diags merge the checker feed and the
-- parser feed (info-kind fires through lint_info -> parse_diagnostics)
local function compile(src)
    parser.parse_diagnostics_reset()
    local ok, tokens, markers = pcall(parser.tokenize, src, "soleil")
    if not ok then return nil, {}, tokens end
    local ok2, tree, meta = pcall(parser.parse, tokens, markers)
    if not ok2 then return nil, {}, tree end
    meta.header_dirs = { "." }
    local list = checker.check_diagnostics(tree, meta) or {}
    for _, d in ipairs(parser.parse_diagnostics_take()) do
        list[#list + 1] = d
    end
    local ok4, code = pcall(codegen.generate, tree, { dialect = "soleil" })
    if not ok4 then return nil, list, code end
    return code, list, nil
end

-- run in a write-isolated sandbox; returns (sandbox, ret|nil, err)
local function run(src)
    local code, diags, err = compile(src)
    if not code then return nil, nil, "compile failed: " .. tostring(err) end
    local chunk, lerr = loadstring(code, "annotation_suite")
    if not chunk then return nil, nil, "load failed: " .. tostring(lerr) end
    local sandbox = setmetatable({}, { __index = _G })
    setfenv(chunk, sandbox)
    local ok, ret = pcall(chunk)
    if not ok then return nil, nil, "runtime: " .. tostring(ret) end
    return sandbox, ret, nil
end

local function has_diag(diags, fragment, severity)
    for _, d in ipairs(diags) do
        if d.message and d.message:find(fragment, 1, true)
              and (not severity or d.severity == severity) then
            return true
        end
    end
    return false
end

local function test(name, fn)
    local ok, err = pcall(fn)
    if ok then
        passed = passed + 1
        print("ok   " .. name)
    else
        failed = failed + 1
        failures[#failures + 1] = { name = name, err = tostring(err) }
        print("FAIL " .. name)
    end
end

local function expect(cond, msg)
    if not cond then error(msg or "expectation failed", 0) end
end

-- warn preset: fires at the plain-call site with the payload message
test("warn: deprecated fires at call site", function()
    local code, diags, err = compile(
        '@deprecated("use v2")\n'
      .. 'global function old() : string return "o" end\n'
      .. 'local s : string = old()')
    expect(not err, err)
    expect(has_diag(diags, "use v2", "warning"), "warn diagnostic missing")
end)

-- warn preset: fires on method calls (v2 method firing)
test("warn: experimental fires on method call", function()
    local code, diags, err = compile(
        'global class C(v : number)\n'
      .. '    @experimental("shifting")\n'
      .. '    function tick(self : C) : number return self.v end\n'
      .. 'end\n'
      .. 'local c = C(1)\nlocal n : number = c:tick()')
    expect(not err, err)
    expect(has_diag(diags, "shifting", "warning"), "method-call diagnostic missing")
end)

-- err preset: gates compilation (severity 1, not warning)
test("err: forbidden gates compilation", function()
    local code, diags, err = compile(
        '@forbidden("removed")\n'
      .. 'global function dead() : string return "d" end\n'
      .. 'local s : string = dead()')
    expect(has_diag(diags, "removed", "error"), "err diagnostic missing or wrong severity")
end)

-- info preset: lint tier through lint_info
test("info: note fires at info severity", function()
    local code, diags, err = compile(
        '@note("contextual detail")\n'
      .. 'global function f() : string return "f" end\n'
      .. 'local s : string = f()')
    expect(not err, err)
    expect(has_diag(diags, "contextual detail", "info"), "info diagnostic missing")
end)

-- validation: unknown annotations are rejected at the declaration
test("reject: unknown annotation", function()
    local code, diags, err = compile(
        '@nope\n'
      .. 'global function f() : string return "f" end')
    expect(has_diag(diags, "unknown annotation '@nope'", "error"), "unknown-annotation missing")
end)

-- validation: payload type mismatch
test("reject: payload type mismatch", function()
    local code, diags, err = compile(
        '@deprecated(5)\n'
      .. 'global function f() : string return "f" end')
    expect(has_diag(diags, "expected string", "error"), "payload type check missing")
end)

-- validation: payload arity
test("reject: payload arity", function()
    local code, diags, err = compile(
        '@deprecated("a", "b")\n'
      .. 'global function f() : string return "f" end')
    expect(has_diag(diags, "takes at most", "error"), "payload arity check missing")
end)

-- parse tier: non-literal payloads
test("reject: non-literal payload", function()
    local code, diags, err = compile(
        'local n : number = 1\n'
      .. '@experimental(n)\n'
      .. 'global function f() : string return "f" end')
    expect(not code, "non-literal payload compiled")
    expect(tostring(err):find("literal constants", 1, true) ~= nil,
        "wrong parse error: " .. tostring(err))
end)

-- stacking: multiple annotations on one declaration, all fire
test("stacking: two annotations, both fire", function()
    local code, diags, err = compile(
        '@deprecated("old")\n'
      .. '@experimental("moving")\n'
      .. 'global function f() : string return "f" end\n'
      .. 'local s : string = f()')
    expect(not err, err)
    expect(has_diag(diags, "old", "warning"), "first stacked diagnostic missing")
    expect(has_diag(diags, "moving", "warning"), "second stacked diagnostic missing")
end)

-- class-level: validates but never fires (no diagnostic on construction)
test("class: validates, stays silent", function()
    local sandbox, ret, err = run(
        '@experimental("wip")\n'
      .. 'global class C(v : number)\n'
      .. '    function get(self : C) : number return self.v end\n'
      .. 'end\n'
      .. 'local c = C(9)\nprint(c:get())')
    expect(not err, err)
end)

-- erasure: payload strings must never reach the emitted artifact
test("erasure: payload strings absent from output", function()
    local code, diags, err = compile(
        '@deprecated("SECRETPAYLOAD")\n'
      .. 'global function f() : string return "f" end')
    expect(not err, err)
    expect(code:find("SECRETPAYLOAD", 1, true) == nil, "payload leaked into emitted output")
end)

print(string.rep("-", 52))
print(("passed: %d  failed: %d"):format(passed, failed))
for _, f in ipairs(failures) do
    print("  - " .. f.name .. ": " .. (f.err:sub(1, 110)))
end
if failed > 0 then os.exit(1) end
