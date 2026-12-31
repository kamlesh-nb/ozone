//! Prints the middle form, for `ozone build --steps` and for the tests.
//!
//! ```text
//! fn total(price: int, count: int): int
//! b0: value = call twice(price)
//!     result = value
//!     return
//! ```
//!
//! The form is that of section 7 of the design. Nothing reads the text again, so it only has to be clear to a person.

const std = @import("std");
const steps = @import("steps.zig");
const Type = @import("../types/table.zig").Type;

const Writer = std.Io.Writer;

/// Prints all functions, with an empty line between them.
pub fn program(out: *Writer, whole: steps.Program) Writer.Error!void {
    for (whole.functions[0..whole.used], 0..) |one, i| {
        if (i > 0) try out.writeAll("\n");
        try function(out, whole, one);
    }
}

fn function(out: *Writer, whole: steps.Program, one: steps.Function) Writer.Error!void {
    if (one.c) |c| try out.print("extern(\"{s}\") ", .{c.library});
    try out.print("fn {s}(", .{one.name});
    for (one.variables[0..one.parameter_count], 0..) |parameter, i| {
        try out.print("{s}{s}: ", .{ if (i == 0) "" else ", ", parameter.name });
        try typeName(out, whole, parameter.type);
    }
    if (one.c != null and one.c.?.takes_more) try out.writeAll(", ...");
    try out.writeAll("): ");
    if (one.exception) |exception| {
        try typeName(out, whole, one.variables[exception].type);
        try out.writeAll("!");
    }
    try typeName(out, whole, if (one.result) |result| one.variables[result].type else .void);
    try out.writeAll("\n");
    if (one.through) |position| try out.print("    function {d} of the table\n", .{position});
    for (one.blocks, 0..) |block, number| {
        try out.print("b{d}: ", .{number});
        for (block.steps) |one_step| {
            try step(out, whole, one, one_step);
            try out.writeAll("\n    ");
        }
        switch (block.end) {
            .@"return" => try out.writeAll("return\n"),
            .fail => try out.writeAll("fail\n"),
            .failed => |failed| try out.print("if failed goto b{d} else b{d}\n", .{ failed.yes, failed.no }),
            .goto => |to| try out.print("goto b{d}\n", .{to}),
            .branch => |branch| {
                try out.writeAll("if ");
                try operand(out, whole, one, branch.condition);
                try out.print(" goto b{d} else b{d}\n", .{ branch.yes, branch.no });
            },
            .choose => |choose| {
                try out.writeAll("case ");
                try operand(out, whole, one, choose.value);
                try out.writeAll(" of ");
                for (choose.cases) |case| {
                    try operand(out, whole, one, case.value);
                    try out.print(" goto b{d}, ", .{case.to});
                }
                try out.print("else b{d}\n", .{choose.otherwise});
            },
        }
    }
}

