//! Breaks the steps of right programs on purpose, to see that the verifier finds it.
//!
//! No program should ever make it speak, so nothing else would show that it still works. The first test has an example for each of its
//! messages. The others break every number and every type in turn, and at last anything at random.

const std = @import("std");
const files = @import("../source/files.zig");
const pipeline = @import("../pipeline.zig");
const trait_tests = @import("../trait_tests.zig");
const generic_tests = @import("../generic_tests.zig");
const generator = @import("../backend/generator.zig");
const Type = @import("../types/table.zig").Type;
const steps = @import("steps.zig");
const verifier = @import("verifier.zig");

/// A program that has every kind of step and every end of a block. The numbers of its functions are the order in which `main` reaches them.
const sample =
    \\struct P { x: int, y: byte = 7, init(x: int) { self.x = x; } }
    \\struct E { a: P, k: long, init(n: int) { if (n > 0) { self.a = P(n); } else self.a = P(1); let a = self.a; a.x += 1; } }
    \\fn main(): int { let e = E(3); let q = e.a; let sum = 0; for (i in 0..3) { sum += i; } if (sum > 2 && q.x != 1) sum = other(q, sum); return sum; }
    \\fn other(p: P, n: int): int {
    \\    let c = p.copy(); let d: double = n; let r = d * 2 + 1; let b = r as byte; let small = -n; let same = (n > 0) as bool;
    \\    switch (n) { case 1, 2: { return small; } case 3: { c.y = b; } }
    \\    let made = give(c); return made.x + ~n;
    \\}
    \\fn give(p: P): P { let r = P(p.x); heap(); return r; }
    \\struct H { n: int, init(n: int) { self.n = n; } deinit() { let k = self.n; } }
    \\struct T { n: int, lead: *H, h: H, init(l: *H) { self.n = 1; self.lead = l; self.h = H(1); } }
    \\fn heap(): int {
    \\    let h = new H(1); let t = T(h); t.h = H(2); t.lead = new H(3); let u = hand(new H(4)); t.lead.n = 5; let w: *H = u; delete w; if (may(t.lead.n) == undefined) return 1; return t.lead.n;
    \\}
    \\fn hand(u: *H): *H { let h = own(u); h.n += own(h).n; return u; }
    \\fn own(h: H): H { return h; }
    \\fn may(n: ?int): ?long { let a = n; if (a != undefined) a += 1; let there = a == undefined; let b: ?long = a ?? 2; return b; }
    \\fn nobody(): void { }
    \\struct L { h: ?H, next: ?*L, n: int, init(n: int, next: ?*L) { self.n = n; self.next = next; if (n > 1) self.h = H(n); } }
    \\fn find(n: int): ?*L { return if (n > 0) new L(n, undefined) else undefined; }
    \\fn list(one: ?L, last: ?*L): ?H {
    \\    let at = one; let h: ?H = undefined; while (at != undefined) { h = at.h; at = at.next; } if (h != undefined) h.n = 3;
    \\    let own: ?H = H(2); own = undefined; let l = find(3) ?? new L(1, undefined); l.next = last; let m = l.next?.h?.n ?? own?.n ?? 1; delete l; return one?.h;
    \\}
    \\exception XException impl Exception { A, B(left: int, far: long), pub fn message(self: XException): string { return "a"; } }
    \\enum Light { Red, Green }
    \\fn fails(n: int): XException!*H { let h = new H(n); errdefer delete h; if (n == 1) return XException.A; if (n == 2) return XException.B(n, 5); let k = try count(n); return h; }
    \\fn count(n: int): XException!int { let e: XException = XException.A; if (n == 0) return e; return n; }
    \\fn holds(n: int): XException!H { if (n == 0) return XException.A; return H(n); }
    \\fn cases(n: int): int {
    \\    let light = if (n > 1) Light.Red else Light.Green; let k = count(n) catch (e) switched(e); let h = holds(k) catch H(3);
    \\    let r = fails(h.n) catch return tries(1); delete r; count(k) catch 0; switch (light) { case Light.Red: { return 2; } case Light.Green: { return k; } }
    \\}
    \\struct V { h: H, n: int, init(n: int): XException!void { self.h = H(n); self.n = try count(n); } }
    \\fn tries(n: int): int { try { let w = new V(n); defer delete w; let v = V(count(n)); return v.n; } catch (e) { return switched(e); } }
    \\fn switched(e: XException): int { e.message(); switch (e) { case XException.A: { return 1; } case XException.B(left, _): { return left; } } }
    \\extern("c") fn look(p: ptr, work: (int) -> int): ?ptr;
    \\fn far(p: P): int { let a = look(p as ptr, tries); if (a == undefined) return 1; let q = a as P; show(p as ptr, q.x); return q.x + p.x; }
    \\extern("c") fn show(format: ptr, ...): void;
    \\struct N { name: string, nick: ?string, tag: Tag, init(name: string) { self.name = name; self.tag = Tag.Two(name, name + "t"); } }
    \\enum Tag { None, Two(a: string, b: string) }
    \\struct Twice { n: int, tag: Tag, h: H, init(n: int) { self.h = H(n); if (n > 1) self.tag = Tag.Two("a", "b"); self.tag = Tag.None; self.n = n; } }
    \\fn joins(s: string, n: int): string { let r = s + "a"; let old = r; for (i in 0..n) { r = r + s; } if (old < r) return old; return r; }
    \\fn parts(n: N): string {
    \\    let nick = n.nick; if (nick != undefined) return nick; let made = joins(n.name, 2); joins(made, 1); let other = n.copy(); other.name = made + n.name; other.nick = other.name;
    \\    let tag = other.tag; other.tag = Tag.None; switch (tag) { case Tag.None: { return "none"; } case Tag.Two(a, _): { return a; } }
    \\}
    \\fn shows(k: int, tag: Tag, m: ?int): string { let light = if (k > 1) Light.Red else Light.Green; let r = `${k}, ${light}`; r = `${r}${k > 1}`; let d: double = k; console.log(`${r}: ${d}`); console.log(light); return r; }
    \\fn callsShows(tag: Tag): string { return shows(1, tag, 2); }
    \\fn makesTag(): string { return callsShows(Tag.None); }
    \\fn bytes(p: ptr, s: string): int { let own = string.fromC(p); s = own + s; let k: str = "k"; if (k == s || s[own.length] == 'a') return s.length; return own.length; }
    \\fn rows(n: int, s: string): XException!int {
    \\    let a = [n, 2, 3]; let t = [s, s + "x"]; let z = [0; 8]; let u = [s; 2]; a[n] = a[1] + z[n]; t[0] = u[n];
    \\    let hs = [new H(1), new H(2)]; hs[0] = new H(try count(n)); let ms = [H(try count(n)); 2]; for (x in ms) { a[0] += x.n; }
    \\    return a[n] + hs[1].n;
    \\}
    \\fn callsRows(): int { return rows(1, "a") catch 0; }
    \\struct K impl Equal, Order, Hash { n: int, fn equals(self: K, o: K): bool { return self.n == o.n; } fn less(self: K, o: K): bool { return self.n < o.n; } fn hash(self: K): ulong { return self.n.hash(); } }
    \\fn keys(a: K, b: K): bool { return a != b || a >= b || seen(a) == "k".hash(); } fn seen(h: Hash): ulong { return h.hash(); }
