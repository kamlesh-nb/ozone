//! What the files declare and import: the first half of the stage for names.
//!
//! The modules come in, and a list of everything goes out that has a name at the top of a file, each with a number that all later stages use. Beside it stands,
//! for each module, which names are known in it. This happens before any function is looked at, because functions and types can stand in any order (P4, F2).
//! `scopes.zig` then uses both to find out what the names inside of the functions mean.

const std = @import("std");
const files = @import("../source/files.zig");
const messages = @import("../source/messages.zig");
const tree = @import("../syntax/tree.zig");
const systems = @import("systems.zig");
const modules = @import("modules.zig");
const similar = @import("similar.zig");
const traits = @import("traits.zig");
const Growing = @import("growing.zig").Growing;
const Type = @import("../types/table.zig").Type;

/// One name at the top of a file.
pub const Declaration = struct {
    name: tree.Name,
    kind: Kind,
    module: modules.Id,
    /// Whether other files can use it (X4).
    is_public: bool = false,
    /// Its name in messages, and in the finished program. It has the path of its module in front of it if another type has the same name.
    full: []const u8 = "",
    /// For a struct, the traits behind its `impl`.
    traits: []const Id = &.{},
    /// For a struct or an enum with type parameters, the type that stands for each of them in it. In what the program has written, this is a
    /// `parameter` of its own, and in a copy for `Box<int>` it is the `int` (see `copies.zig`).
    given: []const Type = &.{},
    /// For such a copy, the declaration from which it was made.
    like: ?Id = null,
    /// What its `where` asks of its type parameters (N3a). A copy has the same.
    wants: []const traits.Want = &.{},

    pub const Kind = union(enum) {
        function: FunctionId,
        constant: *const tree.Variable,
        structure: *const tree.Struct,
        /// An enum or an exception.
        enumeration: *const tree.Enum,
        trait: *const tree.Trait,
        /// A union: a name that is a type, and that is not built yet.
        type,
        /// A type parameter, such as the `T` of `struct Box<T>`, seen from inside. It is a type about which nobody knows anything.
        parameter,
        /// Something else with a name that this compiler cannot translate yet: a component. An array has such an entry too, so that the numbers of its type
        /// and of its declaration are the same.
        other,
    };
};

/// The number of a declaration: its position in `Declarations.all`.
pub const Id = u32;

/// Something with a body of its own: a function, a method, an `init` or a `deinit`. The later stages treat them alike.
pub const Function = struct {
    /// For an `init` and a `deinit`, this is the word itself.
    name: tree.Name,
    kind: enum { free, method, init, deinit },
    /// The struct, enum or trait to which it belongs. Null for a function at the top of the file.
    owner: ?Id,
    /// The names in `<..>` behind its name. They are types in it, and `given` has the type for each of them, as in `Declaration`.
    type_parameters: []const tree.Name,
    given: []const Type = &.{},
    /// For a copy, the function that the program has written.
    like: ?FunctionId = null,
    /// As they are written. A method has its `self` here, and an `init` or `deinit` has none, although it can use one.
    parameters: []const tree.Parameter,
    result: ?*const tree.Type,
    /// What stands behind its `where`, and what that means, as in `Declaration`. It can be about a type parameter of its struct as well (N3b).
    bounds: []const tree.Bound = &.{},
    wants: []const traits.Want = &.{},
    /// Whether it is a method of a copy such as `Pair<Door>` whose `where` does not hold for a `Door`. Nobody can call it, and it has no body then.
    is_left_out: bool = false,
    body: tree.Block,
    /// The declaration of a C function (13.3). It has no body, and is called like every other function.
    c: ?*const tree.CFunction = null,
    module: modules.Id,
    /// Whether other files can call it, which only matters for a method: the others have a declaration that says it.
    is_public: bool = false,
    /// What it has to do with a function of a trait. Null for all others, also for one that a struct writes for its trait.
    part: ?traits.Part = null,

    /// Whether it is only there so that others know its types: it has no body, and nobody has to look for one.
    pub fn isWithoutBody(function: Function) bool {
        return function.c != null or function.is_left_out or if (function.part) |part| part.role == .open or part.role == .wanted or part.role == .known else false;
    }

    /// Whether `self` is a variable that nobody has written (S7).
    pub fn hasOwnSelf(function: Function) bool {
        return function.kind == .init or function.kind == .deinit;
    }

    /// Whether it is called on an object: `counter.up()`.
    pub fn usesObject(function: Function) bool {
        return function.kind == .method and function.parameters.len > 0 and std.mem.eql(u8, function.parameters[0].name.text, "self");
    }
};