/// Prints one step. The verifier shows the step that is wrong with it.
pub fn step(out: *Writer, whole: steps.Program, in: steps.Function, one: steps.Step) Writer.Error!void {
    switch (one.kind) {
        .assign => |assign| {
            try out.print("{s} = ", .{in.variables[assign.to].name});
            try given(out, whole, in, assign.value, !in.variables[assign.to].only_looks);
        },
        .between => |between| {
            try out.print("{s} = ", .{in.variables[between.to].name});
            try operand(out, whole, in, between.left);
            try out.print(" {t} ", .{between.sign});
            try operand(out, whole, in, between.right);
        },
        .combined => |combined| {
            try out.print("{s} = ", .{in.variables[combined.to].name});
            if (!combined.product_first) {
                try operand(out, whole, in, combined.c);
                try out.print(" {t} ", .{combined.sign});
            }
            try operand(out, whole, in, combined.a);
            try out.writeAll(" * ");
            try operand(out, whole, in, combined.b);
            if (combined.product_first) {
                try out.print(" {t} ", .{combined.sign});
                try operand(out, whole, in, combined.c);
            }
        },
        .count => |count| try out.print("{s} = next {s}", .{ in.variables[count.to].name, in.variables[count.to].name }),
        .before => |before| {
            try out.print("{s} = {t}", .{ in.variables[before.to].name, before.sign });
            try operand(out, whole, in, before.value);
        },
        .fit => |fit| {
            try out.print("{s} = fit ", .{in.variables[fit.to].name});
            try given(out, whole, in, fit.value, !in.variables[fit.to].only_looks);
        },
        .cast => |cast| {
            try out.print("{s} = ", .{in.variables[cast.to].name});
            try operand(out, whole, in, cast.value);
            try out.writeAll(" as ");
            try typeName(out, whole, in.variables[cast.to].type);
        },
        .read => |read| {
            try out.print("{s} = {s}", .{ in.variables[read.to].name, copied(whole, in, read.to) });
            try place(out, whole, in, read.from);
        },
        .has => |has| {
            try out.print("{s} = has ", .{in.variables[has.to].name});
            try place(out, whole, in, has.from);
        },
        .value => |value| {
            try out.print("{s} = {s}value ", .{ in.variables[value.to].name, if (value.takes_all) "move " else copied(whole, in, value.to) });
            try place(out, whole, in, value.from);
        },
        .set => |set| {
            try out.writeAll("set ");
            try place(out, whole, in, set.to);
            try out.writeAll(" = ");
            try given(out, whole, in, set.value, true);
            if (set.ends_old) try out.writeAll(", end old");
        },
        .length => |length| {
            try out.print("{s} = length ", .{in.variables[length.to].name});
            try operand(out, whole, in, length.of);
        },
        .byte => |byte| {
            try out.print("{s} = ", .{in.variables[byte.to].name});
            try operand(out, whole, in, byte.of);
            try out.writeAll("[");
            try operand(out, whole, in, byte.position);
            try out.writeAll("]");
        },
        .text_at => |found| {
            try out.print("{s} = text at ", .{in.variables[found.to].name});
            try operand(out, whole, in, found.address);
        },
        .name => |name| {
            try out.print("{s} = name ", .{in.variables[name.to].name});
            try place(out, whole, in, name.from);
        },
        .room => |room| {
            try out.print("{s} = room ", .{in.variables[room.to].name});
            try place(out, whole, in, room.in);
        },
        .full => |full| {
            try out.writeAll("full ");
            try place(out, whole, in, full);
        },
        .new => |new| {
            try out.print("{s} = new ", .{in.variables[new.to].name});
            try typeName(out, whole, in.variables[new.to].type.bare());
        },
        .move => |move| {
            try place(out, whole, in, move.to);
            try out.print(" = move {s}", .{in.variables[move.from].name});
        },
        .replace => |replace| {
            try place(out, whole, in, replace.to);
            try out.print(" = move {s}, end old", .{in.variables[replace.from].name});
        },
        .end => |id| try out.print("end {s}", .{in.variables[id].name}),
        .template => |template| {
            try out.print("{s} = text of ", .{in.variables[template.to].name});
            try allParts(out, whole, in, template.parts);
        },
        .print => |line| {
            try out.writeAll("print ");
            try allParts(out, whole, in, line.parts);
        },
        .blank => |field| {
            try place(out, whole, in, field);
            try out.writeAll(" = blank");
        },
        .list => |list| {
            try out.print("{s} = [", .{in.variables[list.to].name});
            for (list.values, 0..) |value, i| {
                if (i > 0) try out.writeAll(", ");
                try given(out, whole, in, value, true);
            }
            try out.writeAll("]");
        },
        .fill => |fill| {
            try out.print("{s} = [", .{in.variables[fill.to].name});
            try given(out, whole, in, fill.value, true);
            // The verifier prints wrong steps as well, in which this can be anything.
            const structure = if (in.variables[fill.to].type.bare().declaration()) |id| whole.structs[id] else null;
            try out.print("; {d}]", .{if (structure) |array| array.length orelse 0 else 0});
        },
        .end_first => |some| try out.print("end first {s} of {s}", .{ in.variables[some.count].name, in.variables[some.of].name }),
        .end_in => |field| {
            try out.writeAll("end ");
            try place(out, whole, in, field);
        },
        .free => |id| try out.print("free {s}", .{in.variables[id].name}),
        .drop => |id| try out.print("drop {s}", .{in.variables[id].name}),
        .note => |how| try out.writeAll(switch (how) {
            .next => "note",
            .first => "note first",
            .again => "note again",
        }),
        .end_trace => |trace| try out.writeAll(if (trace.is_beneath) "end trace beneath" else "end trace"),
        .trace => |trace| {
            try out.print("{s} = trace of ", .{in.variables[trace.to].name});
            try operand(out, whole, in, trace.of);
        },
        .address => |address| try out.print("{s} = address of {s}", .{ in.variables[address.to].name, in.variables[address.of].name }),
        .at_address => |found| {
            try out.print("{s} = object at ", .{in.variables[found.to].name});
            try operand(out, whole, in, found.address);
        },
        .copy => |copy| try out.print("{s} = copy {s}", .{ in.variables[copy.to].name, in.variables[copy.from].name }),
        .call => |call| {
            if (call.to) |to| try out.print("{s} = ", .{in.variables[to].name});
            try out.print("call {s}(", .{whole.functions[call.function].name});
            for (call.arguments, 0..) |argument, i| {
                if (i > 0) try out.writeAll(", ");
                // The function gets the object itself and no copy.
                if (argument != .move and argument.kind(in.variables).isObjectOrMissing()) try out.writeAll("name ");
                try operand(out, whole, in, argument);
            }
            try out.writeAll(")");
            if (call.exception) |id| try out.print(" or {s}", .{in.variables[id].name});
        },
        .pack => |pack| {
            const enumeration = whole.enums[in.variables[pack.to].type.enumeration().?].?;
            try out.print("{s} = {s}.{s}(", .{ in.variables[pack.to].name, enumeration.name, enumeration.cases[pack.case].name });
            for (pack.values, 0..) |value, i| {
                if (i > 0) try out.writeAll(", ");
                try given(out, whole, in, value, true);
            }
            try out.writeAll(")");
        },
        .which => |which| {
            try out.print("{s} = case of ", .{in.variables[which.to].name});
            try operand(out, whole, in, which.value);
        },
        .unpack => |unpack| {
            const from = in.variables[unpack.from];
            const case = whole.enums[from.type.enumeration().?].?.cases[unpack.case];
            try out.print("{s} = {s}{s}.{s}.{s}", .{ in.variables[unpack.to].name, copied(whole, in, unpack.to), from.name, case.name, case.carries[unpack.position].name });
        },
    }
}