;
const main = 0;
const init_e = 1;
const other = 2;
const init_p = 3;
const give = 4;
const heap = 5;
const init_h = 6;
const deinit_h = 7;
const init_t = 8;
const hand = 9;
const may = 10;
const nobody = 12;

const source: files.Source = .{ .name = "main.oz", .text = sample };

/// New steps for each break. All of them lie in the arena, so they can be changed.
fn made(arena: std.mem.Allocator) ![]steps.Function {
    return @constCast((try pipeline.checkFile(arena, source)).program.steps.functions);
}

/// The program of the sample, which `check` needs thousands of times.
var unchanged: ?steps.Program = null;

fn check(arena: std.mem.Allocator, functions: []const steps.Function) !?verifier.Fault {
    var program = unchanged orelse (try pipeline.checkFile(std.heap.page_allocator, source)).program.steps;
    unchanged = program;
    program.structs = try arena.dupe(?steps.Struct, program.structs);
    // A break can only reach the functions, so this one stands for a wrong number in a struct.
    if (functions[nobody].variables.len > 0) @constCast(program.structs)[struct_h].?.deinit = nobody;
    program.functions = functions;
    return verifier.check(arena, program);
}

/// The declarations of `H` and `Light`.
const struct_h = 5;
const light = 16;

const Kind = std.meta.Tag(@FieldType(steps.Step, "kind"));

/// The step of a kind in a function, by its position among them.
fn find(function: steps.Function, kind: Kind, position: usize) *steps.Step {
    var left = position;
    for (function.blocks) |block| for (@constCast(block.steps)) |*one| {
        if (one.kind != kind) continue;
        if (left == 0) return one;
        left -= 1;
    };
    unreachable;
}

/// Takes a step out. Those behind it move up.
fn remove(function: steps.Function, kind: Kind, position: usize) void {
    const wanted = find(function, kind, position);
    for (@constCast(function.blocks)) |*block| for (block.steps, 0..) |*one, i| if (one == wanted) {
        const all = @constCast(block.steps);
        std.mem.copyForwards(steps.Step, all[i .. all.len - 1], all[i + 1 ..]);
        block.steps = all[0 .. all.len - 1];
        return;
    };
}

fn named(function: steps.Function, name: []const u8) steps.VariableId {
    for (function.variables, 0..) |variable, id| if (std.mem.eql(u8, variable.name, name)) return @intCast(id);
    unreachable;
}

fn byName(all: []steps.Function, name: []const u8) *steps.Function {
    for (all) |*function| if (std.mem.eql(u8, function.name, name)) return function;
    unreachable;
}

fn ending(function: steps.Function, kind: std.meta.Tag(steps.End)) *steps.End {
    for (@constCast(function.blocks)) |*block| if (block.end == kind) return &block.end;
    unreachable;
}

const int_1: steps.Operand = .{ .known = .{ .type = .int, .value = .{ .whole = 1 } } };
const truth: steps.Operand = .{ .known = .{ .type = .bool, .value = .{ .truth = true } } };

/// One way to break the steps, and what the verifier has to say about it.
const Break = struct { []const u8, *const fn ([]steps.Function) void };

