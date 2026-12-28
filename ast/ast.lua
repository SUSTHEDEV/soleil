-- ast/ast.lua
local AST = {}

-- Statements
function AST.LocalDeclaration(names, values, declaration_type)
    return {
        type = "LocalDeclaration",
        names = names,              -- list of Identifier nodes
        values = values,            -- list of expression nodes (empty = plain declaration)
        declaration_type = declaration_type
    }
end

function AST.GlobalDeclaration(names, values, declaration_type)
    return {
        type = "GlobalDeclaration",
        names = names,              -- list of Identifier nodes
        values = values,            -- list of expression nodes (empty = plain declaration)
        declaration_type = declaration_type
    }
end

function AST.Annotation(decorator_name, decorator_args, stmt)
    return {
        type = "Annotation",
        decorator_name = decorator_name,
        decorator_args = decorator_args,
        stmt = stmt
    }
end

function AST.Assignment(variables, values, value_type)
    return {
        type = "Assignment",
        variables = variables,
        values = values,
        value_type = value_type
    }
end

function AST.FunctionDeclaration(name, parameters, body, return_types, abstract, overrides)
    return {
        type = "FunctionDeclaration",
        name = name,
        parameters = parameters,
        body = body,
        return_types = return_types,   -- type node or nil (untyped)
        abstract = abstract, -- for abstract methods in classes
        overrides = overrides or false -- for method overrides in classes
    }
end

function AST.IfStatement(condition, thenBlock, elseBlock)
    return {
        type = "IfStatement",
        condition = condition,
        thenBlock = thenBlock,
        elseBlock = elseBlock
    }
end

function AST.WhileLoop(condition, body)
    return {
        type = "WhileLoop",
        condition = condition,
        body = body
    }
end

function AST.ForLoop(variable, start, finish, step, body)
    return {
        type = "ForLoop",
        variable = variable,
        start = start,
        finish = finish,
        step = step,
        body = body
    }
end

function AST.ForInLoop(variables, iterators, body)
    return {
        type = "ForInLoop",
        variables = variables,   -- {Identifier(i), Identifier(v)} — list, 1+
        iterators = iterators,   -- {FunctionCall(ipairs, {t})} — expression list
        body = body
    }
end

function AST.RepeatLoop(body, condition)
    return {
        type = "RepeatLoop",
        body = body,
        condition = condition
    }
end

function AST.ReturnStatement(values)
    return {
        type = "ReturnStatement",
        values = values
    }
end

function AST.BreakStatement()
    return {
        type = "BreakStatement"
    }
end

function AST.Block(statements)
    return {
        type = "Block",
        statements = statements
    }
end

-- Expressions
function AST.BinaryOp(left, operator, right)
    return {
        type = "BinaryOp",
        operator = operator,
        left = left,
        right = right
    }
end

function AST.UnaryOp(operator, operand)
    return {
        type = "UnaryOp",
        operator = operator,
        operand = operand
    }
end

function AST.FunctionCall(func, arguments, return_type)
    return {
        type = "FunctionCall",
        func = func,
        arguments = arguments,
        return_type = return_type
    }
end

function AST.SuperCall(method_name, arguments)
    return {
        type = "SuperCall",
        method_name = method_name,   -- Identifier
        arguments = arguments        -- {expression...} — self is explicit per rule 8
    }
end

function AST.TableConstruction(fields)
    return {
        type = "TableConstruction",
        fields = fields
    }
end

function AST.TableIndex(table, index)
    return {
        type = "TableIndex",
        table = table,
        index = index
    }
end

function AST.TableField(name, value)
    return {
        type = "TableField",
        name = name,
        value = value
    }
end

-- Literals
function AST.Number(value)
    return {
        type = "Number",
        value = value
    }
end

function AST.String(value)
    return {
        type = "String",
        value = value
    }
end

function AST.Boolean(value)
    return {
        type = "Boolean",
        value = value
    }
end

function AST.Nil()
    return {
        type = "Nil"
    }
end

function AST.Identifier(name)
    return {
        type = "Identifier",
        name = name
    }
end

function AST.VarArgs()
    return {
        type = "VarArgs"
    }
end

function AST.Type(type_name, nullable)
    return {
        type = "Type",
        type_name = type_name,
        nullable = nullable
    }
end

function AST.UnionType(type_table)
    return {
        type = "UnionType",
        types = type_table
    }
end

function AST.TableType(form, key_type, value_type)
    return {
        type = "TableType",
        form = form, -- array (table) / map (dictionary) / any (heterogeneous)
        key = key_type,
        value = value_type
    }
end

function AST.MethodCall(object, method_name, arguments)
    return {
        type = "MethodCall",
        object = object,
        method_name = method_name,
        arguments = arguments
    }
end

function AST.Param(name, param_type)
    return {
        type = "Param",
        name = name,              -- Identifier
        param_type = param_type   -- type node or nil (untyped)
    }
end

function AST.ClassDeclaration(name, params, body, abstract, singleton, class_type, extends_name, extends_args, implements_list)
    return {
        type = "ClassDeclaration",
        name = name,              -- Identifier
        params = params,           -- list of Param nodes
        body = body,               -- Block
        abstract = abstract,
        singleton = singleton,
        class_type = class_type, -- "class" | "interface" | "data"
        extends_name = extends_name,   -- Identifier or nil
        extends_args = extends_args,   -- {expression...} or nil
        implements_list = implements_list,  -- {Identifier...} or nil: implemented interfaces
    }
end

function AST.SafeAccess(object, access)      -- p?.x / p?.m(args) / p?.[k]
    return {
        type = "SafeAccess",
        object = object,                     -- the (possibly-nil) receiver
        access = access                      -- downstream TableIndex/MethodCall whose
    }                                        --   receiver field IS `object`
end

function AST.Elvis(left, right)              -- a ?: b
    return {
        type = "Elvis",
        left = left,
        right = right
    }
end

function AST.Paren(expr)                     -- (expr): truncates multi-returns
    return {
        type = "Paren",
        expr = expr
    }
end

function AST.FunctionType(params, rets, varargs)
    return {
        type = "FunctionType",
        params = params,     -- {type node...} — the fixed param prefix
        rets = rets,         -- {type node...} — ALWAYS a list: (T) one, (A, B) 2+, () void
        varargs = varargs or false   -- trailing '...' in the param list — tail is unknown
    }
end

function AST.NotNullAssertion(operand)       -- p!!
    return {
        type = "NotNullAssertion",
        operand = operand
    }
end

return AST