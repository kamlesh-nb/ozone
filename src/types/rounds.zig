//! The order in which the types of a program are worked out: first the tables of everything that has a name, then the bodies of the functions.
//!
//! Without generic code, everything is looked at once. With it, the checker finds out on its way that somebody needs a `Box<int>`, which brings a new struct
//! and new functions, and that a function keeps a parameter, which changes what its callers have to do. `complete` puts what is new into the tables at once, and
//! the bodies are read in rounds until a round finds nothing new. Only the messages of the last round count, because only that one knew everything.

const std = @import("std");
const files = @import("../source/files.zig");
const messages = @import("../source/messages.zig");
const declarations = @import("../names/declarations.zig");
const scopes = @import("../names/scopes.zig");
const Type = @import("table.zig").Type;
const checking = @import("checker.zig");
const structs = @import("structs.zig");
const enums = @import("enums.zig");
const texts = @import("texts.zig");
const traits = @import("traits.zig");
const results = @import("results.zig");
const generics = @import("generics.zig");
const wants = @import("wants.zig");
const trait_types = @import("trait_types.zig");

const Checker = checking.Checker;
const Types = checking.Types;
const Error = error{OutOfMemory};

/// Checks a whole program. `declared` and `meanings` grow with each copy of generic code.
pub fn check(arena: std.mem.Allocator, source: files.Sources, declared: *declarations.Declarations, meanings: *scopes.Meanings, faults: *messages.List) Error!Types {
    var checker: Checker = .{ .arena = arena, .source = source, .declared = declared, .meanings = meanings, .faults = faults };
    for (declared.all) |one| if (one.kind == .parameter) {
        checker.generics.is_used = true;
    };
    try complete(&checker);
    for (try results.find(&checker), checker.result_list.items) |found, *own| own.* = found;
    const before = faults.items.items.len;
    while (true) {
        checker.generics.is_new = false;
        try round(&checker);
        if (!checker.generics.is_used) break;
        // A function that keeps a `T` gives its own object back and not a part of an argument, so the types come before the results.
        for (checker.signature_list.items, 0..) |*signature, id| try generics.fitSignature(&checker, @intCast(id), signature);
        const is_new = try results.findAgain(&checker, checker.generics.keeps_more);
        checker.generics.keeps_more = false;
        if (!is_new and !checker.generics.is_new) break;
        faults.items.items.len = before;
    }
    try generics.reportEndless(&checker);
    if (declared.main) |id| try checker.main(id);

    return .{
        .expressions = checker.expressions,
        .conversions = checker.conversions,
        .known = checker.known,
        .taken = checker.taken,
        .variables = checker.all_variables.items,
        .signatures = checker.signatures,
        .structs = checker.structs,
        .type_names = checker.type_names.items,
        .enums = checker.enums,
        .failures = checker.failures,
        .reads_trace = checker.reads_trace,
        .calls = checker.calls,
        .comparisons = checker.comparisons,
        .fields = checker.fields,
        .given_to_c = checker.given_to_c,
        .returned = checker.returned.items,
        .results = checker.results,
        .has_other_objects = checker.all_other_objects.items,
    };
}

/// Makes all tables as long as the list of declarations, which is also what an array needs for its entry.
pub fn makeRoom(checker: *Checker) Error!void {
    const arena = checker.arena;
    for (checker.declared.all[checker.type_names.items.len / 4 ..]) |declaration| for ([_][]const u8{ "", "*", "?", "?*" }) |sign| {
        // Whoever has written `T` never wrote a `*`, so no message shows one.
        const shown = if (declaration.kind == .parameter and sign.len > 0) sign[0 .. sign.len - @intFromBool(sign[sign.len - 1] == '*')] else sign;
        try checker.type_names.append(arena, try checker.print("{s}{s}", .{ shown, declaration.full }));
    };
    const count = checker.declared.all.len;
    try checker.struct_list.fill(arena, count, null);
    try checker.enum_list.fill(arena, count, null);
    try checker.constant_list.fill(arena, count, .{});
    checker.structs = checker.struct_list.items;
    checker.enums = checker.enum_list.items;
    checker.constants = checker.constant_list.items;
}