const breaks = [_]Break{
    .{ "this value can never be missing", struct {
        fn f(all: []steps.Function) void {
            find(all[may], .has, 0).kind.has.from.of = named(all[may], "there");
        }
    }.f },
    .{ "this value can never be missing", struct {
        fn f(all: []steps.Function) void {
            find(all[may], .value, 0).kind.value.from.of = named(all[may], "there");
        }
    }.f },
    .{ "there is no block", struct {
        fn f(all: []steps.Function) void {
            all[nobody].blocks = &.{};
        }
    }.f },
    .{ "a parameter is no variable", struct {
        fn f(all: []steps.Function) void {
            all[nobody].parameter_count = 1;
        }
    }.f },
    .{ "a variable has no type", struct {
        fn f(all: []steps.Function) void {
            @constCast(all[main].variables)[0].type = .void;
        }
    }.f },
    .{ "an object is made in the place of an address", struct {
        fn f(all: []steps.Function) void {
            find(all[init_t], .room, 0).kind.room.in.path = &.{1};
        }
    }.f },
    .{ "a plain value has a second name", struct {
        fn f(all: []steps.Function) void {
            @constCast(all[main].variables)[named(all[main], "sum")].is_name = true;
        }
    }.f },
    .{ "a parameter has an object of its own", struct {
        fn f(all: []steps.Function) void {
            @constCast(all[other].variables)[0].is_name = false;
        }
    }.f },
    .{ "the result is no variable of the function", struct {
        fn f(all: []steps.Function) void {
            all[other].result = 1;
        }
    }.f },
    .{ "a name for an object goes to a variable that has one", struct {
        fn f(all: []steps.Function) void {
            @constCast(all[give].variables)[all[give].result.?].is_name = true;
        }
    }.f },
    .{ "an `init` has no object", struct {
        fn f(all: []steps.Function) void {
            all[init_p].makes = 1;
        }
    }.f },
    .{ "an `init` has a result", struct {
        fn f(all: []steps.Function) void {
            all[init_e].result = 2;
        }
    }.f },
    .{ "the system cannot call this `main`", struct {
        fn f(all: []steps.Function) void {
            all[main].result = named(all[main], "e");
        }
    }.f },
    .{ "a call leads to no function", struct {
        fn f(all: []steps.Function) void {
            find(all[main], .call, 0).kind.call.function = 99;
        }
    }.f },
    .{ "a call leads to a function that is not in the program", struct {
        fn f(all: []steps.Function) void {
            find(all[main], .call, 0).kind.call.function = nobody;
        }
    }.f },
    .{ "a way leads to no block", struct {
        fn f(all: []steps.Function) void {
            ending(all[main], .goto).goto = 99;
        }
    }.f },
    .{ "a variable does not exist", struct {
        fn f(all: []steps.Function) void {
            find(all[main], .count, 0).kind.count.to = 99;
        }
    }.f },
    .{ "a known value does not belong to its type", struct {
        fn f(all: []steps.Function) void {
            find(all[init_p], .set, 1).kind.set.value.known.value.whole = 256;
        }
    }.f },
    .{ "a plain value has no fields", struct {
        fn f(all: []steps.Function) void {
            find(all[main], .read, 0).kind.read.from.of = named(all[main], "sum");
        }
    }.f },
    .{ "a field does not exist", struct {
        fn f(all: []steps.Function) void {
            @constCast(find(all[main], .read, 0).kind.read.from.path)[0] = 2;
        }
    }.f },
    .{ "the types are not the same", struct {
        fn f(all: []steps.Function) void {
            find(all[main], .assign, 0).kind.assign.value = truth;
        }
    }.f },
    .{ "an object is used like a number", struct {
        fn f(all: []steps.Function) void {
            const one = find(all[other], .copy, 0);
            const old = one.kind.copy;
            one.kind = .{ .assign = .{ .to = old.to, .value = .{ .copy = old.from } } };
        }
    }.f },
    .{ "a number is used like an object", struct {
        fn f(all: []steps.Function) void {
            find(all[other], .copy, 0).kind.copy = .{ .to = named(all[other], "small"), .from = named(all[other], "n") };
        }
    }.f },
    .{ "this calculation does not exist for its type", struct {
        fn f(all: []steps.Function) void {
            find(all[main], .between, 0).kind.between.sign = .@"&&";
        }
    }.f },
    .{ "this calculation does not exist for its type", struct {
        fn f(all: []steps.Function) void {
            find(all[other], .combined, 0).kind.combined.sign = .@"*";
        }
    }.f },
    .{ "this calculation does not exist for its type", struct {
        fn f(all: []steps.Function) void {
            find(all[other], .before, 0).kind.before.sign = .@"!";
        }
    }.f },
    .{ "a `fit` cannot do this conversion", struct {
        fn f(all: []steps.Function) void {
            const one = find(all[other], .cast, 0);
            const old = one.kind.cast;
            one.kind = .{ .fit = .{ .to = old.to, .value = old.value } };
        }
    }.f },
    .{ "an `as` cannot do this conversion", struct {
        fn f(all: []steps.Function) void {
            find(all[other], .cast, 0).kind.cast.value = truth;
        }
    }.f },
    .{ "a `set` has no field", struct {
        fn f(all: []steps.Function) void {
            find(all[init_p], .set, 0).kind.set.to.path = &.{};
        }
    }.f },
    .{ "an object is copied over itself", struct {
        fn f(all: []steps.Function) void {
            const one = &find(all[other], .copy, 0).kind.copy;
            one.from = one.to;
        }
    }.f },
    .{ "a call has another number of arguments than its function", struct {
        fn f(all: []steps.Function) void {
            const one = &find(all[main], .call, 1).kind.call;
            one.arguments = one.arguments[0..1];
        }
    }.f },
    .{ "an argument has another type than its parameter", struct {
        fn f(all: []steps.Function) void {
            @constCast(find(all[main], .call, 1).kind.call.arguments)[0] = int_1;
        }
    }.f },
    .{ "the result has no place", struct {
        fn f(all: []steps.Function) void {
            find(all[other], .call, 0).kind.call.to = null;
        }
    }.f },
    .{ "a function without a result gives one", struct {
        fn f(all: []steps.Function) void {
            find(all[main], .call, 0).kind.call.to = named(all[main], "sum");
        }
    }.f },
    .{ "the result has another type than its place", struct {
        fn f(all: []steps.Function) void {
            find(all[other], .call, 0).kind.call.to = named(all[other], "small");
        }
    }.f },
    .{ "a condition is no `bool`", struct {
        fn f(all: []steps.Function) void {
            ending(all[main], .branch).branch.condition = int_1;
        }
    }.f },
    .{ "a `case` can only compare whole numbers", struct {
        fn f(all: []steps.Function) void {
            ending(all[other], .choose).choose.value = truth;
        }
    }.f },
    .{ "the value of a `case` is not known", struct {
        fn f(all: []steps.Function) void {
            @constCast(ending(all[other], .choose).choose.cases)[0].value = .{ .copy = 1 };
        }
    }.f },
    .{ "a value stands in two cases", struct {
        fn f(all: []steps.Function) void {
            const cases = @constCast(ending(all[other], .choose).choose.cases);
            cases[1].value = cases[0].value;
        }
    }.f },
    .{ "this variable cannot become another name", struct {
        fn f(all: []steps.Function) void {
            find(all[main], .name, 0).kind.name.to = named(all[main], "e");
        }
    }.f },
    .{ "this variable is a name for two different things", struct {
        fn f(all: []steps.Function) void {
            find(all[init_e], .room, 1).kind.room.to = find(all[init_e], .room, 0).kind.room.to;
        }
    }.f },
    .{ "an object lies in itself", struct {
        fn f(all: []steps.Function) void {
            const one = &find(all[init_e], .room, 0).kind.room;
            one.in = .{ .of = one.to, .path = &.{} };
        }
    }.f },
    .{ "something is used before it has a value", struct {
        fn f(all: []steps.Function) void {
            remove(all[main], .assign, 0);
        }
    }.f },
    // Only one of the two ways to the end is broken here.
    .{ "something is used before it has a value", struct {
        fn f(all: []steps.Function) void {
            remove(all[init_e], .call, 1);
        }
    }.f },
    // An `init` that forgets a field, which `checks/fields.zig` would have found in a program.
    .{ "something is used before it has a value", struct {
        fn f(all: []steps.Function) void {
            remove(all[init_p], .set, 1);
        }
    }.f },
    .{ "a name is used before it names an object", struct {
        fn f(all: []steps.Function) void {
            remove(all[main], .name, 0);
        }
    }.f },
    .{ "nobody has begun to make this object", struct {
        fn f(all: []steps.Function) void {
            const one = find(all[main], .name, 0);
            const old = one.kind.name;
            one.kind = .{ .full = old.from };
        }
    }.f },
    .{ "an object is never finished", struct {
        fn f(all: []steps.Function) void {
            remove(all[init_e], .full, 1);
        }
    }.f },
    .{ "a new object is made over one that exists", struct {
        fn f(all: []steps.Function) void {
            find(all[other], .call, 0).kind.call.to = 0;
        }
    }.f },
    .{ "a new object is made over one of the arguments", struct {
        fn f(all: []steps.Function) void {
            const one = &find(all[other], .call, 0).kind.call;
            one.to = one.arguments[0].copy;
        }
    }.f },
    // The verifier asks this of a function in the program, and `nobody` is not in it.
    .{ "a `deinit` is not in the program", struct {
        fn f(all: []steps.Function) void {
            all[nobody].variables = all[init_h].variables[0..1];
        }
    }.f },
    .{ "a `deinit` does not fit its object", struct {
        fn f(all: []steps.Function) void {
            all[deinit_h].parameter_count = 0;
        }
    }.f },
    .{ "there is no `*` for a new object", struct {
        fn f(all: []steps.Function) void {
            find(all[heap], .new, 0).kind.new.to = named(all[heap], "t");
        }
    }.f },
    .{ "a variable without an object of its own ends", struct {
        fn f(all: []steps.Function) void {
            find(all[main], .name, 0).kind = .{ .end = named(all[main], "q") };
        }
    }.f },
    .{ "an object goes away without its end", struct {
        fn f(all: []steps.Function) void {
            find(all[heap], .drop, 0).kind.drop = named(all[heap], "t");
        }
    }.f },
    .{ "a name gives an object away", struct {
        fn f(all: []steps.Function) void {
            find(all[init_e], .name, 0).kind = .{ .move = .{ .to = .{ .of = 0, .path = &.{0} }, .from = named(all[init_e], "a") } };
        }
    }.f },
    .{ "a name gets an object", struct {
        fn f(all: []steps.Function) void {
            find(all[other], .copy, 0).kind = .{ .move = .{ .to = .{ .of = 0, .path = &.{} }, .from = named(all[other], "c") } };
        }
    }.f },
    .{ "an object goes to itself", struct {
        fn f(all: []steps.Function) void {
            const one = &find(all[heap], .move, 0).kind.move;
            one.to.of = one.from;
        }
    }.f },
    .{ "only an object from `new` can go to a function for good", struct {
        fn f(all: []steps.Function) void {
            const one = &@constCast(find(all[other], .call, 0).kind.call.arguments)[0];
            const id = one.copy;
            one.* = .{ .move = id };
        }
    }.f },
    .{ "an object never ends", struct {
        fn f(all: []steps.Function) void {
            remove(all[heap], .end, 1);
        }
    }.f },
    .{ "an object gets lost", struct {
        fn f(all: []steps.Function) void {
            const one = find(all[heap], .replace, 1);
            const old = one.kind.replace;
            one.kind = .{ .move = .{ .to = old.to, .from = old.from } };
        }
    }.f },
    // Twice the end of the same object.
    .{ "something is used before it has a value", struct {
        fn f(all: []steps.Function) void {
            const ends = find(all[heap], .end, 0).*;
            find(all[heap], .drop, 0).* = ends;
        }
    }.f },
    // Exceptions and cases.
    .{ "the exception is no variable of the function", struct {
        fn f(all: []steps.Function) void {
            byName(all, "fails").exception = 0;
        }
    }.f },
    .{ "the exception has another type", struct {
        fn f(all: []steps.Function) void {
            const one = byName(all, "count");
            one.exception = one.result;
            one.result = null;
        }
    }.f },
    .{ "only an enum has cases", struct {
        fn f(all: []steps.Function) void {
            const one = byName(all, "switched");
            find(one.*, .unpack, 0).kind.unpack.from = named(one.*, "left");
        }
    }.f },
    .{ "only an enum has cases", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "switched").*, .which, 0).kind.which.value = int_1;
        }
    }.f },
    .{ "a case does not exist", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "switched").*, .unpack, 0).kind.unpack.case = 0;
        }
    }.f },
    .{ "a case does not exist", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "fails").*, .pack, 0).kind.pack.case = 2;
        }
    }.f },
    .{ "a case gets another number of values than it carries", struct {
        fn f(all: []steps.Function) void {
            const one = &find(byName(all, "fails").*, .pack, 0).kind.pack;
            one.values = one.values[0..1];
        }
    }.f },
    .{ "nobody knows whether a call has failed", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "cases").*, .call, 0).kind.call.exception = null;
        }
    }.f },
    .{ "the result goes to the place of the exception", struct {
        fn f(all: []steps.Function) void {
            const one = &find(byName(all, "cases").*, .call, 0).kind.call;
            one.to = one.exception;
        }
    }.f },
    .{ "nobody asks whether a call has failed", struct {
        fn f(all: []steps.Function) void {
            const one = ending(byName(all, "cases").*, .failed);
            const next = one.failed.no;
            one.* = .{ .goto = next };
        }
    }.f },
    .{ "there is no call that could have failed", struct {
        fn f(all: []steps.Function) void {
            const one = byName(all, "switched");
            @constCast(one.blocks)[one.blocks.len - 1].end = .{ .failed = .{ .yes = 1, .no = 1 } };
        }
    }.f },
    .{ "a function that cannot fail gives an exception", struct {
        fn f(all: []steps.Function) void {
            ending(all[nobody], .@"return").* = .fail;
        }
    }.f },
    // Both ways behind a call that can fail, the wrong way round.
    .{ "something is used before it has a value", struct {
        fn f(all: []steps.Function) void {
            const one = &ending(byName(all, "fails").*, .failed).failed;
            std.mem.swap(steps.BlockId, &one.yes, &one.no);
        }
    }.f },
    // What an `errdefer` would have ended.
    .{ "an object never ends", struct {
        fn f(all: []steps.Function) void {
            remove(byName(all, "fails").*, .end, 0);
            remove(byName(all, "fails").*, .drop, 0);
        }
    }.f },
    .{ "something is used before it has a value", struct {
        fn f(all: []steps.Function) void {
            remove(byName(all, "count").*, .assign, 1);
            remove(byName(all, "count").*, .assign, 0);
        }
    }.f },
    // An `init` that can fail.
    .{ "an object never ends", struct {
        fn f(all: []steps.Function) void {
            remove(byName(all, "V.init").*, .end_in, 0);
        }
    }.f },
    .{ "something is used before it has a value", struct {
        fn f(all: []steps.Function) void {
            remove(byName(all, "V.init").*, .full, 0);
            remove(byName(all, "V.init").*, .call, 0);
        }
    }.f },
    .{ "an object never ends", struct {
        fn f(all: []steps.Function) void {
            remove(byName(all, "tries").*, .free, 0);
        }
    }.f },
    .{ "something is used before it has a value", struct {
        fn f(all: []steps.Function) void {
            remove(byName(all, "tries").*, .new, 0);
        }
    }.f },
    .{ "an object gets lost", struct {
        fn f(all: []steps.Function) void {
            const one = byName(all, "tries");
            find(one.*, .end, 0).kind = .{ .free = named(one.*, "w") };
        }
    }.f },
    .{ "only an `init` ends the fields of its object", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "V.init").*, .end_in, 0).kind.end_in.path = &.{};
        }
    }.f },
    .{ "a number is used like an object", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "V.init").*, .end_in, 0).kind.end_in.path = &.{1};
        }
    }.f },
    // Functions of C, and addresses.
    .{ "a C function has blocks", struct {
        fn f(all: []steps.Function) void {
            byName(all, "look").blocks = all[nobody].blocks;
        }
    }.f },
    .{ "no C function can be like this", struct {
        fn f(all: []steps.Function) void {
            const one = byName(all, "look");
            @constCast(one.variables)[one.result.?].type = .declared(0);
        }
    }.f },
    .{ "C gets something for which it has no type", struct {
        fn f(all: []steps.Function) void {
            const one = byName(all, "far");
            @constCast(find(one.*, .call, 1).kind.call.arguments)[1] = .{ .copy = named(one.*, "q") };
        }
    }.f },
    .{ "only an object has an address", struct {
        fn f(all: []steps.Function) void {
            const one = byName(all, "far");
            find(one.*, .address, 0).kind.address.of = find(one.*, .address, 0).kind.address.to;
        }
    }.f },
    .{ "only an address leads to an object", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "far").*, .at_address, 0).kind.at_address.address = .{ .known = .{ .type = .int, .value = .{ .whole = 1 } } };
        }
    }.f },
    .{ "an object at an address goes to a variable that has one", struct {
        fn f(all: []steps.Function) void {
            const one = byName(all, "far");
            find(one.*, .at_address, 0).kind.at_address.to = one.result.?;
        }
    }.f },
    // The trace.
    .{ "a trace is written that nobody reads", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "fails").*, .drop, 0).kind = .{ .note = .first };
        }
    }.f },
    .{ "a trace is a text", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "XException.trace").*, .trace, 0).kind.trace.to = 0;
        }
    }.f },
    .{ "only an exception has a trace", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "XException.trace").*, .trace, 0).kind.trace.of = .{ .known = .{ .type = .enumerated(light), .value = .{ .case = 0 } } };
        }
    }.f },
    // Texts.
    .{ "a template gives something else than a text", struct {
        fn f(all: []steps.Function) void {
            const one = byName(all, "shows");
            find(one.*, .template, 0).kind.template.to = named(one.*, "k");
        }
    }.f },
    .{ "a text goes to nobody", struct {
        fn f(all: []steps.Function) void {
            const one = byName(all, "shows");
            @constCast(find(one.*, .template, 0).kind.template.parts)[1] = .{ .move = named(one.*, "r") };
        }
    }.f },
    .{ "this value has no text", struct {
        fn f(all: []steps.Function) void {
            const one = byName(all, "shows");
            @constCast(find(one.*, .template, 0).kind.template.parts)[1] = .{ .copy = named(one.*, "tag") };
        }
    }.f },
    .{ "this value has no text", struct {
        fn f(all: []steps.Function) void {
            const one = byName(all, "shows");
            @constCast(find(one.*, .print, 0).kind.print.parts)[0] = .{ .copy = named(one.*, "m") };
        }
    }.f },
    .{ "only an `init` begins with an empty field", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "Twice.init").*, .blank, 0).kind.blank.path = &.{};
        }
    }.f },
    .{ "only a text can be empty from the beginning", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "Twice.init").*, .blank, 0).kind.blank.path = &.{2};
        }
    }.f },
    .{ "a parameter has a text of its own", struct {
        fn f(all: []steps.Function) void {
            const one = byName(all, "joins");
            @constCast(one.variables)[0].only_looks = false;
        }
    }.f },
    .{ "the result only looks at a text", struct {
        fn f(all: []steps.Function) void {
            const one = byName(all, "joins");
            @constCast(one.variables)[one.result.?].only_looks = true;
        }
    }.f },
    .{ "a text goes to nobody", struct {
        fn f(all: []steps.Function) void {
            const one = byName(all, "bytes");
            find(one.*, .length, 0).kind.length.of = .{ .move = named(one.*, "s") };
        }
    }.f },
    .{ "a text goes to nobody", struct {
        fn f(all: []steps.Function) void {
            const one = byName(all, "joins");
            find(one.*, .between, 0).kind.between.right = .{ .move = named(one.*, "s") };
        }
    }.f },
    .{ "a text is taken from somebody who has none", struct {
        fn f(all: []steps.Function) void {
            const one = byName(all, "joins");
            find(one.*, .between, 0).kind.between.left = .{ .move = named(one.*, "s") };
        }
    }.f },
    .{ "a text is taken from somebody who has none", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "parts").*, .value, 0).kind.value.takes_all = true;
        }
    }.f },
    .{ "nobody has a new text", struct {
        fn f(all: []steps.Function) void {
            const one = byName(all, "bytes");
            @constCast(one.variables)[find(one.*, .text_at, 0).kind.text_at.to].only_looks = true;
        }
    }.f },
    .{ "nobody has a new text", struct {
        fn f(all: []steps.Function) void {
            const one = byName(all, "parts");
            @constCast(one.variables)[find(one.*, .call, 1).kind.call.to.?].only_looks = true;
        }
    }.f },
    .{ "only a text has a length", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "bytes").*, .length, 0).kind.length.of = int_1;
        }
    }.f },
    .{ "only a text has bytes", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "bytes").*, .byte, 0).kind.byte.of = int_1;
        }
    }.f },
    .{ "a position is no whole number", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "bytes").*, .byte, 0).kind.byte.position = truth;
        }
    }.f },
    .{ "only an address leads to a text", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "bytes").*, .text_at, 0).kind.text_at.address = int_1;
        }
    }.f },
    .{ "nobody knows which element of an array is meant", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "rows").*, .read, 0).kind.read.from.index = null;
        }
    }.f },
    .{ "nobody knows which element of an array is meant", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "rows").*, .name, 0).kind.name.from.index = int_1;
        }
    }.f },
    .{ "an element does not exist", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "rows").*, .read, 0).kind.read.from.index = .{ .known = .{ .type = .int, .value = .{ .whole = 3 } } };
        }
    }.f },
    .{ "a position is no whole number", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "rows").*, .read, 1).kind.read.from.index = .{ .copy = named(byName(all, "rows").*, "s") };
        }
    }.f },
    .{ "an array gets another number of values than it has elements", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "rows").*, .list, 0).kind.list.values.len = 2;
        }
    }.f },
    .{ "only an array has elements", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "rows").*, .fill, 0).kind.fill.to = named(byName(all, "rows").*, "n");
        }
    }.f },
    .{ "only an array has elements", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "rows").*, .fill, 0).kind.fill.to = named(byName(all, "rows").*, "object");
        }
    }.f },
    .{ "a text goes to nobody", struct {
        fn f(all: []steps.Function) void {
            const one = find(byName(all, "rows").*, .fill, 1);
            const id = one.kind.fill.value.copy;
            one.kind.fill.value = .{ .move = id };
        }
    }.f },
    .{ "a name gives an object away", struct {
        fn f(all: []steps.Function) void {
            const one = find(byName(all, "rows").*, .list, 2);
            const id = one.kind.list.values[0].move;
            @constCast(one.kind.list.values)[0] = .{ .copy = id };
        }
    }.f },
    .{ "a variable without an object of its own ends", struct {
        fn f(all: []steps.Function) void {
            find(byName(all, "rows").*, .end_first, 0).kind.end_first.of = named(byName(all, "rows").*, "a");
        }
    }.f },
};

