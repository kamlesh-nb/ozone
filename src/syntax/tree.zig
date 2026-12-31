//! The tree: what the parser makes of a file, and what all stages up to the middle form work on.
//!
//! It says what was written and nothing about what it means. No loop is turned into another one, no `@os` block is left out,
//! and a number is still the text that stood in the source. Each node has its `Range`, so every later message can point to the
//! right place, and the names follow the rules of `docs/ozone.ebnf`.
//!
//! All nodes of a file live in one arena and are freed together. Texts point into the source.

const Range = @import("../source/files.zig").Range;

/// A word that the program chose, and where it stands.
pub const Name = struct { text: []const u8, at: Range };

pub const File = struct { items: []const TopItem };

// ---- What stands at the top of a file ----

pub const TopItem = struct {
    at: Range,
    /// The comment with `///` in front of it (V7f).
    description: ?Range = null,
    attributes: []const Attribute = &.{},
    is_public: bool = false,
    kind: Kind,

    pub const Kind = union(enum) {
        import: Import,
        /// `@os(..) { }` or `@arch(..) { }` around declarations.
        only: struct { target: Target, items: []const TopItem },
        function: Function,
        c_function: CFunction,
        structure: Struct,
        c_union: Union,
        enumeration: Enum,
        trait: Trait,
        component: Component,
        constant: Variable,
    };
};

pub const Import = struct {
    path: []const Name,
    what: union(enum) {
        /// `import std.mem;`
        module,
        /// `import * as m from std.mem;`
        module_as: Name,
        /// `import { List, Map as Table } from std.containers;`
        names: []const ImportName,
    },
};

pub const ImportName = struct { name: Name, as: ?Name };

pub const Attribute = struct { at: Range, name: Name, arguments: []const *Expression };

/// `@os(linux, darwin)` or `@arch(not aarch64)`: the systems or processors for which a block is meant.
pub const Target = struct {
    word: Word,
    excluded: bool,
    names: []const Name,

    pub const Word = enum { os, arch };
};

pub const Function = struct {
    signature: Signature,
    body: Block,
};

pub const Signature = struct {
    at: Range,
    is_async: bool,
    /// Can also be a word of the language, as in `fn delete(..)` (F8a).
    name: Name,
    type_parameters: []const Name,
    parameters: []const Parameter,
    result: ?*Type,
    bounds: []const Bound,
};

pub const Parameter = struct { name: Name, type: *Type, default: ?*Expression };

/// `where T: Equal + Hash`
pub const Bound = struct { name: Name, traits: []const NamedType };

/// `extern("c") fn printf(format: string, ...): int;`
pub const CFunction = struct {
    /// The name of the library, with its quotes.
    library: Name,
    name: Name,
    parameters: []const Parameter,
    /// Whether `...` stands behind the parameters, for a function that takes any number of arguments (FF2).
    takes_more: bool,
    result: ?*Type,
};

pub const Struct = struct {
    name: Name,
    type_parameters: []const Name,
    traits: []const NamedType,
    /// What stands behind its `where` (N3a).
    bounds: []const Bound,
    members: []const Member,
};

pub const Member = struct {
    at: Range,
    description: ?Range = null,
    attributes: []const Attribute = &.{},
    kind: union(enum) {
        field: Field,
        constructor: Constructor,
        destructor: Block,
        method: Method,
    },
};

/// With `is_read_only`, only the functions of its struct give it another value (S9).
pub const Field = struct { name: Name, type: *Type, default: ?*Expression, is_read_only: bool = false };
pub const Constructor = struct { parameters: []const Parameter, result: ?*Type, body: Block };
pub const Method = struct { is_public: bool, function: Function };

/// `union`, for the layouts of C. All its members are fields.
pub const Union = struct { name: Name, fields: []const Member };

/// `enum` and `exception`, which differ in little more than their first word.
pub const Enum = struct {
    is_exception: bool,
    name: Name,
    type_parameters: []const Name,
    traits: []const NamedType,
    cases: []const Case,
    /// Only methods.
    methods: []const Member,
};

pub const Case = struct {
    at: Range,
    description: ?Range,
    attributes: []const Attribute,
    name: Name,
    /// What the case carries, as in `Circle(radius: int)`.
    carries: []const Parameter,
    /// A number or a text, as in `Low = 1`.
    value: ?*Expression,
};

pub const Trait = struct {
    name: Name,
    type_parameters: []const Name,
    functions: []const TraitFunction,
};

pub const TraitFunction = struct { description: ?Range, signature: Signature, body: ?Block };

pub const Component = struct {
    name: Name,
    parameters: []const Parameter,
    /// `...rest`
    rest: ?Name,
    body: Block,
};

// ---- Types ----

pub const Type = struct {
    at: Range,
    kind: union(enum) {
        named: NamedType,
        /// `*User`
        pointer: NamedType,
        /// `?User`
        optional: *Type,
        /// `ShopException!User`
        failing: struct { exception: *Type, value: *Type },
        /// `int[4]`, or `int[SIZE]` with a constant
        array: struct { element: *Type, length: Name },
        /// `async (int) -> int`
        function: struct { is_async: bool, parameters: []const *Type, result: *Type },
        /// `(..)`, which only holds something together
        group: *Type,
    },
};

/// `shop.Cart<int>`
pub const NamedType = struct { at: Range, path: []const Name, arguments: []const *Type };

// ---- Statements ----

pub const Block = struct { at: Range, statements: []const *Statement };