fn typeName(out: *Writer, whole: steps.Program, id: Type) Writer.Error!void {
    const number = id.bare().declaration() orelse id.bare().enumeration() orelse return out.writeAll(id.text(&.{}));
    if (id.hasQuestion()) try out.writeAll("?");
    if (id.hasStar()) try out.writeAll("*");
    try out.writeAll(if (whole.structs[number]) |one| one.name else whole.enums[number].?.name);
}

fn place(out: *Writer, whole: steps.Program, in: steps.Function, one: steps.Place) Writer.Error!void {
    try out.writeAll(in.variables[one.of].name);
    var kind = in.variables[one.of].type;
    for (one.path) |position| {
        const structure = whole.structs[kind.bare().declaration().?].?;
        const field = structure.fields[position];
        kind = field.type;
        if (structure.length == null) {
            try out.print(".{s}", .{field.name});
            continue;
        }
        try out.writeAll("[");
        if (one.index) |index| try operand(out, whole, in, index);
        try out.writeAll("]");
    }
}

/// A value that goes to somebody who has it from then on, if `to_stay`. The bytes of a text are copied for that, and this is written in front of it.
fn given(out: *Writer, whole: steps.Program, in: steps.Function, one: steps.Operand, to_stay: bool) Writer.Error!void {
    if (one == .copy and to_stay and whole.hasText(in.variables[one.copy].type)) try out.writeAll("copy ");
    try operand(out, whole, in, one);
}

fn allParts(out: *Writer, whole: steps.Program, in: steps.Function, parts: []const steps.Operand) Writer.Error!void {
    for (parts, 0..) |part, i| {
        if (i > 0) try out.writeAll(", ");
        try operand(out, whole, in, part);
    }
}

/// The same word for a step that takes a value out of something else and puts it into this variable.
fn copied(whole: steps.Program, in: steps.Function, to: steps.VariableId) []const u8 {
    return if (whole.hasText(in.variables[to].type) and !in.variables[to].only_looks) "copy " else "";
}

fn operand(out: *Writer, whole: steps.Program, in: steps.Function, one: steps.Operand) Writer.Error!void {
    switch (one) {
        .known => |known| if (known.value == .case) {
            const enumeration = whole.enums[known.type.withoutQuestion().enumeration().?].?;
            try out.print("{s}.{s}", .{ enumeration.name, enumeration.cases[known.value.case].name });
        } else if (known.value == .function) {
            try out.writeAll(whole.functions[known.value.function].name);
        } else try known.value.write(out),
        .copy => |id| try out.writeAll(in.variables[id].name),
        .move => |id| try out.print("move {s}", .{in.variables[id].name}),
    }
}