test "E0903: each way to break the steps is found" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(null, try check(arena.allocator(), try made(arena.allocator())));
    for (breaks, 0..) |one, number| {
        const functions = try made(arena.allocator());
        one[1](functions);
        errdefer std.debug.print("break {d}: {s}\n", .{ number, one[0] });
        const fault = try check(arena.allocator(), functions) orelse return error.NotFound;
        try std.testing.expectEqualStrings(one[0], fault.what);
    }
    var program = (try pipeline.checkFile(arena.allocator(), source)).program.steps;
    for ([_]usize{ 0, program.functions.len + 1 }) |used| {
        program.used = used;
        try std.testing.expect(try verifier.check(arena.allocator(), program) != null);
    }
    // This `main` cannot fail, so there is no exception whose `message` it would need.
    program = (try pipeline.checkFile(arena.allocator(), source)).program.steps;
    program.message = nobody;
    try std.testing.expect(try verifier.check(arena.allocator(), program) != null);
    // Every message of the verifier has to have an example here.
    var rest: []const u8 = @embedFile("verifier.zig") ++ @embedFile("verifier_ways.zig");
    while (std.mem.indexOf(u8, rest, "verifier.wrong(\"")) |at| {
        rest = rest[at + "verifier.wrong(\"".len ..];
        const message = rest[0..std.mem.indexOfScalar(u8, rest, '"').?];
        const has_example = for (breaks) |one| {
            if (std.mem.eql(u8, one[0], message)) break true;
        } else for (trait_tests.breaks) |one| {
            if (std.mem.eql(u8, one[0], message)) break true;
        } else for (generic_tests.breaks) |one| {
            if (std.mem.eql(u8, one[0], message)) break true;
        } else false;
        if (!has_example) {
            std.debug.print("no example for: {s}\n", .{message});
            return error.NoExample;
        }
    }
}

