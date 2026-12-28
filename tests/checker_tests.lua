-- tests/checker_tests.lua — regression suite for the Soleil type checker
-- Run: lua5.1 tests/checker_tests.lua
--
-- VALID programs must type-check clean. INVALID programs must raise a type
-- error whose message CONTAINS the expected fragment. This is the same
-- must-pass/must-error contract as tests.lua, applied to semantics.

package.path = package.path .. ";./?.lua;./.rocks/share/lua/5.1/?.lua"
local parser = require("parser.parser")
local Checker = require("checker.checker")

local passed, failed = 0, 0

-- ---------------------------------------------------------------------------
-- VALID: must type-check with zero errors
-- ---------------------------------------------------------------------------
local valid = {
  -- literals & inference
  "local x = 1",
  "local s = \"a\"",
  "local b = true",
  "local n = nil",
  -- annotated locals, all type forms
  "local x : number = 1",
  "local s : string = \"a\"",
  "local t : table[string, number] = {}",
  "local t : table[number] = {}",
  "local t : table[any] = {}",
  "local s : string? = nil",
  "local u : number | string = 1",
  "local u : number | string = \"a\"",
  -- any accepts everything, everything accepts any
  -- any is table-only now; unknown is the dynamic-value type
  "local u : unknown = 1",
  "local u : unknown = {}",
  "local n : number = a",  -- placeholder replaced below
  -- assignment compatibility
  "local x : number = 1\nx = 2",
  "local s : string? = \"a\"\ns = nil",
  -- §3: table reads yield V?
  "local t : table[string, number] = {}\nlocal n : number? = t.k",
  "local t : table[string, number] = {}\nlocal key = \"a\"\nlocal n : number? = t[key]",
  -- table stores check the value type
  "local t : table[string, number] = {}\nt.k = 5",
  -- operators
  "local x = 1 + 2 * 3",
  "local s = \"a\" .. \"b\"",
  "local c = 1 < 2",
  "local t : table[unknown, unknown] = {}\nlocal x = -#t",
  "local x = 2 ^ 3",
  -- blocks & scoping
  "do local x = 1 end",
  "local x = true\nlocal y = 0\nif x then y = 1 end",
  "local x = true\nwhile x do break end",
  "repeat until x",
  "for i = 1, 10 do end",
  "local t : table[unknown, unknown] = {}\nfor k, v in pairs(t) do end",
  -- functions parse & declare (call checking is Step 3)
  "local f = function(x : number) : number return x end",
  "function g(a : number, b : string) end",
  -- Step 3: call checking end-to-end
  "local f = function(x : number) : number return x end\nlocal n : number = f(1)",
  "local f = function(x : number?) : number? return x end\nf()",
  "local c = true\nfunction g() : number if c then return 1 else return 2 end end",
  "function g() : number? end",
  -- Step 4: stdlib records, receivers, iterators
  "print(\"hi\", 1, nil)",
  "local s = \"abc\"\nlocal n : number = s:len()",
  "local s = \"abc\"\nlocal t : string = s:sub(1, 2)",
  "local t : string = string.sub(\"abc\", 1, 2)",
  "local s : string = tostring(5)",
  "local n : number? = tonumber(\"x\")",
  "local t : table[unknown, unknown] = {}\nsetmetatable(t, {})",
  "pcall(print, 1)",
  "local t : table[string, number] = {}\nfor k, v in pairs(t) do local n2 : number = v end",
  "local t : table[string] = {}\nfor i, v in ipairs(t) do local s2 : string = v end",
  "local t : table[string] = {}\nfor i, v, ghost in ipairs(t) do local n2 : number = i end",
  -- unknown: flows in, checkpointed out
  "local x : unknown = 5",
  "local x : unknown = \"s\"",
  "local x : unknown = 5\nlocal n : number? = tonumber(x)",
  -- abstract classes: signatures, bodies, mixed
  "abstract class Animal\n    abstract function speak(self : Animal) : string\nend",
  "abstract class Animal\n    function breathe(self : Animal) print(1) end\nend",
  "abstract class Animal\n    abstract function speak(self : Animal) : string\n    function breathe(self : Animal) print(1) end\nend",
  "abstract class Animal(sound : string)\n    abstract function speak(self : Animal) : string\nend\nclass Dog extends Animal(\"woof\")\n    override function speak(self : Dog) : string return \"woof\" end\nend",
  "abstract class A\n    abstract function f(self : A) : string\nend\nclass Plain function g(self : Plain) end end\nlocal ok : string = \"clean\"",
  -- rule 2: self covariance (narrow ok, same-type ok)
  "class Player(name : string?) function say(self : Player) end end\nclass A extends Player(\"\") override function say(self : A) end end",
  "class Player(name : string?) function say(self : Player) end end\nclass A extends Player(\"\") override function say(self : Player) end end",
  -- no flag leakage: classes after an abstract class parse/check independently
  "abstract class A\n    abstract function f(self : A) : string\nend\nclass Plain function g(self : Plain) end end\nlocal ok : string = \"still parses and checks\"",
  "local x : unknown = 5\nlocal s : string = tostring(x)",
  -- classes: declare, instantiate, methods, fields
  "class Player(name : string?, id : number) function say(self : Player, msg : string) print(msg) end end\nlocal p : Player = Player(\"bob\", 42)\np:say(\"hi\")\nlocal n : number = p.id",
  "class Player(name : string?, id : number) function say(self : Player, msg : string) print(msg) end end\nlocal p : Player? = nil",
  "data Pair(a : number, b : number) end",
  "object Counter function inc(self : Counter, x : number) : number return x end end",
  "interface Shape(name : string)\n    function area(self : Shape) : number\nend\nclass Circle(x : number, name : string) implements Shape\n    function area(self : Circle) : number return 42 end\nend",
  -- inheritance + rule 7 + super
  "class Player(name : string?) function say(self : Player) end end\nclass A extends Player(\"\") override function say(self : A) end end",
  "class Player(name : string?) function say(self : Player) end end\nclass A extends Player(\"\") override function say(self : A) super.say(self) end end",
  -- multi-return types
  "function g() : number return 1 end\nlocal n : number = g()",
  "function h() : number, string return 1, \"a\" end\nlocal n : number = h()",
  "local f = function() : number, string return 1, \"a\" end\nlocal n : number = f()",
  "interface I\n    function area(self : I) : number\nend\nclass C implements I\n    function area(self : C) : number return 1 end\nend",
  "class B(x : number) function two(self : B) : number, string return 1, \"s\" end end\nclass A(x : number) extends B(x)\n    override function two(self : A) : number, string return 1, \"s\" end\nend",
  -- call-ret propagation
  "function get() : number, string return 1, \"a\" end\nfunction f2() : number, string return get() end",
  "function f() : number, string return 1, \"a\" end\nlocal a, b = f()\nlocal s : string = b",
  "local f = function(x : number) : number return x end\nlocal n : number = f(7)",
  -- null operators: ?.
  "class P(x : number) end\nlocal p : P? = nil\nlocal v : number? = p?.x",
  "class P(x : number) end\nlocal p : P? = P(5)\nlocal v : number? = p?.x",
  "class P(x : number) function get(self : P) : number return self.x end end\nlocal p : P? = nil\nlocal v : number? = p?.get()",
  "class C(r : number) function a(self : C) : number return 3 end end\nclass S(s : number) function a(self : S) : number return 4 end end\nlocal t : C | S? = S(1)\nlocal v : number? = t?.a()",
  "local s : string? = \"hi\"\nlocal v : number? = s?.len()",
  -- null operators: ?:
  "local p : number? = nil\nlocal n : number = p ?: 0",
  "local p : number? = 9\nlocal n : number = p ?: 0",
  "local b : boolean? = false\nlocal v : boolean = b ?: true",
  "local xs : table[number] = {}\nlocal n : number = xs[1] ?: 42",
  "local a : number? = nil\nlocal b : number? = 5\nlocal n : number = a ?: b ?: 7",
  -- null operators: !!
  "local p : number? = 1\nlocal n : number = p!!",
  "local xs : table[number] = {7}\nlocal n : number = xs[1]!! + 1",
  -- compositions
  "class P(x : number) end\nlocal p : P? = P(6)\nlocal n : number = (p?.x ?: 0) + 1",
  "class P(x : number) end\nlocal p : P? = P(7)\nlocal n : number = p?.x!! + 1",
  -- field typing
  "class P(x : number?)\n    function get(self : P) : number? return self.x end\nend\nlocal v : number? = P(9):get()",
  "class P(v : number | string)\n    function isnum(self : P) : boolean return type(self.v) == \"number\" end\nend\nlocal b : boolean = P(1):isnum()",
  "class Engine(power : number)\n    function rev(self : Engine) : number return self.power end\nend\nclass Car(engine : Engine)\n    function drive(self : Car) : number return self.engine:rev() end\nend\nlocal n : number = Car(Engine(40)):drive()",
  "class Bag(items : table[number])\n    function first(self : Bag) : number? return self.items[1] end\nend\nlocal v : number? = Bag({3, 1, 2}):first()",
  -- polymorphic containers (union dispatch + nil-guard narrowing)
  "class Circle(r : number)\n    function area(self : Circle) : number return 3 end\nend\n"
    .. "class Square(s : number)\n    function area(self : Square) : number return 4 end\nend\n"
    .. "local shapes : table[Circle | Square] = { Circle(1), Square(1) }\n"
    .. "local t = 0\nfor i = 1, 2 do\n    local s = shapes[i]\n    if s ~= nil then t = t + s:area() end\nend",
  -- inheritance: super-args, fn-local factories, sibling same-name classes, do-blocks
  "class A(x : number)\n    function get(self : A) : number return self.x end\nend\n"
    .. "class B(y : number) extends A(y)\n    function both(self : B) : number return self.x + self.y end\nend\n"
    .. "local n : number = B(3):both()",
  "class C(x : number)\n    function get(self : C) : number return self.x end\nend\n"
    .. "local function make() : C\n    return C(5)\nend\nlocal n : number = make():get()",
  "local function f() : number\n    class Q(x : number) function g(self : Q) : number return self.x end end\n    return Q(1):g() end\n"
    .. "local function h() : number\n    class Q(x : number) function g(self : Q) : number return self.x end end\n    return Q(2):g() end",
  "do local z = 7 print(z) end",
  -- interface v2: constructor mandates + implements (SPEC §9)
  "interface Named(x : string)\n    function name(self : Named) : string\nend\n"
    .. "class P(x : string) implements Named\n    function name(self : P) : string return self.x end\nend",
  "interface A(x : string)\n    function fa(self : A) : string\nend\n"
    .. "interface B(x : number)\n    function fb(self : B) : number\nend\n"
    .. "class C(x : string | number) implements A, B\n"
    .. "    function fa(self : C) : string return \"s\" end\n"
    .. "    function fb(self : C) : number return 1 end\nend",
  "interface A(x : string) end\ninterface B(x : number) end\n"
    .. "class C(x : string | number?) implements A, B end",
  "interface Logged(tag : string)\n    function log(self : Logged) : string\nend\n"
    .. "class Base(x : number)\n    function get(self : Base) : number return self.x end\nend\n"
    .. "class C(tag : string, x : number) extends Base(x) implements Logged\n"
    .. "    function log(self : C) : string return \"ok\" end\nend",
  "interface Greeter\n    function greet(self : Greeter) : string\nend\n"
    .. "class Dog(name : string) implements Greeter\n    function greet(self : Dog) : string return self.name end\nend\n"
    .. "local g : Greeter = Dog(\"rex\")",
  -- interface v2: default methods
  "interface Greeter\n    default function greet(self : Greeter) : string\n        return \"hello\" end\nend\n"
    .. "class Dog(x : string) implements Greeter\n    function who(self : Dog) : string return self.x end\nend\n"
    .. "local g : Greeter = Dog(\"rex\")",
  "interface Greeter\n    default function greet(self : Greeter) : string\n        return \"hello\" end\nend\n"
    .. "class Dog(x : string) implements Greeter\n"
    .. "    function greet(self : Dog) : string return self.x end\n"
    .. "    function who(self : Dog) : string return self.x end\nend\n"
    .. "local g : Greeter = Dog(\"rex\")",
  -- interface v2: name-based ctor mandates (order-free)
  "interface Shape(name : string)\n    function area(self : Shape) : number\nend\n"
    .. "class Circle(x : number, name : string) implements Shape\n"
    .. "    function area(self : Circle) : number return 1 end\nend",
  "interface A(x : string) end\n"
    .. "class C(x : string, extra : number) implements A end",
  -- final classes
  "final class Seal(x : number)\n    function who(self : Seal) : string return \"s\" end\nend\n"
    .. "local s = Seal(1)\nlocal w : string = s:who()",
  "class A(x : number) end\nclass B(y : number) extends A(y) end",
  -- annotated declarations: Name : Type = value (typed globals + redeclaration checks)
  "android: number = 4\nlocal n : number = android",
  "android: number = 4\nandroid: number = 5",
  "local s = \"x\"\nprint(s:upper())",
  -- unknown is a dynamic quarantine: indexing and calling flow through as
  -- unknown (module objects from require etc.); concrete-type USES still guard
  "local x : unknown = 5\nlocal v = x.k\nlocal w : unknown = v",
  "local x : unknown = 5\nx()\nlocal w : unknown = x",
  "local f5 = function() : number, string\n    return 1, \"x\"\nend",
  "local f6 = function() : number\n    return 1\nend",
  "local f = function() : boolean, boolean\n    return select(1, true, false)\nend",
  -- deferred init (DFA): typed-uninitialized is legal — reads before a
  -- straight-line assignment error at the read site
  "local x : number\nx = 5\nlocal n : number = x",
  -- implicit self: class methods without an explicit self param get a typed one
  "class C(t : string)\n    function d() : string return self.t end\nend\nlocal c = C(\"s\")\nlocal x : string = c:d()",
  "local x : unknown? = nil\nif x ~= nil then\n    local v : unknown = x.k\nend",
  "print(nil)\nlocal s : string = tostring(nil)",
  "local container : table[string, unknown?] = {}\nfunction container.View(id : string) : table[string, unknown?]\n    return { id = id }\nend",

  -- access modifiers (SPEC: none/global/local/protected)
  "class Vault(secret : string)\n    local function peek(self : Vault) : string return self.secret end\n"
    .. "    function open(self : Vault) : string return self:peek() end\nend\n"
    .. "local v = Vault(\"gold\")\nlocal s : string = v:open()",
  "class Vault(secret : string)\n    protected function peek(self : Vault) : string return self.secret end\nend\n"
    .. "class Strong extends Vault(\"x\")\n    function steal(self : Strong) : string return self:peek() end\nend",
  "class Outer\n    local class Secret(x : number)\n        function v(self : Secret) : number return self.x end\n    end\n"
    .. "    function get(self : Outer) : number return Outer.Secret(9):v() end\nend\n"
    .. "local n : number = Outer():get()",
  -- `any` deprecation era: unknown brackets + type() proofs
  "local t : table[string, unknown] = { a = 1, b = \"x\" }\nlocal v = t.a",
  "local t : table[string, unknown] = { n = 5 }\nlocal v = t.n\nlocal s : string = tostring(v)",
  "local t : table[string, unknown] = { sub = { x = 1 } }\n"
    .. "local u = t.sub\nif type(u) == \"table\" then\n    print(u.x)\nend",
  "local t : table[string, unknown] = { n = 5 }\nlocal v = t.n\n"
    .. "if type(v) == \"number\" then\n    print(v + 1)\nend",
  "local m : table[string, unknown] = { a = 1 }\nfor k, v in pairs(m) do print(k) end",
  "local t : table[any] = { 1, \"x\" }",          -- legacy: legal, warns
  -- nested final/abstract class declarations
  "class Outer\n    final class Seal(x : number)\n        function v(self : Seal) : number return self.x end\n    end\nend",
  "class Outer\n    abstract class Base(x : number)\n        abstract function go(self : Base) : number\n    end\nend",
  -- qualified nested-class instantiation (Outer.Seal(...))
  "class Outer\n    final class Seal(x : number)\n        function v(self : Seal) : number return self.x end\n    end\nend\n"
    .. "local o = Outer.Seal(7)\nlocal n : number = o:v()",
  -- static qualified member calls (flat-dispatched, self explicit)
  "class Outer\n    class Inner(x : number)\n        function double(self : Inner) : number return self.x * 2 end\n    end\nend\n"
    .. "local inst = Outer.Inner(5)\nlocal n : number = Outer.Inner.double(inst)",
  -- flow narrowing: else-branch + typeof (locals and dotted fields)
  "local function f(x : number | string) : string\n"
    .. "    if type(x) == \"string\" then return x .. \"!\" end\n"
    .. "    return tostring(x)\nend",
  "class P(v : number | string)\n    function double(self : P) : number\n"
    .. "        if type(self.v) == \"number\" then return self.v + 1 end\n"
    .. "        return 0\n    end\nend",
  "local xs : table[number] = {}\nlocal s = xs[1]\nif s == nil then\n    print(\"none\")\nelse\n    print(s + 1)\nend",
  "class P(v : number?)\n    function f(self : P) : number\n"
    .. "        if self.v ~= nil then return self.v + 1 end\n"
    .. "        return 0\n    end\nend",
}

