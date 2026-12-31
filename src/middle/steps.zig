//! The middle form: each function as a list of blocks with simple steps.
//!
//! `builder.zig` makes it from the tree, `printer.zig` shows it, and `backend/generator.zig` translates it for LLVM. In between,
//! the summaries and checks work on it, because here every way through a function can be followed and each thing that happens
//! is a step of its own. There are no expressions in expressions: a value in between has a variable.
//!
//! There are only the steps that some part of the language needs by now. Section 4 of the design has the whole list.

const std = @import("std");
const files = @import("../source/files.zig");
const tree = @import("../syntax/tree.zig");
const Value = @import("../types/constants.zig").Value;
const Type = @import("../types/table.zig").Type;

pub const FunctionId = u32;
pub const VariableId = u32;
pub const BlockId = u32;

pub const Program = struct {
    /// All functions. `main` is the first one, and behind it stand those that it can reach.
    functions: []const Function,
    /// How many of them `main` can reach. Only these go into the finished program, but a check looks at the others as well.
    used: usize,
    /// For each declaration of the file, how its objects lie in memory. Null if it is no struct.
    structs: []const ?Struct,
    /// For each declaration of the file, its cases. Null if it is no enum and no exception.
    enums: []const ?Enum,
    /// The `message` of the exception that `main` can give, for the case that it does (R16). Null if `main` cannot fail.
    message: ?FunctionId = null,
    /// Whether anything reads a trace. If not, there is no `note` and no `end trace` in the program (R15).
    has_traces: bool = false,
    /// For each struct that becomes a value of a trait somewhere, the functions that a call through this trait leads to.
    tables: []const Table = &.{},

    /// The table of a struct for a trait. Null if none of its objects is ever used in this way.
    pub fn table(program: Program, structure: u32, trait: u32) ?Table {
        for (program.tables) |one| if (one.structure == structure and one.trait == trait) return one;
        return null;
    }

    /// Whether this is a trait, also with a `*` or a `?`. Such a value has the address of an object and that of a table.
    pub fn isTrait(program: Program, kind: Type) bool {
        return if (kind.bare().declaration()) |id| program.structs[id].?.is_trait else false;
    }

    /// Whether an object of the type `from` can go as it is to where a `to` is needed: it is the same type, or one of the two is a trait that the
    /// other one has.
    pub fn isSameObject(program: Program, to: Type, from: Type) bool {
        if (to.bare() == from.bare()) return true;
        const a = to.bare().declaration() orelse return false;
        const b = from.bare().declaration() orelse return false;
        return if (program.structs[a].?.is_trait) program.table(b, a) != null else program.structs[b].?.is_trait;
    }

    /// Whether a plain value of this type can have memory of its own, for the text in it. Such a value has an end like an object, but nobody can notice
    /// when that is.
    pub fn hasText(program: Program, kind: Type) bool {
        if (kind.hasStar()) return false;
        const inner = kind.withoutQuestion();
        return inner == .string or if (inner.enumeration()) |id| program.enums[id].?.has_text else false;
    }
};

/// The fields of a struct, in the order in which they are written and in which they lie in memory.
pub const Struct = struct {
    name: []const u8,
    fields: []const Field,
    /// The function that runs when an object ends, in front of the ends of its fields (M18).
    deinit: ?FunctionId = null,
    /// Whether anything happens when an object ends: because of its `deinit`, or because of a field, which can also be a text.
    needs_end: bool = false,
    /// For an array, the number of its elements. Its only field stands for all of them then.
    length: ?u32 = null,
    /// Whether this is a trait. It has no fields, and nobody knows how large its objects are.
    is_trait: bool = false,
    /// Whether this is the `T` of generic code, which never becomes part of the finished program.
    is_parameter: bool = false,
};

/// The functions of a struct for one of its traits, in the order of the trait.
pub const Table = struct {
    structure: u32,
    trait: u32,
    functions: []const FunctionId,
    /// Whether a function that runs makes such a value. If only one does that nobody calls, the table is not in the finished program.
    is_used: bool,
};
pub const Field = struct { name: []const u8, type: Type };