test "E0903: the message names the function, the block, the line and the step" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const functions = try made(arena.allocator());
    remove(functions[main], .name, 0);
    const fault = (try check(arena.allocator(), functions)).?;
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try fault.write(.{ .all = &.{source} }, &out.writer);
    try std.testing.expectEqualStrings(
        \\error E0903: a fault in the compiler, please report it with the program
        \\  main.oz:3, in `main`, block b6: a name is used before it names an object
        \\  value#4 = q.x
        \\
    , out.written());
}

/// Collects the addresses of everything with the type `Wanted` in the steps, wherever it stands.
fn collect(comptime Wanted: type, arena: std.mem.Allocator, found: *std.ArrayList(*Wanted), value: anytype) !void {
    const T = @typeInfo(@TypeOf(value)).pointer.child;
    if (T == Wanted) return found.append(arena, value);
    if (T == files.Range) return;
    switch (@typeInfo(T)) {
        .@"struct" => |form| inline for (form.fields) |field| try collect(Wanted, arena, found, &@field(value, field.name)),
        .@"union" => switch (value.*) {
            inline else => |*inner| if (@TypeOf(inner.*) != void) try collect(Wanted, arena, found, inner),
        },
        .optional => if (value.*) |*inner| try collect(Wanted, arena, found, inner),
        .pointer => |form| if (form.size == .slice) for (@constCast(value.*)) |*inner| try collect(Wanted, arena, found, inner),
        else => {},
    }
}

