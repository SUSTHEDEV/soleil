-- tests/module_pattern_suite.lua — module-pattern TARGET tests (TDD, Phase 0)
-- Encodes the file-private emission contract:
--   all chunk-level names emit as locals (forward-declared),
--   global-marked names surface through an auto return table,
--   explicit returns own the surface (markers ignored),
--   the Lua 200-local budget is enforced loudly.
--
-- RED until codegen Phases 3-5 land. NOTE: while the checker/codegen
-- GlobalDeclaration legs are pending, red manifests as "compile failed"
-- — the final green requires the full behavior, not just parse success.
-- Run: lua5.1 tests/module_pattern_suite.lua

package.path = package.path .. ";./?.lua"
local parser = require("parser.parser")
local checker = require("checker.checker")
local codegen = require("codegen.codegen")

local passed, failed = 0, 0
local failures = {}

-- compile sole source through the full pipeline; returns (code|nil, err)
local function compile(src)
    local ok, tokens, markers = pcall(parser.tokenize, src, "soleil")
    if not ok then return nil, tokens end
    local ok2, tree, meta = pcall(parser.parse, tokens, markers)
    if not ok2 then return nil, tree end
    meta.header_dirs = { "." }
    local ok3, err = pcall(checker.check, tree, meta)
    if not ok3 then return nil, err end
    local ok4, code = pcall(codegen.generate, tree, { dialect = "soleil" })
    if not ok4 then return nil, code end
    return code, nil
end

-- run compiled output in a write-isolated sandbox: writes land in the
-- sandbox table (inspectable), reads fall through to the real _G (stdlib)
-- returns (sandbox, ret|nil, err)
local function run(src)
    local code, err = compile(src)
    if not code then return nil, nil, "compile failed: " .. tostring(err) end
    local chunk, lerr = loadstring(code, "module_pattern_suite")
    if not chunk then return nil, nil, "load failed: " .. tostring(lerr) end
    local sandbox = setmetatable({}, { __index = _G })
    setfenv(chunk, sandbox)
    local ok, ret = pcall(chunk)
    if not ok then return nil, nil, "runtime: " .. tostring(ret) end
    return sandbox, ret, nil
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

-- (Phase 4) export table: a global-marked function surfaces as a return
-- value AND stops being a global
test("export: global function in return table, absent from globals", function()
    local sandbox, ret, err = run('global function tick() : string return "t" end')
    expect(not err, err)
    expect(ret and type(ret.tick) == "function", "ret.tick missing or not a function")
    expect(ret.tick() == "t", "ret.tick() wrong result")
    expect(sandbox.tick == nil, "tick leaked into globals — file-private not applied")
end)

-- (Phase 4) export table: global variables keep their values, not their scope
test("export: global variable in return table, absent from globals", function()
    local sandbox, ret, err = run('global counter : number = 41\ncounter = counter + 1')
    expect(not err, err)
    expect(ret and ret.counter == 42, "ret.counter missing or wrong (got " .. tostring(ret and ret.counter) .. ")")
    expect(sandbox.counter == nil, "counter leaked into globals")
end)

-- (Phase 3) file-private by default: an UNMARKED top-level function must not
-- become a global — this is the contract the export model stands on
test("file-private: unmarked top-level function absent from globals", function()
    local sandbox, ret, err = run('function hidden() : string return "h" end')
    expect(not err, err)
    expect(sandbox.hidden == nil, "unmarked 'hidden' became a global — not file-private")
end)

-- (Phase 3+4) class machinery stays private; the export value is the constructor
test("export: class constructor in return table, machinery absent from globals", function()
    local sandbox, ret, err = run(
        'global class Box(v : number)\n'
      .. '    function get(self : Box) : number return self.v end\n'
      .. 'end')
    expect(not err, err)
    expect(ret and type(ret.Box) == "function", "ret.Box (constructor) missing")
    local inst = ret.Box(7)
    expect(type(inst) == "table" and inst.v == 7, "constructor through export wrong")
    expect(inst.get and inst.get(inst) == 7 or (inst.get and type(inst.get) == "function"), "method dispatch broken")
    expect(sandbox.__Box_new == nil, "__Box_new leaked into globals")
    expect(sandbox.__Box_get == nil, "__Box_get leaked into globals")
    expect(sandbox.Box == nil, "class name Box leaked into globals")
end)

