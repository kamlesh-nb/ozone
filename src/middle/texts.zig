//! Who has a text, and when it ends.
//!
//! For the builder, a text is a value like a number, which it copies from variable to variable without a thought (M7). But its bytes lie in memory that
//! somebody has to give back, exactly once, and copying them each time would take far too long. So this stage goes over the finished steps and decides
//! three things for every variable with a text in it:
//!
//! - whether it **has** its text, or **only looks** at one that belongs to somebody else (`Variable.only_looks`),
//! - where a text goes on to the next one who has it (`move`) and where that one gets a copy of the bytes (`copy`), and
//! - where it ends, which is directly behind the last step that uses it.
//!
//! Nobody can notice when a text ends, because no code of the program runs then. That is why texts are not on the list of `leaving.zig`, and why this can be
//! decided so late. In the same way, nobody can notice whether two variables have the same bytes, because a text never changes (V7a). A variable only
//! has to have a text of its own if the other one could end or get another value while it is still used.
//!
//! The same holds for a `?string`, and for an enum that carries a text. A field and a case always have their text themselves, as nobody can say how
//! long an object lives. `verifier_ways.zig` makes sure that nothing is lost or ends twice, and works that out in another way than this file.

const std = @import("std");
const files = @import("../source/files.zig");
const functions = @import("../summaries/functions.zig");
const Type = @import("../types/table.zig").Type;
const steps = @import("steps.zig");
const walk = @import("walk.zig");

const Error = error{OutOfMemory};
const Set = std.DynamicBitSetUnmanaged;
const Kind = @FieldType(steps.Step, "kind");
const VariableId = steps.VariableId;

/// Goes over all functions of the program.
pub fn settle(arena: std.mem.Allocator, program: steps.Program, summaries: []const functions.Summary) Error!steps.Program {
    const all = try arena.dupe(steps.Function, program.functions);
    const reaches = try textsBehind(arena, program);
    // What is only needed for one function goes away with it.
    var memory: std.heap.ArenaAllocator = .init(arena);
    defer memory.deinit();
    for (all) |*one| {
        if (one.blocks.len == 0) continue;
        _ = memory.reset(.retain_capacity);
        var settler: Settler = .{ .arena = arena, .own = memory.allocator(), .program = program, .summaries = summaries, .reaches = reaches, .in = one };
        try settler.function();
    }
    var settled = program;
    settled.functions = all;
    return settled;
}

/// For each struct, whether a text lies in its objects or somewhere behind them, also by way of a `*User`.
fn textsBehind(arena: std.mem.Allocator, program: steps.Program) Error![]const bool {
    const all = try arena.alloc(bool, program.structs.len);
    // Nobody knows what is behind a `Shape`.
    for (program.structs, all) |found, *reaches| reaches.* = if (found) |one| one.is_trait else false;
    var is_new = true;
    while (is_new) {
        is_new = false;
        for (program.structs, all) |found, *reaches| if (found) |one| if (!reaches.*) {
            for (one.fields) |field| if (program.hasText(field.type) or if (field.type.bare().declaration()) |id| all[id] else false) {
                reaches.* = true;
                is_new = true;
                break;
            };
        };
    }
    return all;
}

/// What a variable looks at: texts of other variables, and perhaps a text in a field.
const Source = struct { variables: Set, in_field: bool = false };