/// The number of a function: its position in `Declarations.functions`.
pub const FunctionId = u32;

pub const Language = struct {
    equal: Id,
    order: Id,
    hash: Id,
    copy: Id,

    pub fn has(language: Language, id: Id) bool {
        return id == language.equal or id == language.order or id == language.hash or id == language.copy;
    }
};

pub const Declarations = struct {
    all: []const Declaration,
    functions: []const Function,
    /// The lists behind `all` and `functions`, which grow with each copy that `copies.zig` makes.
    all_list: Growing(Declaration),
    function_list: Growing(Function),
    /// For each module, the names that are known in it: what it declares, and what it imports.
    names: []const Names,
    /// For each module, what others can import from it: what is `pub` there, and what it passes on (X5).
    offered: []const Names,
    modules: modules.Modules,
    /// The function with which the program begins, or null if there is a message about it.
    main: ?FunctionId,
    /// The trait `Exception` of the library. As a type, it stands for the exceptions of the program, whichever it is (R11).
    exception: Id,
    /// The four traits that the language itself uses (N6).
    language: Language,

    /// Whether a type is a type parameter, also with a `*` or a `?`.
    pub fn isParameter(declared: *const Declarations, kind: Type) bool {
        const id = kind.bare().declaration() orelse kind.bare().enumeration() orelse return false;
        return declared.all[id].kind == .parameter;
    }

    /// Whether a declaration is an exception of the program.
    pub fn isException(declared: *const Declarations, id: Id) bool {
        return id < declared.all.len and declared.all[id].kind == .enumeration and declared.all[id].kind.enumeration.is_exception;
    }
};

/// The names of a module, in the order in which they were declared. If a name is there twice, it leads to the first one.
pub const Names = std.StringArrayHashMapUnmanaged(Name);

pub const Name = struct {
    means: Meaning,
    /// Where it became known in this module.
    at: files.Range,
    /// The module from which it was imported. Null if it is declared here, or if it is a module itself.
    from: ?modules.Id = null,

    /// `nothing` is a name with a message about it.
    pub const Meaning = union(enum) { declaration: Id, module: modules.Id, nothing };
};

/// Collects the declarations of all modules. It reports names that are declared twice (F3, X3), what an import does not find in its module (E0204, E0205), a missing
/// or wrong `main` (P1), an exception without `impl Exception` (R1) or with another name than one (R1a), and each kind of declaration that is not built yet.
pub fn collect(arena: std.mem.Allocator, all: modules.Modules, faults: *messages.List) error{OutOfMemory}!Declarations {
    const names = try arena.alloc(Names, all.all.len);
    @memset(names, .empty);
    const offered = try arena.alloc(Names, all.all.len);
    @memset(offered, .empty);
    var collector: Collector = .{ .arena = arena, .modules = all, .source = all.sources, .faults = faults, .names = names, .offered = offered };
    for (all.all, 0..) |module, id| {
        collector.module = @intCast(id);
        for (module.file.items) |*one| try collector.item(one);
    }
    // What a module passes on has to be known before others import it.
    for (all.in_order) |id| {
        collector.module = id;
        try collector.imports(all.all[id].file.items);
    }
    const exception = names[all.exception.?].get("Exception").?.means.declaration;
    const known = &offered[all.traits.?];
    const language: Language = .{ .equal = known.get("Equal").?.means.declaration, .order = known.get("Order").?.means.declaration, .hash = known.get("Hash").?.means.declaration, .copy = known.get("Copy").?.means.declaration };
    collector.copy = language.copy;
    try collector.giveTraits(exception);
    const main = try collector.findMain();
    try collector.fullNames();
    return .{ .all = collector.all.items, .functions = collector.functions.items, .all_list = collector.all, .function_list = collector.functions, .names = names, .offered = offered, .modules = all, .main = main, .exception = exception, .language = language };
}