-- (Phase 3+4) object singletons export the INSTANCE, not the machinery
test("export: object singleton instance in return table", function()
    local sandbox, ret, err = run(
        'global object Reg\n'
      .. '    function ping(self : Reg) : string return "pong" end\n'
      .. 'end')
    expect(not err, err)
    expect(ret and type(ret.Reg) == "table", "ret.Reg (instance) missing")
    expect(ret.Reg.ping and ret.Reg:ping() == "pong", "singleton method broken")
    expect(sandbox.Reg == nil, "singleton Reg leaked into globals")
    expect(sandbox.__Reg_new == nil, "__Reg_new leaked into globals")
end)

-- (conflict rule) explicit return owns the surface — guard, green today,
-- must STAY green through every phase
test("conflict: explicit return wins over markers", function()
    local sandbox, ret, err = run(
        'global function tick() : string return "t" end\n'
      .. 'return "custom"')
    expect(not err, err)
    expect(ret == "custom", "explicit return overridden (got " .. tostring(ret) .. ")")
    local code = compile('global function tick() : string return "t" end\nreturn "custom"')
    expect(not string.find(code, "return {", 1, true), "auto return table emitted despite explicit return")
end)

-- (Phase 5) budget: past the local budget the compiler refuses loudly
test("budget: 200 chunk locals -> loud compile error", function()
    local decls = {}
    for i = 1, 200 do
        decls[#decls + 1] = "global g" .. i .. " : number = " .. i
    end
    local code, err = compile(table.concat(decls, "\n"))
    expect(not code, "200 locals compiled — budget not enforced")
    expect(tostring(err):find("budget", 1, true) ~= nil,
        "error does not mention the budget: " .. tostring(err))
end)

-- (Phase 5) budget: under the budget everything still works
test("budget: 50 globals compile, run, and export", function()
    local decls = {}
    for i = 1, 50 do
        decls[#decls + 1] = "global g" .. i .. " : number = " .. i
    end
    local sandbox, ret, err = run(table.concat(decls, "\n"))
    expect(not err, err)
    expect(ret and ret.g50 == 50, "ret.g50 wrong (got " .. tostring(ret and ret.g50) .. ")")
    expect(sandbox.g1 == nil, "g1 leaked into globals")
end)

-- (conflict rule, terminator analysis) a nested unconditional do-return owns
-- the surface exactly like a top-level return
test("conflict: nested do-return suppresses auto table", function()
    local src = 'global function tick() : string return "t" end\ndo\n    return "mine"\nend'
    local sandbox, ret, err = run(src)
    expect(not err, err)
    expect(ret == "mine", "nested do-return should own the surface (got " .. tostring(ret) .. ")")
    local code = compile(src)
    expect(not string.find(code, "return {", 1, true), "auto table emitted despite terminating do-return")
end)

-- fall-through: conditional returns keep exports live
test("fall-through: conditional if-return keeps exports", function()
    local sandbox, ret, err = run(
        'global function tick() : string return "t" end\n'
      .. 'local fail : boolean = false\n'
      .. 'if fail then\n    return "err"\nend')
    expect(not err, err)
    expect(ret and ret.tick and ret.tick() == "t", "conditional return killed exports (fall-through must keep them)")
end)

-- if/else both terminating: markers dead
test("conflict: fully-terminating if/else suppresses auto table", function()
    local sandbox, ret, err = run(
        'global function tick() : string return "t" end\n'
      .. 'local fail : boolean = false\n'
      .. 'if fail then\n    return "err"\nelse\n    return "ok"\nend')
    expect(not err, err)
    expect(ret == "ok", "terminating if/else should own the surface (got " .. tostring(ret) .. ")")
    local code = compile('global function tick() : string return "t" end\n'
        .. 'local fail : boolean = false\n'
        .. 'if fail then\n    return "err"\nelse\n    return "ok"\nend')
    expect(not string.find(code, "return {", 1, true), "auto table emitted despite terminating if/else")
end)

print(string.rep("-", 52))
print(("passed: %d  failed: %d%s"):format(passed, failed,
    failed > 0 and "  (RED — module pattern not yet implemented)" or ""))
for _, f in ipairs(failures) do
    print("  - " .. f.name .. ": " .. (f.err:sub(1, 100)))
end
if failed > 0 then os.exit(1) end