test "E0903: who has a text cannot be wrong, and no end of one can be missing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const program = (try pipeline.checkFile(arena.allocator(), source)).program.steps;
    var tried: usize = 0;
    for (program.functions, 0..) |function, number| {
        if (function.blocks.len == 0) continue;
        for (function.variables, 0..) |variable, id| {
            if (!program.hasText(variable.type)) continue;
            const functions = try made(arena.allocator());
            @constCast(functions[number].variables)[id].only_looks = !variable.only_looks;
            errdefer std.debug.print("`{s}` in `{s}`\n", .{ variable.name, function.name });
            if (try check(arena.allocator(), functions) == null) return error.NotFound;
            tried += 1;
        }
        var position: usize = 0;
        for (function.blocks) |block| for (block.steps) |one| if (one.kind == .end) {
            const functions = try made(arena.allocator());
            remove(functions[number], .end, position);
            errdefer std.debug.print("the end of `{s}` in `{s}`\n", .{ function.variables[one.kind.end].name, function.name });
            if (try check(arena.allocator(), functions) == null) return error.NotFound;
            position += 1;
            tried += 1;
        };
    }
    try std.testing.expect(tried > 40);
}

test "E0903: no number in a step can lead nowhere" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var kept: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer kept.deinit();
    const functions = try made(kept.allocator());
    var all: std.ArrayList(*u32) = .empty;
    for (functions) |*function| try collect(u32, kept.allocator(), &all, @constCast(&function.blocks));
    for (all.items, 0..) |one, position| {
        const own = one.*;
        one.* = 1_000_000;
        defer one.* = own;
        errdefer std.debug.print("number {d} of {d}\n", .{ position, all.items.len });
        _ = arena.reset(.retain_capacity);
        if (try check(arena.allocator(), functions) == null) return error.NotFound;
    }
    try std.testing.expect(all.items.len > 100);
}