pub const Collector = struct {
    /// The trait `Copy`.
    copy: ?Id = null,
    arena: std.mem.Allocator,
    source: files.Sources,
    faults: *messages.List,
    modules: modules.Modules,
    all: Growing(Declaration) = .{},
    functions: Growing(Function) = .{},
    names: []Names,
    offered: []Names,
    /// The module that is being read, and whether the declaration has a `pub`.
    module: modules.Id = 0,
    is_public: bool = false,

    fn item(collector: *Collector, one: *const tree.TopItem) error{OutOfMemory}!void {
        for (one.attributes) |attribute| try collector.notBuilt(attribute.name.at, "the attribute `@{s}`", .{attribute.name.text});
        collector.is_public = one.is_public;
        switch (one.kind) {
            .function => |inner| {
                const id = try collector.function(inner, .free, null);
                try collector.declare(inner.signature.name, .{ .function = id });
            },
            .constant => |*constant| try collector.declare(constant.name, .{ .constant = constant }),
            .structure => |*structure| {
                try collector.declare(structure.name, .{ .structure = structure });
                const id: Id = @intCast(collector.all.items.len - 1);
                const given = try collector.typeParameters(structure.type_parameters, .object);
                collector.all.items[id].given = given;
                try collector.members(structure, id);
            },
            .c_union => |c_union| {
                try collector.declare(c_union.name, .type);
                try collector.notBuilt(c_union.name.at, "a `union`", .{});
            },
            .enumeration => |*enumeration| {
                try collector.declare(enumeration.name, .{ .enumeration = enumeration });
                const id: Id = @intCast(collector.all.items.len - 1);
                const given = try collector.typeParameters(enumeration.type_parameters, .value);
                collector.all.items[id].given = given;
                try collector.cases(enumeration, id);
            },
            .trait => |*trait| {
                try collector.declare(trait.name, .{ .trait = trait });
                const id: Id = @intCast(collector.all.items.len - 1);
                const given = try collector.typeParameters(trait.type_parameters, .object);
                collector.all.items[id].given = given;
                for (trait.functions) |inner| {
                    try collector.isBuilt(inner.signature);
                    if (inner.signature.type_parameters.len > 0) try collector.notBuilt(inner.signature.type_parameters[0].at, "type parameters", .{});
                }
                try traits.collect(collector.arena, collector.faults, trait, id, collector.module, &collector.functions);
            },
            .component => |component| {
                try collector.declare(component.name, .other);
                try collector.notBuilt(component.name.at, "components", .{});
            },
            .c_function => |*one_function| {
                if (one_function.library.text.len == 2) try collector.faults.add(.no_library, one_function.library.at, "the library has no name", .{}, "write `extern(\"c\")` for the C library");
                const nothing: tree.Block = .{ .at = one_function.name.at, .statements = &.{} };
                const id = try collector.add(.{ .name = one_function.name, .kind = .free, .owner = null, .type_parameters = &.{}, .parameters = one_function.parameters, .result = one_function.result, .body = nothing, .c = one_function, .module = collector.module });
                try collector.declare(one_function.name, .{ .function = id });
            },
            // Only `imports` can say what they mean, once all modules are read.
            .import => {},
            // The names of other systems do not exist, so two blocks can have the same ones (X13, AB16).
            .only => |only| if (systems.unknown(only.target)) |name| {
                try collector.faults.add(.unknown_target, name.at, "there is no {s} `{s}`", .{ if (only.target.word == .os) "system" else "processor", name.text }, systems.known(only.target.word));
            } else if (systems.counts(only.target)) for (only.items) |*inner| try collector.item(inner),
        }
    }

    /// Gives a function or method its number.
    fn function(collector: *Collector, one: tree.Function, kind: @FieldType(Function, "kind"), owner: ?Id) !FunctionId {
        const signature = one.signature;
        if (signature.is_async) try collector.notBuilt(signature.name.at, "`async` functions", .{});
        const given = try collector.typeParameters(signature.type_parameters, .object);
        const around: []const tree.Name = if (owner) |id| switch (collector.all.items[id].kind) {
            .structure => |structure| structure.type_parameters,
            .enumeration => |enumeration| enumeration.type_parameters,
            else => &.{},
        } else &.{};
        for (signature.type_parameters) |name| for (around) |other| if (std.mem.eql(u8, other.text, name.text)) {
            try collector.faults.add(.declared_twice, name.at, "`{s}` is already a type parameter of `{s}`", .{ name.text, collector.all.items[owner.?].name.text }, "choose another name, or leave it out if the same type is meant");
        };
        return collector.add(.{ .name = signature.name, .kind = kind, .owner = owner, .type_parameters = signature.type_parameters, .given = given, .parameters = signature.parameters, .result = signature.result, .bounds = signature.bounds, .body = one.body, .module = collector.module, .is_public = collector.is_public });
    }

    /// The same for a function of a trait, which cannot do everything yet that others can.
    fn isBuilt(collector: *Collector, signature: tree.Signature) !void {
        if (signature.is_async) try collector.notBuilt(signature.name.at, "`async` functions", .{});
        if (signature.bounds.len > 0) try collector.notBuilt(signature.bounds[0].name.at, "`where` at a function of a trait", .{});
    }

    /// Gives each type parameter a type of its own. That of a struct or a function counts as an object from `new`, which is the most that a type can ask
    /// for: it has to end, and nobody can copy it. An enum carries only values (G8), so its `T` is one.
    fn typeParameters(collector: *Collector, names: []const tree.Name, what: enum { object, value }) ![]const Type {
        const all = try collector.arena.alloc(Type, names.len);
        for (names, all, 0..) |name, *made, position| {
            for (names[0..position]) |other| if (std.mem.eql(u8, other.text, name.text)) {
                try collector.faults.add(.declared_twice, name.at, "`{s}` stands here twice", .{name.text}, "choose another name for one of them");
            };
            const id: Id = @intCast(collector.all.items.len);
            made.* = if (what == .value) .enumerated(id) else Type.declared(id).withStar();
            try collector.all.append(collector.arena, .{ .name = name, .kind = .parameter, .module = collector.module, .full = name.text });
        }
        return all;
    }

    /// Gives each struct the functions of its traits. This has to wait for the imports, as a trait can come from another module.
    fn giveTraits(collector: *Collector, exception: Id) !void {
        for (collector.all.items, 0..) |one, id| {
            // An exception has its one trait also if it forgot to say so, which has a message (R1).
            if (one.kind == .enumeration and one.kind.enumeration.is_exception) {
                const trait = collector.all.items[exception];
                try traits.give(collector.arena, one.kind.enumeration.methods, @intCast(id), trait.kind.trait, exception, trait.module, &collector.functions);
            }
            if (one.kind == .structure) try collector.traitsFor(@intCast(id));
        }
        try traits.collectWants(collector, exception);
    }

    /// The same for one struct, which can also be a copy.
    pub fn traitsFor(collector: *Collector, id: Id) !void {
        const one = &collector.all.items[id];
        var seen: std.ArrayList(Id) = .empty;
        for (one.kind.structure.traits) |named| {
            const found = traits.behind(collector, one.module, named) orelse continue;
            // Nobody writes it, and `scopes.zig` has the message (N6).
            if (found == collector.copy) continue;
            if (std.mem.indexOfScalar(Id, seen.items, found) != null) {
                try collector.faults.add(.declared_twice, named.at, "`{s}` stands here twice", .{collector.all.items[found].name.text}, if (collector.all.items[found].given.len > 0) "a struct has a trait only once, whatever stands between `<` and `>`" else "remove one of them");
                continue;
            }
            try seen.append(collector.arena, found);
            const trait = collector.all.items[found];
            // `types/trait_types.zig` gives it the functions of `Source<int>`.
            if (trait.given.len > 0) continue;
            try traits.give(collector.arena, one.kind.structure.members, id, trait.kind.trait, found, trait.module, &collector.functions);
        }
        var count: usize = 0;
        for (seen.items) |found| if (collector.all.items[found].given.len == 0) {
            seen.items[count] = found;
            count += 1;
        };
        one.traits = seen.items[0..count];
    }

    /// Everything else in `one` is known by now.
    fn add(collector: *Collector, one: Function) !FunctionId {
        try collector.functions.append(collector.arena, one);
        return @intCast(collector.functions.items.len - 1);
    }

    /// Collects what has a body in a struct. Its fields and the names of its methods are a matter for `types/structs.zig`.
    pub fn members(collector: *Collector, structure: *const tree.Struct, id: Id) !void {
        for (structure.members) |member| {
            for (member.attributes) |attribute| try collector.notBuilt(attribute.name.at, "the attribute `@{s}`", .{attribute.name.text});
            switch (member.kind) {
                .field => {},
                .method => |method| {
                    const name = method.function.signature.name;
                    if (std.mem.eql(u8, name.text, "init") or std.mem.eql(u8, name.text, "deinit")) {
                        try collector.faults.add(.wrong_init, name.at, "`{s}` is no method, and stands without `fn`", .{name.text}, if (name.text[0] == 'i') "write `init(..) { }`" else "write `deinit() { }`");
                    }
                    collector.is_public = method.is_public;
                    _ = try collector.function(method.function, .method, id);
                },
                .constructor => |constructor| {
                    // It has its `self` already, so a written one is left out after its message.
                    var parameters: std.ArrayList(tree.Parameter) = .empty;
                    for (constructor.parameters) |parameter| {
                        if (std.mem.eql(u8, parameter.name.text, "self")) {
                            try collector.faults.add(.wrong_init, parameter.name.at, "`self` is not written in the brackets of `init`", .{}, "remove it; `init` can use `self` all the same");
                        } else try parameters.append(collector.arena, parameter);
                    }
                    const name = collector.word(member.at, "init");
                    _ = try collector.add(.{ .name = name, .kind = .init, .owner = id, .type_parameters = &.{}, .parameters = parameters.items, .result = constructor.result, .body = constructor.body, .module = collector.module });
                },
                .destructor => |body| {
                    const name = collector.word(member.at, "deinit");
                    _ = try collector.add(.{ .name = name, .kind = .deinit, .owner = id, .type_parameters = &.{}, .parameters = &.{}, .result = null, .body = body, .module = collector.module });
                },
            }
        }
    }

    /// Collects the methods of an enum or an exception, and names what is not built yet. Its cases are a matter for `types/enums.zig`.
    pub fn cases(collector: *Collector, one: *const tree.Enum, id: Id) !void {
        if (one.is_exception and one.type_parameters.len > 0) try collector.notBuilt(one.type_parameters[0].at, "type parameters", .{});
        var is_exception = false;
        for (one.traits) |trait| {
            if (one.is_exception and trait.path.len == 1 and std.mem.eql(u8, trait.path[0].text, "Exception")) is_exception = true else if (one.is_exception)
                try collector.faults.add(.no_traits, trait.at, "an exception has the trait `Exception` and no other one", .{}, "remove it, and give the exception a method instead")
            else
                try collector.faults.add(.no_traits, trait.at, "an enum has no traits", .{}, "put the enum into a struct that has the trait");
        }
        if (one.is_exception) {
            const name = one.name;
            if (!is_exception) try collector.faults.add(.exception_without_trait, name.at, "`{s}` needs `impl Exception`", .{name.text}, "every exception has the trait `Exception` and a `message` of its own");
            if (!std.mem.endsWith(u8, name.text, "Exception")) {
                const help = try std.fmt.allocPrint(collector.arena, "call it `{s}Exception`, so that everybody sees it in a type such as `{s}Exception!int`", .{ name.text, name.text });
                try collector.faults.add(.exception_name, name.at, "the name of the exception `{s}` does not end with `Exception`", .{name.text}, help);
            }
        }
        for (one.cases) |case| {
            for (case.attributes) |attribute| try collector.notBuilt(attribute.name.at, "the attribute `@{s}`", .{attribute.name.text});
            for (case.carries) |carried| if (carried.default) |default| try collector.notBuilt(default.at, "a default in a case", .{});
        }
        for (one.methods) |member| {
            for (member.attributes) |attribute| try collector.notBuilt(attribute.name.at, "the attribute `@{s}`", .{attribute.name.text});
            collector.is_public = member.kind.method.is_public;
            _ = try collector.function(member.kind.method.function, .method, id);
        }
    }

    /// The first word of a member, as a name for it.
    fn word(_: *const Collector, member: files.Range, text: []const u8) tree.Name {
        return .{ .at = .{ .start = member.start, .end = member.start + @as(u32, @intCast(text.len)) }, .text = text };
    }

    /// Gives a name its number, unless the file has it already.
    fn declare(collector: *Collector, name: tree.Name, kind: Declaration.Kind) !void {
        const id: Id = @intCast(collector.all.items.len);
        const found = try collector.names[collector.module].getOrPut(collector.arena, name.text);
        if (found.found_existing) {
            const line = collector.source.place(found.value_ptr.at.start).line;
            try collector.faults.add(.declared_twice, name.at, "`{s}` is already declared in line {d}", .{ name.text, line }, "choose another name for one of them");
        } else {
            found.value_ptr.* = .{ .means = .{ .declaration = id }, .at = name.at };
            if (collector.is_public) try collector.offered[collector.module].put(collector.arena, name.text, found.value_ptr.*);
        }
        // The second one gets a number as well, so that its body is checked like that of any other function.
        try collector.all.append(collector.arena, .{ .name = name, .kind = kind, .module = collector.module, .is_public = collector.is_public });
    }

    // ---- Imports ----

    /// Makes the names known that a module imports (X1).
    fn imports(collector: *Collector, items: []const tree.TopItem) error{OutOfMemory}!void {
        for (items) |*one| switch (one.kind) {
            .import => |*import| {
                const id = collector.modules.imported.get(import).?;
                // `string` is known already (X8), and with its `fromC`.
                if (import.what == .module and id == collector.modules.string) continue;
                switch (import.what) {
                    .module, .module_as => {
                        const name = if (import.what == .module_as) import.what.module_as else import.path[import.path.len - 1];
                        const known: Name = .{ .means = .{ .module = id }, .at = name.at };
                        try collector.know(name, known);
                        if (!one.is_public) continue;
                        if (import.what == .module_as) {
                            try collector.offer(name, known);
                        } else for (collector.offered[id].keys(), collector.offered[id].values()) |text, inner| {
                            try collector.offer(.{ .text = text, .at = name.at }, .{ .means = inner.means, .at = name.at, .from = id });
                        }
                    },
                    .names => |names| for (names) |named| {
                        const name = named.as orelse named.name;
                        const known: Name = .{ .means = try collector.search(id, named.name), .at = name.at, .from = id };
                        try collector.know(name, known);
                        if (one.is_public) try collector.offer(name, known);
                    },
                }
            },
            .only => |only| if (systems.unknown(only.target) == null and systems.counts(only.target)) try collector.imports(only.items),
            else => {},
        };
    }

    /// What a name means that is imported from a module.
    fn search(collector: *Collector, id: modules.Id, name: tree.Name) !Name.Meaning {
        if (collector.offered[id].get(name.text)) |found| return found.means;
        try notOffered(collector.arena, collector.faults, collector.modules.all[id].path, &collector.names[id], &collector.offered[id], name);
        return .nothing;
    }

    /// Makes an imported name known, unless the module has it already (X3).
    fn know(collector: *Collector, name: tree.Name, known: Name) !void {
        const found = try collector.names[collector.module].getOrPut(collector.arena, name.text);
        if (!found.found_existing) {
            found.value_ptr.* = known;
            return;
        }
        const other = found.value_ptr.*;
        const what = if (other.means == .module)
            try std.fmt.allocPrint(collector.arena, "the module `{s}`", .{collector.modules.all[other.means.module].path})
        else if (other.from) |from|
            try std.fmt.allocPrint(collector.arena, "imported from `{s}`", .{collector.modules.all[from].path})
        else
            try std.fmt.allocPrint(collector.arena, "declared in line {d}", .{collector.source.place(other.at.start).line});
        const help = if (known.means == .module) "write `import * as` and another name for one of them" else "import one of them with `as` and another name";
        try collector.faults.add(.declared_twice, name.at, "`{s}` is already {s}", .{ name.text, what }, help);
    }

    /// Passes a name on to those who import this module (X5).
    fn offer(collector: *Collector, name: tree.Name, known: Name) !void {
        const found = try collector.offered[collector.module].getOrPut(collector.arena, name.text);
        if (found.found_existing and !std.meta.eql(found.value_ptr.means, known.means)) {
            try collector.faults.add(.declared_twice, name.at, "this module passes on two different `{s}`", .{name.text}, "pass on only one of them, or give it another name with `as`");
        } else found.value_ptr.* = known;
    }

    /// Gives each type a name that no other one has.
    fn fullNames(collector: *Collector) !void {
        var counts: std.StringHashMapUnmanaged(u32) = .empty;
        for (collector.all.items) |one| if (isType(one.kind)) {
            (try counts.getOrPutValue(collector.arena, one.name.text, 0)).value_ptr.* += 1;
        };
        for (collector.all.items) |*one| {
            const shared = isType(one.kind) and counts.get(one.name.text).? > 1 and one.module != 0;
            one.full = if (shared) try std.fmt.allocPrint(collector.arena, "{s}.{s}", .{ collector.modules.all[one.module].path, one.name.text }) else one.name.text;
            const names = switch (one.kind) {
                .structure => |structure| structure.type_parameters,
                .enumeration => |enumeration| enumeration.type_parameters,
                .trait => |trait| trait.type_parameters,
                else => &.{},
            };
            if (names.len > 0) one.full = try withNames(collector.arena, one.full, names);
        }
    }

    /// `Box<T>`: the name of a type together with its type parameters.
    fn withNames(arena: std.mem.Allocator, name: []const u8, names: []const tree.Name) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, name);
        for (names, 0..) |one, position| try out.print(arena, "{s}{s}", .{ if (position == 0) "<" else ", ", one.text });
        try out.append(arena, '>');
        return out.items;
    }

    fn isType(kind: Declaration.Kind) bool {
        return kind == .structure or kind == .enumeration or kind == .trait;
    }

    /// Finds `main`, and checks what can be seen without knowing types: that it is a function and has no parameters (P1). Its
    /// result is a matter for the types.
    fn findMain(collector: *Collector) !?FunctionId {
        const known = collector.names[0].get("main");
        const id = if (known != null and known.?.means == .declaration and known.?.from == null) known.?.means.declaration else {
            try collector.faults.add(.no_main, .{ .start = 0, .end = 0 }, "the program has no `main`", .{}, "add `fn main(): void { }`, with which every program begins");
            return null;
        };
        const declaration = collector.all.items[id];
        const found = switch (declaration.kind) {
            .function => |found| found,
            else => {
                try collector.faults.add(.no_main, declaration.name.at, "`main` is not a function", .{}, "every program begins with `fn main(): void { }`");
                return null;
            },
        };
        if (collector.functions.items[found].c != null) {
            try collector.faults.add(.no_main, declaration.name.at, "`main` cannot be a C function", .{}, "every program begins with `fn main(): void { }`");
            return null;
        }
        const parameters = collector.functions.items[found].parameters;
        if (parameters.len == 0) return found;
        try collector.faults.add(.no_main, parameters[0].name.at, "`main` has no parameters", .{}, "write `fn main(): void { }` or `fn main(): int { .. }`");
        return null;
    }

    fn notBuilt(collector: *Collector, at: files.Range, comptime what: []const u8, values: anytype) !void {
        try collector.faults.add(.not_built, at, what, values, "");
    }
};

/// Reports a name that a module does not offer: it is not `pub` there (E0205), or does not exist (E0204).
pub fn notOffered(arena: std.mem.Allocator, faults: *messages.List, path: []const u8, names: *const Names, offered: *const Names, name: tree.Name) error{OutOfMemory}!void {
    if (names.get(name.text)) |known| if (known.means == .declaration and known.from == null) {
        return faults.add(.not_public, name.at, "`{s}` is not `pub` in `{s}`", .{ name.text, path }, "write `pub` in front of it there, if other files may use it");
    };
    var search: similar.Search = .start(name.text);
    for (offered.keys()) |other| search.look(other);
    const help = if (search.best) |word| try std.fmt.allocPrint(arena, "did you mean `{s}`?", .{word}) else "check the spelling";
    try faults.add(.not_in_module, name.at, "the module `{s}` has no `{s}`", .{ path, name.text }, help);
}