/// The cases of an enum or an exception, in the order in which they are written, which gives them their numbers. `has_text` says that some case carries a
/// text, or another enum that does.
pub const Enum = struct { name: []const u8, cases: []const EnumCase, has_text: bool = false, is_exception: bool = false };
/// `carries` has the values of a case, all of them plain.
/// `text` is what `${ }` shows (G9).
pub const EnumCase = struct { name: []const u8, text: []const u8 = "", carries: []const Field };

pub const Function = struct {
    name: []const u8,
    /// Where it stands in the source, which says in which file its lines are.
    at: files.Range = .{ .start = 0, .end = 0 },
    /// First the parameters, then the other variables of the source, then what the compiler has added.
    variables: []const Variable,
    parameter_count: u32,
    /// The variable whose value the function gives back, or null if it gives nothing. If it is a name, the object belongs to an argument (M12).
    result: ?VariableId,
    /// The variable with the exception that the function gives where a block ends with `fail`. Null if it cannot fail.
    exception: ?VariableId = null,
    /// For an `init`, the declaration of its struct. The first variable is then `self`, whose fields are still empty.
    makes: ?u32 = null,
    /// The function begins with the first block.
    blocks: []const Block,
    /// How many of the variables stand in the source. The compiler has added those behind them.
    written: u32 = 0,
    /// What is different for a C function, which has no blocks and no other variables than its parameters and its result.
    c: ?ForC = null,
    /// For a function that is called through a trait, its position in the tables. It has no blocks, and its first parameter is a value of the trait.
    through: ?u32 = null,
    /// Whether it is a function that a `T` has because of a `where`. It has no blocks either, and is never in the program, as each copy calls the one of its type.
    is_promised: bool = false,
    /// Whether it is a copy of generic code for some types.
    is_copy: bool = false,
};

/// The name of the library stands behind `extern`, without its quotes. With `takes_more`, a call can have more arguments than there are parameters (FF2).
/// `at` is the name of the function in its declaration, for a message of the linker.
pub const ForC = struct {
    library: []const u8,
    takes_more: bool,
    at: files.Range,

    /// Whether it is no function of C at all, but a few instructions for the library (`backend/instructions.zig`). They read and write bytes, and never end anything.
    pub fn isInstruction(one: ForC) bool {
        return std.mem.eql(u8, one.library, "ozone");
    }
};

pub const Variable = struct {
    /// Different from all others of the function: the second `a` is called `a#2`. No name of a program can look like that.
    name: []const u8,
    type: Type,
    /// Whether it is only another name for an object that lies somewhere else, which means that it has its address. A parameter for an
    /// object always is one.
    is_name: bool = false,
    /// Whether it is a `const`, whose object cannot be changed through any of its names (V11a).
    is_constant: bool = false,
    /// For a value with a text: whether it only looks at the bytes of another one, which exists for as long as this one is used. It never ends then.
    /// `texts.zig` decides it, except for a parameter, which always looks at what the caller has.
    only_looks: bool = false,
    /// Whether it is a parameter with an object that lies in the place of the caller and belongs to this function from the call on. This is the `x` of
    /// `fn wrap<T>(x: T): Box<T>` for `T = User` (N4a). The function moves it to somewhere else on every way.
    is_taken: bool = false,
};

/// A field in an object, by the positions of the fields that lead to it: `line.start.x`. Without them, it is what the variable has. The way can
/// lead through a `*User`, whose address is followed then. If the last field is that of an array, `index` says which element is meant. No other field
/// on the way is that of an array: the element gets a name first.
pub const Place = struct { of: VariableId, path: []const u32, index: ?Operand = null };

/// Steps that run one after the other, and where the program goes on behind them.
pub const Block = struct { steps: []const Step, end: End };

pub const End = union(enum) {
    /// Ends the function. Its result is in the variable `Function.result`.
    @"return",
    /// Ends the function with an exception, which is in the variable `Function.exception`. There is no result then.
    fail,
    goto: BlockId,
    /// Goes to `yes` if the `bool` is true, and to `no` otherwise.
    branch: struct { condition: Operand, yes: BlockId, no: BlockId },
    /// Goes to the block of the case that has the value, and to `otherwise` if there is none. No value stands in two cases.
    choose: struct { value: Operand, cases: []const Case, otherwise: BlockId },
    /// Goes to `yes` if the call in front of it has given an exception, and to `no` if it has given its result. It stands behind each call that can
    /// fail, and only there.
    failed: struct { yes: BlockId, no: BlockId },

    pub const Case = struct { value: Operand, to: BlockId };
};