const Settler = struct {
    arena: std.mem.Allocator,
    own: std.mem.Allocator,
    program: steps.Program,
    summaries: []const functions.Summary,
    reaches: []const bool,
    in: *steps.Function,
    variables: std.ArrayList(steps.Variable) = .empty,
    blocks: std.ArrayList(steps.Block) = .empty,
    /// The variables with a text, and for each variable its position among them.
    texts: std.ArrayList(VariableId) = .empty,
    positions: []?u32 = &.{},
    /// By that position: whether the variable has its text itself, and what it looks at otherwise.
    has: []bool = &.{},
    sources: []Source = &.{},
    /// For each block, which variables are still used behind its beginning, and which texts still have to exist there.
    used_from: []Set = &.{},
    needed_from: []Set = &.{},

    fn function(settler: *Settler) Error!void {
        const own = settler.own;
        const in = settler.in;
        if (!settler.needsThis()) return;
        try settler.variables.appendSlice(settler.arena, in.variables);
        for (in.blocks) |block| {
            const all = try settler.arena.alloc(steps.Step, block.steps.len);
            var count: usize = 0;
            for (block.steps) |one| {
                // `s = s` changes nothing, and must not count as a use of `s` either.
                if (one.kind == .assign and one.kind.assign.value == .copy and one.kind.assign.value.copy == one.kind.assign.to) continue;
                all[count] = one;
                count += 1;
            }
            for (all[0..count]) |*one| switch (one.kind) {
                // Their operands are going to change.
                .call => |*call| call.arguments = try settler.arena.dupe(steps.Operand, call.arguments),
                .pack => |*pack| pack.values = try settler.arena.dupe(steps.Operand, pack.values),
                .list => |*list| list.values = try settler.arena.dupe(steps.Operand, list.values),
                .template => |*template| template.parts = try settler.arena.dupe(steps.Operand, template.parts),
                else => {},
            };
            try settler.blocks.append(settler.arena, .{ .steps = all[0..count], .end = block.end });
        }
        try settler.keepResults();
        try settler.keepParameters();
        settler.positions = try own.alloc(?u32, settler.variables.items.len);
        for (settler.variables.items, settler.positions, 0..) |variable, *position, id| {
            position.* = null;
            if (!settler.program.hasText(variable.type)) continue;
            position.* = @intCast(settler.texts.items.len);
            try settler.texts.append(own, @intCast(id));
        }
        settler.has = try own.alloc(bool, settler.texts.items.len);
        settler.sources = try own.alloc(Source, settler.texts.items.len);
        @memset(settler.has, false);
        settler.mustHave();
        try settler.findUses();
        while (true) {
            try settler.findSources();
            if (!try settler.findDangers()) break;
        }
        for (settler.texts.items, settler.has) |id, has| settler.variables.items[id].only_looks = !has;
        try settler.rewrite();
        in.variables = settler.variables.items;
        in.blocks = settler.blocks.items;
    }

    /// Most functions have nothing to do with texts.
    fn needsThis(settler: *const Settler) bool {
        for (settler.in.variables) |variable| if (settler.program.hasText(variable.type)) return true;
        for (settler.in.blocks) |block| for (block.steps) |one| {
            if (one.kind == .call and settler.lostResult(one.kind.call) != null) return true;
        };
        return false;
    }

    fn numberFor(settler: *const Settler, id: VariableId) ?u32 {
        return settler.positions[id];
    }

    fn addVariable(settler: *Settler, name: []const u8, kind: Type) Error!VariableId {
        const id: VariableId = @intCast(settler.variables.items.len);
        try settler.variables.append(settler.arena, .{ .name = try std.fmt.allocPrint(settler.arena, "{s}#t{d}", .{ name, id }), .type = kind });
        return id;
    }

    // ---- Making the function ready ----

    const Call = @FieldType(Kind, "call");

    /// The type of a text that a call gives and nobody wants.
    fn lostResult(settler: *const Settler, call: Call) ?Type {
        if (call.to != null) return null;
        const target = settler.program.functions[call.function];
        const kind = target.variables[target.result orelse return null].type;
        return if (settler.program.hasText(kind)) kind else null;
    }

    /// Gives each of them a variable, from which it can end.
    fn keepResults(settler: *Settler) Error!void {
        for (settler.blocks.items) |block| for (@constCast(block.steps)) |*one| {
            if (one.kind != .call) continue;
            if (settler.lostResult(one.kind.call)) |kind| one.kind.call.to = try settler.addVariable("lost", kind);
        };
    }

    /// A parameter looks at what the caller has. One that gets another value in the function becomes a variable, which begins with a copy.
    fn keepParameters(settler: *Settler) Error!void {
        for (0..settler.in.parameter_count) |number| {
            const id: VariableId = @intCast(number);
            const parameter = settler.variables.items[id];
            if (!settler.program.hasText(parameter.type) or !settler.isGiven(id)) continue;
            const own = try settler.addVariable(parameter.name, parameter.type);
            for (settler.blocks.items) |block| for (@constCast(block.steps)) |*one| {
                var all: Uses = .{ .kind = &one.kind };
                while (all.next()) |used| if (used.get() == id) used.put(own);
                if (targetIn(&one.kind)) |to| if (to.* == id) {
                    to.* = own;
                };
            };
            const first = &settler.blocks.items[0];
            const all = try settler.arena.alloc(steps.Step, first.steps.len + 1);
            @memcpy(all[1..], first.steps);
            const at: files.Range = if (first.steps.len > 0) first.steps[0].at else .{ .start = 0, .end = 0 };
            all[0] = .{ .at = at, .kind = .{ .assign = .{ .to = own, .value = .{ .copy = id } } } };
            first.steps = all;
        }
    }

    fn isGiven(settler: *const Settler, id: VariableId) bool {
        for (settler.blocks.items) |block| for (@constCast(block.steps)) |*one| {
            if (targetIn(&one.kind)) |to| if (to.* == id) return true;
        };
        return false;
    }

    // ---- Who has a text ----

    /// Marks the variables that get a text for which nobody else is responsible.
    fn mustHave(settler: *Settler) void {
        for ([_]?VariableId{ settler.in.result, settler.in.exception }) |found| if (found) |id| if (settler.numberFor(id)) |own| {
            settler.has[own] = true;
        };
        for (settler.blocks.items) |block| for (block.steps) |one| {
            const id: ?VariableId = switch (one.kind) {
                .between => |between| between.to,
                .text_at => |found| found.to,
                .trace => |found| found.to,
                .template => |template| template.to,
                .pack => |pack| pack.to,
                .call => |call| id: {
                    if (call.exception) |exception| if (settler.numberFor(exception)) |own| {
                        settler.has[own] = true;
                    };
                    break :id call.to;
                },
                else => null,
            };
            if (id) |to| if (settler.numberFor(to)) |own| {
                settler.has[own] = true;
            };
        };
    }

    /// What a step puts into a variable without making it: a text of another variable, or one that lies in a field.
    const Found = union(enum) { variable: VariableId, field };

    fn sourceIn(settler: *const Settler, kind: *const Kind) ?Found {
        switch (kind.*) {
            .assign => |assign| return if (assign.value == .copy) .{ .variable = assign.value.copy } else null,
            // A `str` is there for as long as the program runs.
            .fit => |fit| return if (fit.value == .copy and settler.numberFor(fit.value.copy) != null) .{ .variable = fit.value.copy } else null,
            .unpack => |unpack| return .{ .variable = unpack.from },
            inline .read, .value => |one| return if (settler.numberFor(one.from.of) != null) .{ .variable = one.from.of } else .field,
            else => return null,
        }
    }

    /// Follows what each variable looks at, down to the variables that have a text.
    fn findSources(settler: *Settler) Error!void {
        const count = settler.texts.items.len;
        for (settler.sources) |*source| source.* = .{ .variables = try .initEmpty(settler.own, count) };
        var is_new = true;
        while (is_new) {
            is_new = false;
            for (settler.blocks.items) |block| for (@constCast(block.steps)) |*one| {
                const to = settler.numberFor((targetIn(&one.kind) orelse continue).*) orelse continue;
                if (settler.has[to]) continue;
                const source = &settler.sources[to];
                switch (settler.sourceIn(&one.kind) orelse continue) {
                    .field => if (!source.in_field) {
                        source.in_field = true;
                        is_new = true;
                    },
                    .variable => |id| {
                        const from = settler.numberFor(id).?;
                        if (settler.has[from]) {
                            if (source.variables.isSet(from)) continue;
                            source.variables.set(from);
                            is_new = true;
                        } else {
                            const other = settler.sources[from];
                            if (other.variables.subsetOf(source.variables) and (source.in_field or !other.in_field)) continue;
                            source.variables.setUnion(other.variables);
                            source.in_field = source.in_field or other.in_field;
                            is_new = true;
                        }
                    },
                }
            };
        }
    }

    // ---- What is still used ----

    /// Finds the variables that are used behind the beginning of each block, before they get another value.
    fn findUses(settler: *Settler) Error!void {
        settler.used_from = try settler.goBack(false);
    }

    /// Goes back through the function until nothing is new. With `with_sources`, each use of a variable is also one of everything at which it looks. A
    /// text is then needed on every way from where it was made up to its last use, also where the variable looks at something else for a while.
    fn goBack(settler: *Settler, with_sources: bool) Error![]Set {
        const blocks = settler.blocks.items;
        const all = try settler.own.alloc(Set, blocks.len);
        for (all) |*set| set.* = try .initEmpty(settler.own, settler.texts.items.len);
        var now: Set = try .initEmpty(settler.own, settler.texts.items.len);
        var is_new = true;
        while (is_new) {
            is_new = false;
            var left = blocks.len;
            while (left > 0) {
                left -= 1;
                settler.usedBehind(@intCast(left), all, &now);
                var number = blocks[left].steps.len;
                while (number > 0) {
                    number -= 1;
                    settler.usedBefore(blocks[left].steps[number], with_sources, &now);
                }
                if (now.subsetOf(all[left])) continue;
                all[left].setUnion(now);
                is_new = true;
            }
        }
        return all;
    }

    /// The variables that are used behind the last step of a block.
    fn usedBehind(settler: *const Settler, id: steps.BlockId, from: []const Set, now: *Set) void {
        now.unsetAll();
        const way = settler.blocks.items[id].end;
        var number: usize = 0;
        while (walk.next(way, number)) |to| : (number += 1) now.setUnion(from[to]);
        const given = switch (way) {
            .@"return" => settler.in.result,
            .fail => settler.in.exception,
            else => null,
        };
        if (given) |result| if (settler.numberFor(result)) |own| now.set(own);
    }

    /// Goes back over a step.
    fn usedBefore(settler: *const Settler, one: steps.Step, with_sources: bool, now: *Set) void {
        var kind = one.kind;
        if (targetIn(&kind)) |to| if (settler.numberFor(to.*)) |own| now.unset(own);
        if (kind == .call) if (kind.call.exception) |id| if (settler.numberFor(id)) |own| now.unset(own);
        var all: Uses = .{ .kind = &kind };
        while (all.next()) |used| if (settler.numberFor(used.get())) |own| {
            if (with_sources and !settler.has[own]) now.setUnion(settler.sources[own].variables) else now.set(own);
        };
    }

    // ---- What must not happen in between ----

    /// Finds the variables that cannot only look, because what they look at could end before they are used for the last time. They get a text of their
    /// own. Says whether there is a new one, since others can look at them.
    fn findDangers(settler: *Settler) Error!bool {
        const blocks = settler.blocks.items;
        var is_new = false;
        var now: Set = try .initEmpty(settler.own, settler.texts.items.len);
        for (blocks, 0..) |block, id| {
            settler.usedBehind(@intCast(id), settler.used_from, &now);
            var number = block.steps.len;
            while (number > 0) {
                number -= 1;
                const one = block.steps[number];
                var kind = one.kind;
                const to = if (targetIn(&kind)) |to| settler.numberFor(to.*) else null;
                const ends_field = settler.endsField(one);
                // The old text of a variable ends when it gets another one.
                const exception = if (kind == .call and kind.call.exception != null) settler.numberFor(kind.call.exception.?) else null;
                for ([_]?u32{ to, exception }) |given| if (given) |own| if (settler.has[own]) {
                    var each = now.iterator(.{});
                    while (each.next()) |other| if (other != own and !settler.has[other] and settler.sources[other].variables.isSet(own)) {
                        is_new = settler.give(other);
                    };
                };
                if (ends_field) {
                    var each = now.iterator(.{});
                    while (each.next()) |other| if (other != (to orelse other + 1) and !settler.has[other] and settler.sources[other].in_field) {
                        is_new = settler.give(@intCast(other));
                    };
                    // While a function runs, its arguments are used as well.
                    if (kind == .call) {
                        var all: Uses = .{ .kind = &kind };
                        while (all.next()) |used| if (settler.numberFor(used.get())) |other| if (!settler.has[other] and settler.sources[other].in_field) {
                            is_new = settler.give(other);
                        };
                    }
                }
                settler.usedBefore(one, false, &now);
            }
        }
        if (is_new) return true;
        // On some way to a block, a text may not have been made yet that is needed from there on. Whoever looks at it needs one of its own.
        const missing = try settler.missingAt();
        settler.needed_from = try settler.goBack(true);
        for (settler.needed_from, missing) |*needed, not_made| {
            var each = needed.iterator(.{});
            while (each.next()) |text| {
                if (!not_made.isSet(text)) continue;
                for (settler.sources, settler.has, 0..) |source, has, other| if (!has and source.variables.isSet(text)) {
                    is_new = settler.give(other);
                };
            }
        }
        return is_new;
    }

    fn give(settler: *Settler, own: usize) bool {
        settler.has[own] = true;
        return true;
    }

    /// For each block, the variables that have not got any value yet on some way to it.
    fn missingAt(settler: *Settler) Error![]const Set {
        const count = settler.texts.items.len;
        const blocks = settler.blocks.items;
        const all = try settler.own.alloc(Set, blocks.len);
        for (all) |*set| set.* = try .initEmpty(settler.own, count);
        for (settler.texts.items, 0..) |id, own| if (id >= settler.in.parameter_count) all[0].set(own);
        var now: Set = try .initEmpty(settler.own, count);
        var is_new = true;
        while (is_new) {
            is_new = false;
            for (blocks, 0..) |block, id| {
                now.unsetAll();
                now.setUnion(all[id]);
                for (block.steps) |one| {
                    var kind = one.kind;
                    if (targetIn(&kind)) |to| if (settler.numberFor(to.*)) |own| now.unset(own);
                    if (kind == .call) if (kind.call.exception) |exception| if (settler.numberFor(exception)) |own| now.unset(own);
                }
                const call = if (block.end == .failed) block.steps[block.steps.len - 1].kind.call else null;
                var number: usize = 0;
                while (walk.next(block.end, number)) |to| : (number += 1) {
                    if (!now.subsetOf(all[to])) {
                        all[to].setUnion(now);
                        is_new = true;
                    }
                    // A call that can fail gives either its result or an exception, and never both.
                    const not_given = if (call) |one| if (number == 0) one.to else one.exception else null;
                    if (not_given) |variable| if (settler.numberFor(variable)) |own| if (!all[to].isSet(own)) {
                        all[to].set(own);
                        is_new = true;
                    };
                }
            }
        }
        return all;
    }

    /// Whether a step can end a text that lies in some field.
    fn endsField(settler: *const Settler, one: steps.Step) bool {
        switch (one.kind) {
            .end => |id| return settler.numberFor(id) == null,
            .end_in, .replace, .free => return true,
            .set => |set| return set.ends_old,
            .call => |call| {
                const called = settler.program.functions[call.function];
                const summary = settler.summaries[call.function];
                if (called.c) |c| if (c.isInstruction()) return false;
                for (call.arguments, 0..) |argument, number| {
                    const kind = argument.kind(settler.variables.items);
                    if (called.c != null) {
                        // C can change what it gets the address of.
                        if (kind.bare().isObject() or kind.isAddress()) return true;
                        continue;
                    }
                    const id = kind.bare().declaration() orelse continue;
                    if (settler.reaches[id] and (argument == .move or summary.changes[number])) return true;
                }
                return called.c == null and summary.uses_addresses;
            },
            else => return false,
        }
    }

    // ---- Writing it down ----

    /// Steps that are going to stand at the beginning of a block, or in a new one on the way to it.
    const Dying = struct { from: steps.BlockId, way: usize, to: steps.BlockId, ends: []const VariableId };

    /// Writes out every `move` and every `end`.
    fn rewrite(settler: *Settler) Error!void {
        const own = settler.own;
        const count = settler.texts.items.len;
        var dying: std.ArrayList(Dying) = .empty;
        const before = settler.blocks.items.len;
        const leads = try own.alloc(u32, before);
        @memset(leads, 0);
        leads[0] = 1;
        for (settler.blocks.items) |block| {
            var number: usize = 0;
            while (walk.next(block.end, number)) |to| : (number += 1) leads[to] += 1;
        }
        var used: Set = try .initEmpty(own, count);
        for (0..before) |id| {
            const block = settler.blocks.items[id];
            // What has to exist in front of each step, and behind the last one.
            const needed = try own.alloc(Set, block.steps.len + 1);
            for (needed) |*set| set.* = try .initEmpty(own, count);
            settler.usedBehind(@intCast(id), settler.needed_from, &used);
            needed[block.steps.len].setUnion(used);
            var number = block.steps.len;
            while (number > 0) {
                number -= 1;
                settler.usedBefore(block.steps[number], true, &used);
                needed[number].setUnion(used);
            }
            var out: std.ArrayList(steps.Step) = try .initCapacity(settler.arena, block.steps.len);
            const can_fail = block.end == .failed;
            for (block.steps, 0..) |one, place| {
                const is_last = can_fail and place + 1 == block.steps.len;
                try settler.write(&out, one, needed[place], needed[place + 1], is_last);
            }
            settler.blocks.items[id].steps = out.items;

            var way: usize = 0;
            while (walk.next(block.end, way)) |to| : (way += 1) {
                const first = settler.needed_from[to];
                var ends: std.ArrayList(VariableId) = .empty;
                // Behind a call that can fail, it is only known here whether its arguments are still needed.
                const last = if (can_fail) needed[block.steps.len - 1] else needed[block.steps.len];
                var each = last.iterator(.{});
                while (each.next()) |text| if (!first.isSet(text)) try ends.append(settler.arena, settler.texts.items[text]);
                if (can_fail) {
                    const call = out.items[out.items.len - 1].kind.call;
                    const made = if (way == 0) call.exception else call.to;
                    if (made) |variable_made| if (settler.numberFor(variable_made)) |text| if (!first.isSet(text) and !last.isSet(text)) try ends.append(settler.arena, variable_made);
                }
                if (ends.items.len > 0) try dying.append(own, .{ .from = @intCast(id), .way = way, .to = to, .ends = ends.items });
            }
        }
        for (dying.items) |one| {
            const at = settler.lastPlace(one.from);
            var all: std.ArrayList(steps.Step) = .empty;
            for (one.ends) |id| try all.append(settler.arena, .{ .at = at, .kind = .{ .end = id } });
            if (leads[one.to] == 1) {
                try all.appendSlice(settler.arena, settler.blocks.items[one.to].steps);
                settler.blocks.items[one.to].steps = all.items;
                continue;
            }
            const between: steps.BlockId = @intCast(settler.blocks.items.len);
            try settler.blocks.append(settler.arena, .{ .steps = all.items, .end = .{ .goto = one.to } });
            try settler.lead(one.from, one.way, between);
        }
    }

    /// The place in the source of the last step of a block, for an end that stands behind it.
    fn lastPlace(settler: *const Settler, id: steps.BlockId) files.Range {
        const all = settler.blocks.items[id].steps;
        return if (all.len > 0) all[all.len - 1].at else .{ .start = 0, .end = 0 };
    }

    /// Lets one of the ways out of a block go somewhere else.
    fn lead(settler: *Settler, from: steps.BlockId, way: usize, to: steps.BlockId) Error!void {
        switch (settler.blocks.items[from].end) {
            .goto => |*next| next.* = to,
            .branch => |*branch| if (way == 0) {
                branch.yes = to;
            } else {
                branch.no = to;
            },
            .failed => |*failed| if (way == 0) {
                failed.yes = to;
            } else {
                failed.no = to;
            },
            .choose => |*choose| if (way == choose.cases.len) {
                choose.otherwise = to;
            } else {
                const cases = try settler.arena.dupe(steps.End.Case, choose.cases);
                cases[way].to = to;
                choose.cases = cases;
            },
            .@"return", .fail => unreachable,
        }
    }

    /// Writes one step, with what has to happen in front of it and behind it. `needed` says what has to exist before and after it. With `can_fail`, the
    /// ends stand on the ways behind the block.
    fn write(settler: *Settler, out: *std.ArrayList(steps.Step), old: steps.Step, needed: Set, after: Set, can_fail: bool) Error!void {
        const arena = settler.arena;
        var one = old;
        const kind = &one.kind;
        const to_place = targetIn(kind);
        const to: ?u32 = if (to_place) |place| settler.numberFor(place.*) else null;
        var moved: ?u32 = null;
        if (settler.givesAway(kind)) |operand| {
            const id = operand.copy;
            const from = settler.numberFor(id).?;
            // The old text of the variable that this step fills counts as gone, as nobody can look at it any more.
            const is_free = !after.isSet(from) or from == to;
            if (settler.has[from] and is_free and !settler.looksToo(kind, operand, from)) {
                operand.* = .{ .move = id };
                moved = from;
            }
        } else if (kind.* == .value and to != null and settler.has[to.?]) {
            if (settler.numberFor(kind.value.from.of)) |from| if (settler.has[from] and !after.isSet(from)) {
                kind.value.takes_all = true;
                moved = from;
            };
        }
        if (valuesIn(kind)) |values| {
            // Each value goes to the case or the array for good, but a text that is there twice has to be copied once.
            for (values, 0..) |value, number| {
                if (value != .copy) continue;
                const from = settler.numberFor(value.copy) orelse continue;
                if (!settler.has[from] or after.isSet(from) or from == to) continue;
                const is_again = for (values[number + 1 ..]) |other| {
                    if (other == .copy and settler.looksAt(other.copy, from)) break true;
                } else false;
                if (!is_again) @constCast(&values[number]).* = .{ .move = value.copy };
            }
        }
        // The field gets the new text only when it is complete, since that can come from the old one.
        if (kind.* == .set and kind.set.ends_old and kind.set.value == .copy and settler.numberFor(kind.set.value.copy) != null) {
            const made = try settler.addVariable("new", settler.variables.items[kind.set.value.copy].type);
            try out.append(arena, .{ .at = one.at, .kind = .{ .assign = .{ .to = made, .value = kind.set.value } } });
            kind.set.value = .{ .move = made };
        }
        // `s = f(s)`: the old text ends when the new one is there.
        const is_again = to != null and settler.has[to.?] and needed.isSet(to.?);
        var made: VariableId = undefined;
        const goes_to = if (to_place) |place| place.* else undefined;
        if (is_again and moved != to) {
            made = try settler.addVariable("new", settler.variables.items[goes_to].type);
            to_place.?.* = made;
        }
        try out.append(arena, one);
        if (is_again and moved != to) {
            try out.append(arena, .{ .at = one.at, .kind = .{ .end = goes_to } });
            try out.append(arena, .{ .at = one.at, .kind = .{ .assign = .{ .to = goes_to, .value = .{ .move = made } } } });
        }
        if (can_fail) return;
        var each = needed.iterator(.{});
        while (each.next()) |text| {
            if (after.isSet(text) or text == (to orelse text + 1) or text == (moved orelse text + 1) or settler.isMoved(kind, text)) continue;
            try out.append(arena, .{ .at = one.at, .kind = .{ .end = settler.texts.items[text] } });
        }
        // Nobody uses what the step has made.
        if (to) |text| if (settler.has[text] and !after.isSet(text)) try out.append(arena, .{ .at = one.at, .kind = .{ .end = goes_to } });
    }

    /// The operand of a step that somebody has for good from then on, if it is a text of a variable.
    fn givesAway(settler: *const Settler, kind: *Kind) ?*steps.Operand {
        const operand: *steps.Operand = switch (kind.*) {
            .assign => |*assign| if (settler.gets(assign.to)) &assign.value else return null,
            .fit => |*fit| if (settler.gets(fit.to)) &fit.value else return null,
            .set => |*set| &set.value,
            // `a + b` can put `b` behind the bytes of `a`, if nobody else needs `a`.
            .between => |*between| if (between.sign == .@"+" and settler.gets(between.to)) &between.left else return null,
            .template => |*template| @constCast(&template.parts[0]),
            else => return null,
        };
        return if (operand.* == .copy and settler.numberFor(operand.copy) != null) operand else null;
    }

    fn gets(settler: *const Settler, id: VariableId) bool {
        return settler.has[settler.numberFor(id) orelse return false];
    }

    /// Whether another operand of the step looks at the same text, as in `s + s`.
    fn looksToo(settler: *const Settler, kind: *const Kind, operand: *const steps.Operand, from: u32) bool {
        const others: []const steps.Operand = switch (kind.*) {
            .between => |*between| if (operand == &between.left) (&between.right)[0..1] else return false,
            .template => |template| template.parts[1..],
            else => return false,
        };
        for (others) |other| if (other == .copy and settler.looksAt(other.copy, from)) return true;
        return false;
    }

    fn looksAt(settler: *const Settler, id: VariableId, from: u32) bool {
        const own = settler.numberFor(id) orelse return false;
        return own == from or !settler.has[own] and settler.sources[own].variables.isSet(from);
    }

    fn isMoved(settler: *const Settler, kind: *const Kind, text: usize) bool {
        for (valuesIn(kind) orelse return false) |value| if (value == .move and settler.numberFor(value.move) == @as(u32, @intCast(text))) return true;
        return false;
    }
};