pub const Statement = struct {
    at: Range,
    kind: union(enum) {
        block: Block,
        variable: Variable,
        condition: struct { value: *Expression, then: *Statement, otherwise: ?*Statement },
        repeat: While,
        each: ForEach,
        count: ForCount,
        choice: Switch,
        attempt: struct { block: Block, name: Name, handler: Block },
        later: struct { only_after_exception: bool, action: *Statement },
        delete: *Expression,
        leave: Leave,
        /// `@os(..) { }` or `@arch(..) { }`.
        only: struct { target: Target, block: Block },
        assignment: Assignment,
        expression: *Expression,
        /// Markup without a `;`, which becomes a part of the page around it.
        markup: *Markup,
    },
};

pub const Variable = struct { is_constant: bool, name: Name, type: ?*Type, value: *Expression };
/// `while (let name = value)` has a name, `while (value)` has none.
pub const While = struct { name: ?Name, value: *Expression, body: *Statement };
/// `for (x in xs)`, `for ((key, value) in map)`, and `for (i in 0..5)` with an `until`.
pub const ForEach = struct {
    first: Name,
    second: ?Name,
    from: *Expression,
    until: ?*Expression,
    with_last: bool,
    body: *Statement,
};
/// `for (let i = 0; i < 5; i += 1)`. Each of the three parts can be missing.
pub const ForCount = struct { start: ?*Statement, condition: ?*Expression, step: ?*Statement, body: *Statement };
pub const Switch = struct { value: *Expression, choices: []const Choice, default: ?Block };
pub const Choice = struct { at: Range, values: []const *Expression, guard: ?*Expression, body: Block };
pub const Assignment = struct { target: *Expression, sign: Sign, value: *Expression };

/// The ways to leave a function or a round of a loop. They can also stand behind `??` and `catch`.
pub const Leave = struct {
    at: Range,
    kind: union(enum) { result: ?*Expression, stop, next },
};

// ---- Expressions ----

pub const Expression = struct {
    at: Range,
    kind: union(enum) {
        /// The text of the source. Its value is worked out where the type is known.
        number: []const u8,
        /// With its quotes, and with `\n` still as two characters.
        character: []const u8,
        /// The same for a text between `"`.
        text: []const u8,
        truth: bool,
        missing,
        name: []const u8,
        template: Template,
        closure: Closure,
        choice: struct { condition: *Expression, then: *Expression, otherwise: *Expression },
        /// `new User("Ada")` or `new Point { x: 1 }`
        make: struct { type: NamedType, content: Content },
        /// `Point { x: 1 }`
        fields: struct { of: Made, values: []const FieldValue },
        /// `(..)`, kept because `(a ?? b) || c` is allowed and `a ?? b || c` is not.
        group: *Expression,
        array: []const *Expression,
        /// `[0; 512]`
        filled: struct { value: *Expression, count: *Expression },
        /// `@name(..)` as a value
        attribute: Attribute,
        markup: *Markup,
        call: struct { function: *Expression, arguments: []const *Expression },
        /// `parse<int>`, always followed by `(`, `{` or `.`
        with_types: struct { of: *Expression, types: []const *Type },
        element: struct { of: *Expression, position: *Expression },
        /// `a.name`, or `a?.name` if `optional`
        member: struct { of: *Expression, name: Name, optional: bool },
        cast: struct { value: *Expression, type: *Type },
        before: struct { sign: Before, value: *Expression },
        between: struct { sign: Sign, left: *Expression, right: *Expression },
        /// `a ?? b`
        fallback: struct { value: *Expression, otherwise: Otherwise },
        /// `a catch (e) b`
        caught: struct { value: *Expression, name: ?Name, otherwise: Otherwise },
    },
};

pub const Content = union(enum) { arguments: []const *Expression, fields: []const FieldValue };
/// What stands in front of `{ x: 1 }`: nearly always a type. Behind an expression such as `list[0].make<int>` it is a value.
pub const Made = union(enum) { type: NamedType, value: *Expression };
pub const FieldValue = struct { name: Name, value: *Expression };
pub const Otherwise = union(enum) { leave: Leave, value: *Expression };

pub const Template = struct {
    /// Whether `sql` stands in front of it.
    is_sql: bool,
    parts: []const Part,

    pub const Part = union(enum) { text: []const u8, value: *Expression };
};

pub const Closure = struct {
    is_async: bool,
    parameters: []const ClosureName,
    body: union(enum) { block: Block, value: *Expression },
};

pub const ClosureName = struct { name: Name, type: ?*Type };

/// What stands in front of a value.
pub const Before = enum { @"try", await, spawn, @"-", @"!", @"~" };

/// What stands between two values. An assignment uses the same signs: `a += 1` has the sign `+`, and `a = 1` the sign `=`.
pub const Sign = enum { @"=", @"||", @"&&", @"|", @"^", @"&", @"==", @"!=", @"<", @">", @"<=", @">=", @"<<", @">>", @"+", @"-", @"*", @"/", @"%" };

// ---- Markup ----

pub const Markup = struct {
    at: Range,
    /// The name of the element or component, or null for `<>`.
    tag: ?Name,
    properties: []const Property,
    children: []const Child,
};

pub const Property = union(enum) {
    /// `disabled`
    alone: Name,
    /// `class="wide"`, the text with its quotes
    text: struct { name: Name, text: []const u8 },
    /// `value={name}`
    value: struct { name: Name, value: *Expression },
    /// `{rest}`
    all: *Expression,
};

pub const Child = union(enum) {
    /// The text between two tags, exactly as it was written.
    text: []const u8,
    markup: *Markup,
    /// `{name}`
    value: *Expression,
    /// `{for (x in xs) { }}`, and the same with `if`, `while` and `switch`
    statement: *Statement,
};