/// Puts everything into the tables that is not there yet: the whole program at the beginning, and later each copy of generic code. What it finds in there can
/// need more copies, which then join in.
pub fn complete(checker: *Checker) Error!void {
    if (checker.is_completing) return;
    checker.is_completing = true;
    defer checker.is_completing = false;
    const current = checker.generics.current;
    defer checker.generics.current = current;
    const arena = checker.arena;
    const declared = checker.declared;
    const first = checker.count_completed;
    const first_function = checker.signatures.len;
    try makeRoom(checker);
    if (first == 0) try trait_types.settleAll(checker);
    // Functions and structs can stand in any order (F2), so all of them are known by their types before the first body.
    var next = first;
    while (next < declared.all.len or checker.signatures.len < declared.functions.len) {
        while (checker.signatures.len < declared.functions.len) {
            const id: declarations.FunctionId = @intCast(checker.signatures.len);
            try generics.lookAt(checker, id);
            var signature = try checker.signature(declared.functions[id]);
            try generics.fitSignature(checker, id, &signature);
            try checker.signature_list.append(arena, signature);
            checker.signatures = checker.signature_list.items;
            try makeRoom(checker);
        }
        while (next < declared.all.len) : (next += 1) {
            checker.generics.current = .{ .type = @intCast(next) };
            try structs.entry(checker, @intCast(next));
            try enums.entry(checker, @intCast(next));
            try makeRoom(checker);
        }
    }
    const count = declared.functions.len;
    try checker.result_list.fill(arena, count, .{});
    checker.results = checker.result_list.items;
    try checker.all_variables.fill(arena, count, &.{});
    try checker.returned.fill(arena, count, null);
    try checker.all_other_objects.fill(arena, count, false);
    try structs.complete(checker, first, first_function);
    try enums.complete(checker, first, first_function);
    texts.find(checker);
    // A method that asks more of its types than they can do is not there in this copy (N3b).
    for (checker.declared.function_list.items[first_function..], first_function..) |*function, id| {
        if (function.wants.len > 0 and !try wants.holds(checker, @intCast(id), .inside)) function.is_left_out = true;
    }
    checker.count_completed = declared.all.len;
    try generics.askAgain(checker);
}

/// Checks all bodies, and everything else that needs the tables. Copies that are made on the way have their turn at the end.
fn round(checker: *Checker) Error!void {
    const declared = checker.declared;
    checker.heads = .empty;
    checker.changing = &.{};
    // What a round before has noted here may not be true any more. `expressions` and `targets` stay, as others read in them what the last round has found out.
    if (checker.generics.is_used) inline for (.{ "conversions", "known", "taken", "failures", "calls", "comparisons", "fields", "given_to_c" }) |name| {
        @field(checker, name).clearRetainingCapacity();
    };
    checker.generics.current = null;
    checker.function_id = null;
    for (checker.constants) |*one| one.* = .{};
    try traits.compare(checker);
    var id: u32 = 0;
    while (id < declared.all.len) : (id += 1) {
        const before = checker.faults.items.items.len;
        try structs.defaults(checker, id);
        if (declared.all[id].like != null and checker.faults.stops()) checker.faults.items.items.len = before;
    }
    id = 0;
    while (id < declared.functions.len) : (id += 1) {
        const before = checker.faults.items.items.len;
        try checker.defaults(declared.functions[id], checker.signatures[id]);
        if (declared.functions[id].like != null and checker.faults.stops()) checker.faults.items.items.len = before;
    }
    id = 0;
    while (id < declared.all.len) : (id += 1) if (declared.all[id].kind == .constant) {
        _ = try checker.constant(id);
    };
    id = 0;
    while (id < declared.functions.len) : (id += 1) try body(checker, id);
    checker.function_id = null;
}

fn body(checker: *Checker, id: declarations.FunctionId) Error!void {
    const function = checker.declared.functions[id];
    if (function.isWithoutBody()) {
        // There is nothing else than its parameters.
        checker.all_variables.items[id] = try checker.arena.dupe(Type, checker.signatures[id].parameters);
        return;
    }
    checker.brought = null;
    checker.as_in_trait = &.{};
    if (function.part) |part| if (part.role == .brought) {
        checker.brought = part.trait;
        checker.as_in_trait = checker.all_variables.items[part.checked.?];
    };
    // A fault in the body of a trait would come again for each struct that takes it over, and one in generic code for each type. One in the struct would bring
    // others along. So a copy only has messages if there is no other one in the program.
    const others = if ((checker.brought != null or function.like != null) and checker.faults.stops()) checker.faults.items.items.len else null;
    checker.function_id = id;
    try generics.lookAt(checker, id);
    const variables = try checker.function(function, checker.meanings.functions[id], checker.signatures[id]);
    checker.all_variables.items[id] = variables;
    if (others) |kept| checker.faults.items.items.len = kept;
    checker.returned.items[id] = if (checker.returns.is_mixed) null else checker.returns.variable;
    checker.all_other_objects.items[id] = checker.has_other_objects;
}