pub const Step = struct {
    /// The piece of the source from which the step was made.
    at: files.Range,
    kind: union(enum) {
        /// `x = value`. For an object, the only such value is `undefined`.
        assign: struct { to: VariableId, value: Operand },
        /// `x = a + b`. Both sides have the same type, except for `<<` and `>>`. The program stops here if the result does not fit
        /// (V4), if it divides by zero (V5), or if it moves by too many bits (V4b).
        between: struct { to: VariableId, sign: tree.Sign, left: Operand, right: Operand },
        /// `x = a * b + c` for numbers with a point, which may be rounded only once (V4e). The four forms are `a * b + c`, `a * b - c`,
        /// `c + a * b` and `c - a * b`, and the product stands on the left in the first two. All types are the same.
        combined: struct { to: VariableId, sign: tree.Sign, product_first: bool, a: Operand, b: Operand, c: Operand },
        /// `i = next i`: counts on by one in a `for (i in a..b)`. The end of the loop lies behind it, so it always fits.
        count: struct { to: VariableId },
        /// `x = -a`, and the same with `!` and `~`. `-a` can stop the program.
        before: struct { to: VariableId, sign: tree.Before, value: Operand },
        /// `x = fit a`: a conversion that happens by itself, to a type that has every value of the old one. This can also be a `?int` for an `int`.
        fit: struct { to: VariableId, value: Operand },
        /// `x = a as byte`, which can stop the program (V6).
        cast: struct { to: VariableId, value: Operand },
        /// `x = p.y`: copies a plain value out of an object.
        read: struct { to: VariableId, from: Place },
        /// `x = has a`: whether a value that can be missing is there. If the block ends with a question for `x`, the checks know the answer on both ways.
        has: struct { to: VariableId, from: Place },
        /// `x = value a`: takes a plain value out of a `?T`. An object is taken out by a `name` or a `move`. The checks make sure that it is there.
        /// With `takes_all`, `a` had a text and has nothing afterwards.
        value: struct { to: VariableId, from: Place, takes_all: bool = false },
        /// `set p.y = v`: puts a plain value into an object. With `ends_old`, the field has a text already, which ends.
        set: struct { to: Place, value: Operand, ends_old: bool = false },
        /// `x = name p.start`: `x` becomes another name for an object, or for nothing if `x` is a `?User` and the object is missing. If `x` is a `Shape`,
        /// the object can be a `Square`. It can also be the other way round, and then `x` is a `?Square` and has nothing if the object is something else.
        name: struct { to: VariableId, from: Place },
        /// `x = room p.start`: the same for an object that is only going to be made there. `full` follows when it is.
        room: struct { to: VariableId, in: Place },
        /// `full p.start`: the object is complete. In a `?User`, it is there from now on. Elsewhere, only the checks need to know it.
        full: Place,
        /// `x = new User`: gets memory for an object, whose fields are still empty. The program stops if there is none (M4).
        new: struct { to: VariableId },
        /// `p.start = move x`: what `x` has goes to a place that has nothing yet, and `x` has nothing afterwards. This is so for a `*User` and
        /// for a whole object. A `User` can go to a `?User`, and also the other way if the checks know that it is there. A `*Square` can go to a `*Shape`.
        move: Move,
        /// `p.start = move x, end old`: the same for a place that has something, which ends first (M5b, M23).
        replace: Move,
        /// `end x`: the object of `x` ends, with its `deinit` and its fields. One from `new` also gives its memory back. Nothing happens if `x` is `undefined`.
        end: VariableId,
        /// `end self.name`: what a field has ends, and the field is empty afterwards. Only an `init` that fails has it, for what it has made so far (R17).
        end_in: Place,
        /// `x = text of a, b`: one text of several values, one behind the other. Each is a number, a `bool`, a text or an enum without content.
        template: struct { to: VariableId, parts: []const Operand },
        /// `a = [x, y]`: puts all elements into a new array. An object moves there, as with `move`.
        list: struct { to: VariableId, values: []const Operand },
        /// `a = [x; 512]`: gives each element of a new array the same plain value.
        fill: struct { to: VariableId, value: Operand },
        /// `end first i of a`: the first elements of an array end that could not be completed.
        end_first: struct { of: VariableId, count: VariableId },
        /// `print a, b`: writes a line of the same (V7k).
        print: struct { parts: []const Operand },
        /// A field of an `init` begins with texts that are empty and need no memory, so that it can end or get another value wherever that is asked for.
        blank: Place,
        /// `free x`: gives back the memory of a `new` whose `init` has failed. There is no object in it that could end.
        free: VariableId,
        /// `drop x`: a variable for a `*User` goes away, or one for an object whose end does nothing. Only the checks need to know it.
        drop: VariableId,
        /// `x = address of p`: gives the address of an object as a plain value (FF7). What happens through it is not followed (M15).
        address: struct { to: VariableId, of: VariableId },
        /// `x = object at a`: `x` becomes a name for the object that lies at an address. No check knows which one it is.
        at_address: struct { to: VariableId, address: Operand },
        /// `x = copy p`: copies a whole object into the one that `x` has or names.
        copy: struct { to: VariableId, from: VariableId },
        /// `x = call f(..)`. Without a `to`, there is no result, or nobody needs it. A function that can fail gives its result to `to` or its exception to
        /// `exception`, and the block ends with `failed`. The other one of the two has nothing.
        call: struct { to: ?VariableId, function: FunctionId, arguments: []const Operand, exception: ?VariableId = null },
        /// `x = Shape.Rect(w, h)`: a case with what it carries. One that carries nothing is a known value.
        pack: struct { to: VariableId, case: u32, values: []const Operand },
        /// `x = case of e`: the number of the case.
        which: struct { to: VariableId, value: Operand },
        /// `x = e.Rect.width`: takes out what a case carries. A block that does it is only reached if `e` has this case.
        unpack: struct { to: VariableId, from: VariableId, case: u32, position: u32 },
        /// `x = length s`: the number of bytes in a text (V7j).
        length: struct { to: VariableId, of: Operand },
        /// `x = s[i]`: a byte of a text. The program stops if the position is outside of it (V7j).
        byte: struct { to: VariableId, of: Operand, position: Operand },
        /// `x = text at p`: a new text with the bytes at an address, up to the first 0 (FF5).
        text_at: struct { to: VariableId, address: Operand },
        /// `note`: this line joins the trace of an exception (R12).
        note: Note,
        /// `end trace` and `end trace beneath`: a `catch` is over, and with it the trace of its exception. If another exception leaves the `catch`, its own
        /// trace is newer and stays, so the one beneath it goes away.
        end_trace: struct { is_beneath: bool },
        /// `x = trace of e`: the text of the newest trace, which is that of the exception in the `catch` around this place (R14). `e` is only there for the
        /// checks, as no value knows its trace.
        trace: struct { to: VariableId, of: Operand },
    },
};