// ---- What a step uses ----

/// The values that a step puts into something new, one beside the other.
fn valuesIn(kind: *const Kind) ?[]const steps.Operand {
    return switch (kind.*) {
        inline .pack, .list => |one| one.values,
        else => null,
    };
}

/// The variable into which a step puts a plain value.
fn targetIn(kind: *Kind) ?*VariableId {
    return switch (kind.*) {
        inline .assign, .between, .combined, .count, .before, .fit, .cast, .read, .has, .value, .address, .pack, .which, .unpack, .length, .byte, .text_at, .template, .trace => |*one| &one.to,
        .call => |*call| if (call.to) |*to| to else null,
        else => null,
    };
}

/// One place in a step where a variable is named that can have a text.
const Use = union(enum) {
    operand: *steps.Operand,
    variable: *VariableId,

    fn get(use: Use) VariableId {
        return switch (use) {
            .operand => |operand| switch (operand.*) {
                .copy, .move => |id| id,
                .known => unreachable,
            },
            .variable => |id| id.*,
        };
    }

    fn put(use: Use, id: VariableId) void {
        switch (use) {
            .operand => |operand| operand.* = if (operand.* == .move) .{ .move = id } else .{ .copy = id },
            .variable => |old| old.* = id,
        }
    }
};

/// Goes through all of them.
const Uses = struct {
    kind: *Kind,
    position: usize = 0,

    fn next(all: *Uses) ?Use {
        while (true) {
            const number = all.position;
            all.position += 1;
            const operand: *steps.Operand = switch (all.kind.*) {
                inline .assign, .fit, .set, .which, .fill => |*one| if (number == 0) &one.value else return null,
                .between => |*one| if (number == 0) &one.left else if (number == 1) &one.right else return null,
                .length => |*one| if (number == 0) &one.of else return null,
                .trace => |*one| if (number == 0) &one.of else return null,
                .byte => |*one| if (number == 0) &one.of else if (number == 1) &one.position else return null,
                .call => |*one| if (number < one.arguments.len) @constCast(&one.arguments[number]) else return null,
                inline .template, .print => |*one| if (number < one.parts.len) @constCast(&one.parts[number]) else return null,
                inline .pack, .list => |*one| if (number < one.values.len) @constCast(&one.values[number]) else return null,
                inline .read, .has, .value => |*one| return if (number == 0) .{ .variable = &one.from.of } else null,
                .unpack => |*one| return if (number == 0) .{ .variable = &one.from } else null,
                else => return null,
            };
            if (operand.* != .known) return .{ .operand = operand };
        }
    }
};