/// Whether a type is that of the known number on the right of a `<<` or `>>`. It only counts how far to move, and can have any type (V4b).
fn isShift(functions: []const steps.Function, one: *const Type) bool {
    for (functions) |function| for (function.blocks) |block| for (block.steps) |*step| if (step.kind == .between) {
        const between = &step.kind.between;
        if ((between.sign == .@"<<" or between.sign == .@">>") and between.right == .known and &between.right.known.type == one) return true;
    };
    return false;
}

test "E0903: no variable and no known value can have another type" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var kept: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer kept.deinit();
    const functions = try made(kept.allocator());
    var all: std.ArrayList(*Type) = .empty;
    for (functions) |*function| {
        try collect(Type, kept.allocator(), &all, @constCast(&function.variables));
        try collect(Type, kept.allocator(), &all, @constCast(&function.blocks));
    }
    for ([_]Type{ .bool, .short, .ulong, .float, .declared(0), .declared(1), .enumerated(light) }) |other_type| {
        for (all.items, 0..) |one, position| {
            const own = one.*;
            if (own == other_type or isShift(functions, one)) continue;
            one.* = other_type;
            defer one.* = own;
            errdefer std.debug.print("type {d} of {d} as {any}\n", .{ position, all.items.len, other_type });
            _ = arena.reset(.retain_capacity);
            if (try check(arena.allocator(), functions) == null) return error.NotFound;
        }
    }
}