-- fix the any-echo case: needs `a` declared first
valid[15] = "local u : unknown = 1\nlocal n : number = tonumber(u)!!"

-- ---------------------------------------------------------------------------
-- INVALID: must raise a type error containing the fragment
-- ---------------------------------------------------------------------------
local invalid = {
  { "local x : string = 1",                    "cannot initialize" },
  { "local x : number = \"s\"",                "cannot initialize" },
  { "local x : number = 1\nx = \"s\"",         "cannot assign" },
  { "local x : number = 1\nx = nil",           "cannot assign" },          -- T? -> T
  { "y = 5",                                   "undefined variable" },
  { "local x : number = undefined_var",        "undefined variable" },
  { "local p : Player = nil",                  "unknown type" },
  { "local t : table = {}",                    "expected '['" },           -- parse-level, loud
  { "local t : table[string, number] = {}\nlocal n : number = t.k", "cannot initialize" },
  { "local t : table[string, number] = {}\nt.k = \"oops\"",         "cannot store" },
  { "local x = 1 + \"a\"",                     "needs numbers" },
  { "local x = \"a\" - \"b\"",                 "needs numbers" },
  { "local s : number = \"a\" .. \"b\"",       "cannot initialize" },      -- .. yields string
  { "print(x)",                                "undefined variable" },
  -- Step 3: call contract
  { "local f = function(x : number) : number return x end\nlocal n : number = f(\"s\")", "argument 1 type mismatch" },
  { "local f = function(x : number) : number return x end\nf(1, 2)", "too many arguments" },
  { "local f = function(x : number) : number return x end\nf()", "missing argument" },
  { "function g() : number end",               "all paths to return" },
  { "local bad = 5\nbad(1)",                   "calling a non-function value" },
  { "local x = ...",                           "outside a varargs function" },
  -- Step 4: stdlib
  { "local s = \"abc\"\nlocal n : number = s:len() + \"x\"", "needs numbers" },
  { "local s = \"abc\"\ns:sub(\"x\")",                  "argument 1 type mismatch" },
  { "local s = \"abc\"\ns:nope()",                        "no such member" },
  { "string.nope()",                           "no such member" },
  { "local t : table[string, number] = {}\nfor k, v in pairs(t) do local s2 : string = v end", "cannot initialize" },
  { "local t : table[string, number] = {}\nfor i, v in ipairs(t) do end", "requires an array table" },
  { "local t : table[string] = {}\nfor i, v, ghost in ipairs(t) do local n : string = ghost end", "cannot initialize" },
  -- unknown: out only to itself or any
  { "local x : unknown = 5\nlocal n : number = x", "cannot initialize" },
  { "local x : unknown = 5\nlocal n = x + 1", "needs numbers" },
  -- classes: field trust, rule 3, constructors, methods
  { "class Player(name : string?, id : number) function say(self : Player, msg : string) print(msg) end end\nlocal p : Player = Player(\"bob\", 42)\nlocal s : string = p.id", "cannot initialize" },
  { "class Player(name : string?, id : number) function say(self : Player, msg : string) print(msg) end end\nlocal p : Player = Player(\"bob\", 42)\nlocal s : string = p.zzz", "no such field" },
  { "class Player(name : string?, id : number) function say(self : Player, msg : string) print(msg) end end\nlocal p : Player = Player(\"bob\")", "expected 2 constructor arguments" },
  { "class Player(name : string?, id : number) function say(self : Player, msg : string) print(msg) end end\nlocal p : Player = Player(\"bob\", \"s\")", "constructor argument 'id' type mismatch" },
  { "class Player(name : string?, id : number) function say(self : Player, msg : string) print(msg) end end\nlocal p : Player = Player(\"bob\", 42)\np:fly()", "no such method" },
  { "class Player(name : string?, id : number) function say(self : Player, msg : string) print(msg) end end\nlocal p : Player = Player(\"bob\", 42)\np:say(42)", "argument 1 type mismatch" },
  { "interface Shape(name : string)\n    function area(self : Shape) : number\nend\nlocal s : Shape = Shape(\"x\")", "cannot be instantiated" },
  -- inheritance + rule 7 + super
  { "class Player(name : string?) function say(self : Player) end end\nclass A extends Player(\"\") override function fly(self : A) end end", "overrides nothing" },
  { "class Player(name : string?) function say(self : Player) end end\nclass A extends Player(\"\") function say(self : A) end end", "must be declared with 'override'" },
  { "class Player(name : string?) function say(self : Player) end end\nclass A extends Player(\"\") override function say(self : A) super.say() end end", "expects 1 arguments" },
  { "class L function f(self : L) super.f(self) end end", "has no superclass" },
  -- interfaces: satisfaction
  { "interface Shape(name : string)\n    function area(self : Shape) : number\nend\nclass Circle(x : number) implements Shape\nend", "does not implement" },
  { "interface Shape(name : string)\n    function area(self : Shape) : number\nend\nclass Circle(x : number, name : string) implements Shape\n    function area(self : Circle) : string return \"s\" end\nend", "incompatible return type" },
  { "interface Shape function area(self : Shape) : number return 1 end end", "cannot have bodies" },
  -- abstract classes
  { "abstract class A\n    abstract function f(self : A) print(1) end\nend", "abstract methods cannot have bodies" },
  { "class C abstract function f(self : C) end end",              "abstract members are only allowed in abstract classes" },
  { "interface I abstract function f(self : I) end end",          "abstract members are only allowed in abstract classes" },
  -- rule 2: self widening denied
  { "class Player(name : string?) function say(self : Player) end end\nclass A extends Player(\"\") override function say(self : A) end end\nclass Z extends A override function say(self : Player) end end", "incompatible self type" },
  -- call-ret propagation
  { "function get() : number, number return 1, 2 end\nfunction f2() : number, string return get() end", "return 2 type mismatch" },
  { "function get() : number return 1 end\nfunction f2() : number, string return get() end", "missing return value 2" },
  { "function f() : number, string return 1, \"a\" end\nlocal a, b = f()\nlocal n : number = b", "cannot initialize" },
  { "local f = function(x : number) : number return x end\nlocal n : number = f(\"s\")", "argument 1 type mismatch" },
  -- multi-return types
  { "local f = function() : string return 1 end",                 "return 1 type mismatch" },
  { "function g() : number return 1 end\nlocal s : string = g()", "cannot initialize" },
  { "function h() : number, string return 1, \"a\" end\nlocal s : string = h()", "cannot initialize" },
  { "function h() : number, string return 1 end",                 "missing return value 2" },
  -- null operators
  { "local x : number = 1\nprint(x!!)",                          "assertion on a non-nullable" },
  { "local x : number = 1\nprint(x ?: 0)",                       "elvis on a non-nullable" },
  { "class P(x : number) end\nlocal p : P? = P(1)\nprint(p?.nope)", "no such field" },
  { "class P(x : number) function get(self : P) : number return self.x end end\nlocal p : P? = P(1)\nprint(p?.get(9))", "too many arguments" },
  { "class Circle(r : number) function area(self : Circle) : number return 3 end end\n"
    .. "class Square(s : number) function area(self : Square) : number return 4 end end\n"
    .. "local shapes : table[Circle | Square] = { Circle(1), Square(1) }\nprint(shapes[1]:area())", "possibly-nil receiver" },
  { "class Circle(r : number) function area(self : Circle) : number return 3 end end\n"
    .. "class Square(s : number) function area(self : Square) : number return 4 end end\n"
    .. "local shapes : table[Circle | Square] = { Circle(1), Square(1) }\n"
    .. "local s = shapes[1]\nif s ~= nil then print(s:area(1)) end", "too many arguments" },
  -- container element strictness
  { "local xs : table[number] = {1, \"x\"}",                     "cannot initialize" },
  { "class Bag(items : table[number]) end\nlocal b = Bag({9, \"x\"})", "type mismatch" },
  -- class-name discipline
  { "local function f()\n    class Q(x : number) end\n    class Q(y : number) end\n    return Q(1)\nend", "duplicate class name" },
  { "local u : unknown = 1\nlocal n : number = u", "expected a compatible type" },
  -- DFA: indexing before any assignment compiles to indexing nil — the old
  -- checker blessed this and it crashed at runtime
  { "local cfg : table[string, unknown]\ncfg[\"k\"] = 1", "used before assignment" },
  { "local x : number\nprint(x)", "used before assignment" },
  { "local x : number\nif true then\n    x = 1\nend\nprint(x)", "used before assignment" },
  { "local t : table[string, unknown] = { n = 5 }\nlocal v = t.n\nprint(v + 1)", "needs numbers" },
  -- global redeclaration: globals are file-scoped single bindings, not
  -- last-wins overwrites (the export surface can't express two bindings)
  { "global counter = 1\nglobal counter = 2", "already declared in this file" },
  { "global function tick() : string return \"a\" end\n"
    .. "global function tick() : string return \"b\" end", "already declared in this file" },
  { "global function tick() : string return \"a\" end\nglobal tick = 5", "already declared in this file" },
  { "global print = 1", "already declared in this file" },
  { "local a : any = 1", "`any` is deprecated" },
  { "class A(x : number) end\nclass B extends A(0)\n    function f(self : B) : number return super.nope(self) end\nend", "no method" },
  -- interface v2: mandate + implements violations
  { "interface A(x : string) end\ninterface B(x : number) end\n"
    .. "class C(x : string) implements A, B end", "must accept" },
  { "interface A(x : string) end\ninterface B(x : number, y : number) end\n"
    .. "class C(x : string | number) implements A, B end", "needs a constructor parameter" },
  { "class Base(x : number) end\nclass C(x : number) implements Base end", "is not an interface" },
  { "interface I\n    function f(self : I)\nend\nclass D extends I end", "implemented, not extended" },
  -- default-method violations
  { "interface I\n    default function f(self : I) : number\nend", "requires a body" },
  { "class C\n    default function f(self : C) : number return 1 end\nend", "only allowed inside interfaces" },
  { "interface I\n    function f(self : I) : number\n        return 1\n    end\nend", "cannot have bodies" },
  -- final classes
  { "final class Seal(x : number) end\nclass Sub extends Seal end", "cannot extend final class" },
  { "class Outer\n    final class Seal(x : number) end\nend\nlocal o = Outer.Nope(1)", "no nested class or method 'Nope'" },
  -- annotated declarations
  { "android: number = \"x\"", "cannot initialize" },
  { "android: number = 4\nandroid = \"x\"", "cannot assign" },
  -- return arity: the signature is a contract in BOTH directions
  { "local f3 = function() : number\n    return 1, \"x\"\nend", "too many return values" },
  { "local f4 = function() : table[unknown, unknown?]\n    local t : table[unknown, unknown?] = {}\n    return t, 5\nend", "too many return values" },
  { "local f7 = function() : number, string\n    return 1\nend", "missing return value" },
  -- Kotlin alignment: an empty table literal has nothing to infer from
  { "local t = {}", "no inferable type" },
  { "local t = {}\nt.k = 1", "no inferable type" },
  -- the quarantine closed the last any-escape: bare locals are unknown
  { "local x", "needs a type or an initializer" },
  { "local x, y", "needs a type or an initializer" },
  -- dotted function declarations: function t.f(...) == t.f = function(...)
  { "function nope.View(x : number) : number return x end", "undefined variable" },
  { "local c : table[string, unknown?] = {}\nfunction c.View(x) : number return x end", "has no type" },
  { "local c : table[string, unknown?] = {}\nfunction c.View(x : number) : number return \"s\" end", "return 1 type mismatch" },
  { "local n = 5\nfunction n.View(x : number) : number return x end", "need a table or record base" },
  { "local c : table[string, number] = {}\nfunction c.View(x : number) : number return x end", "cannot assign the function" },
  { "local c : table[number, unknown?] = {}\nfunction c.View(x : number) : number return x end", "requires string keys" },
  -- nullability as a trait: unknown is non-nullable, unknown? invites nil
  { "local x : unknown = nil", "cannot initialize" },
  { "local x : unknown = 1\nx = nil", "types do not match" },
  { "local x : unknown? = 1\nlocal n : number = x", "cannot initialize" },
  { "class C(t : string)\n    function d() : string return self.nope end\nend", "no such field" },
  { "local f = function(...)\n    local n : number = select(1, ...)\nend", "cannot initialize" },
  { "local function f() : unknown\n    class Q(x : number) end\n    return Q\nend", "as a value" },
  { "android: number = 4\nandroid: string = \"s\"", "incompatible type" },
  -- access modifiers
  { "class Vault(secret : string)\n    local function peek(self : Vault) : string return self.secret end\nend\n"
    .. "local v = Vault(\"gold\")\nprint(v:peek())", "is local" },
  { "class Vault(secret : string)\n    local function peek(self : Vault) : string return self.secret end\nend\n"
    .. "class Strong extends Vault(\"x\")\n    function steal(self : Strong) : string return self:peek() end\nend", "is local" },
  { "class Vault(secret : string)\n    protected function peek(self : Vault) : string return self.secret end\nend\n"
    .. "local v = Vault(\"gold\")\nprint(v:peek())", "is protected" },
  { "class Outer\n    local class Secret(x : number) end\nend\nlocal s = Outer.Secret(1)", "is local" },
  -- super-argument contract (Java-style)
  { "class A(x : number) end\nclass B extends A end", "must pass constructor arguments" },
  { "class A(x : number, y : string) end\nclass B extends A(1) end", "expects 2 constructor argument(s), got 1" },
  { "class A end\nclass B extends A(1) end", "expects 0 constructor argument(s), got 1" },
  { "class A(x : number) end\nclass B extends A(\"s\") end", "super constructor argument 1 type mismatch" },
  -- narrowing soundness
  { "local function f(x : number | string) : string\n"
    .. "    if type(x) == \"number\" then return x .. \"!\" end\n"
    .. "    return \"\"\nend", "needs strings" },
  { "local function f(x : number | string) : number\n"
    .. "    if type(x) == \"number\" then return x end\n"
    .. "    return x + 1\nend", "needs numbers" },
  { "local xs : table[number] = {}\nlocal s = xs[1]\nif s ~= nil then\n    s = nil\n    print(s + 1)\nend", "needs numbers" },
  { "class P(v : number?)\n    function f(self : P) : number\n"
    .. "        if self.v ~= nil then\n            self.v = nil\n            return self.v + 1\n        end\n"
    .. "        return 0\n    end\nend", "needs numbers" },
}

-- ---------------------------------------------------------------------------
local function run_valid(src)
  local ok_t, toks = pcall(parser.tokenize, src)
  if not ok_t then failed = failed + 1
    print(("FAIL (lex):     %s"):format(src:gsub("\n", " | ")))
    return end
  local ok_p, nodes = pcall(parser.parse, toks)
  if not ok_p then failed = failed + 1
    print(("FAIL (parse):   %s"):format(src:gsub("\n", " | ")))
    return end
  local ok_c, err = pcall(Checker.check, nodes)
  if ok_c then
    passed = passed + 1
  else
    failed = failed + 1
    print(("FAIL (types):   %-44s -> %s"):format(src:gsub("\n", " | "), tostring(err):gsub("^.-: ", "")))
  end
end

local function run_invalid(src, fragment)
  local ok_t, toks = pcall(parser.tokenize, src)
  if not ok_t then
    -- lexer-level rejection counts (e.g. parse-loud cases) if the fragment matches
    if tostring(toks):find(fragment, 1, true) then passed = passed + 1
    else failed = failed + 1; print(("FAIL (lex msg): %s"):format(src)) end
    return end
  local ok_p, nodes = pcall(parser.parse, toks)
  if not ok_p then
    if tostring(nodes):find(fragment, 1, true) then passed = passed + 1
    else failed = failed + 1; print(("FAIL (parse msg): %s"):format(src)) end
    return end
  local ok_c, err = pcall(Checker.check, nodes)
  if not ok_c then
    local msg = tostring(err)
    if msg:find(fragment, 1, true) then
      passed = passed + 1
    else
      failed = failed + 1
      print(("FAIL (fragment): %-40s expected '%s', got '%s'")
        :format(src:gsub("\n", " | "), fragment, msg:gsub("^.-: ", "")))
    end
  else
    failed = failed + 1
    print(("FAIL (no error): %s — accepted but should fail on '%s'")
      :format(src:gsub("\n", " | "), fragment))
  end
end

for _, src in ipairs(valid) do run_valid(src) end
for _, case in ipairs(invalid) do run_invalid(case[1], case[2]) end

-- .hds header resolution: require("x") + x.hds in header_dirs declares the module
local header_cases = {
  { "local m = require(\"testmod\")\nlocal s : string = m.greet(\"hi\")", true },
  { "local m = require(\"testmod\")\nlocal t : table[unknown, unknown] = m.lookup(\"k\")", true },
  { "local m = require(\"testmod\")\nlocal n : number = m.tick()", true },
  { "local m = require(\"testmod\")\nlocal n : number = m.greet(\"hi\")", false },
  { "local m = require(\"testmod\")\nlocal s : string = m.greet(4)", false },
  { "local m = require(\"testmod\")\nm.nope()", false },
  { "local m = require(\"nosuchmod\")\nlocal v : unknown = m.anything(1)", true },
  { "local m = require(\"nosuchmod\")\nlocal n : number = m.anything()", false },
  -- Teal convention: .hds > .lua (inferred) > .luac/nothing (unknown boundary)
  { "local m = require(\"plainmod\")\nlocal v : unknown = m.alpha(\"x\")", true },
  { "local m = require(\"plainmod\")\nm.nope()", false },
  { "local m = require(\"plainmod\")\nlocal v : unknown = m.alpha()", false },
  { "local m = require(\"plainmod\")\nlocal n : number = m.alpha(\"x\")", false },
}
for _, case in ipairs(header_cases) do
  local ok, tree = pcall(parser.parse, parser.tokenize(case[1], "soleil"))
  if not ok then failed = failed + 1
    print(("FAIL (parse):  %s"):format(case[1]:gsub("\n", " | ")))
  else
    local ds = Checker.check_diagnostics(tree, { header_dirs = { "tests" } })
    if (#ds == 0) == case[2] then
      passed = passed + 1
    else
      failed = failed + 1
      print(("FAIL (headers): %s -> %s"):format(case[1]:gsub("\n", " | "),
        #ds > 0 and ds[1].message:gsub("\n", " ") or "accepted but should fail"))
    end
  end
end

print(string.rep("-", 52))
print(("passed: %d  failed: %d"):format(passed, failed))
if failed > 0 then os.exit(1) end