/// How a line joins a trace. Traces lie above each other, because what runs in a `catch`, or while an exception is on its way, can have exceptions too.
pub const Note = enum(u32) {
    /// The line joins the newest trace.
    next,
    /// A new trace begins with it, above the others.
    first,
    /// The same, but the new one begins with all lines of the one below: a `return` in a `catch` (R13).
    again,
};

/// The place that a step works with, if it has one that can be an element.
pub fn placeIn(one: Step) ?Place {
    return switch (one.kind) {
        inline .read, .has, .value, .name => |inner| inner.from,
        inline .set, .move, .replace => |inner| inner.to,
        .room => |room| room.in,
        .full, .blank, .end_in => |place| place,
        else => null,
    };
}

/// The object that a variable has, and where it goes.
pub const Move = struct { to: Place, from: VariableId };

/// What a step works with.
pub const Operand = union(enum) {
    known: struct { type: Type, value: Value },
    /// A copy of what is in a variable. For an object, that is its address, since a function gets the same object (M5). For a text, the bytes are only
    /// copied if it goes to somebody who has it from then on.
    copy: VariableId,
    /// The `*User` that is in a variable. The function that gets it is responsible from then on, and the variable has nothing any more (M10). A text goes to a
    /// variable, a field or a case in the same way, instead of being copied.
    move: VariableId,

    /// The type of the value, in the function to which it belongs. A copy of a `*User` only uses the object.
    pub fn kind(operand: Operand, variables: []const Variable) Type {
        return switch (operand) {
            .known => |known| known.type,
            .copy => |id| variables[id].type.withoutStar(),
            .move => |id| variables[id].type,
        };
    }
};