test "E0903: what the verifier accepts is also accepted by LLVM" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var folder = std.testing.tmpDir(.{});
    defer folder.cleanup();
    var random: std.Random.DefaultPrng = .init(7);
    const dice = random.random();
    var accepted: usize = 0;
    for (0..3000) |round| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const functions = try made(a);
        var all: std.ArrayList(*u32) = .empty;
        for (functions) |*function| try collect(u32, a, &all, function);
        for (0..dice.intRangeAtMost(usize, 1, 2)) |_| all.items[dice.uintLessThan(usize, all.items.len)].* = dice.uintLessThan(u32, 12);
        if (try check(a, functions) != null) continue;
        accepted += 1;
        var program = (try pipeline.checkFile(a, source)).program.steps;
        program.functions = functions;
        var reason: []const u8 = "";
        errdefer std.debug.print("round {d}: {s}\n", .{ round, reason });
        const path = try std.fmt.allocPrintSentinel(a, ".zig-cache/tmp/{s}/o", .{&folder.sub_path}, 0);
        const table = try std.fmt.allocPrintSentinel(a, ".zig-cache/tmp/{s}/t", .{&folder.sub_path}, 0);
        try generator.writeObject(a, program, .{ .all = &.{source} }, .{}, path, table, &reason);
    }
    // Some breaks give other steps that are right as well. Without any of them, this test would show nothing.
    try std.testing.expect(accepted > 100);
}
