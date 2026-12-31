# The Ozone Language

Draft of the new specification: complete, chapters 1 to 17. Each chapter shows programs first and then gives the rules.

Every sample is a complete program, and `// prints:` says what it prints. Under **Wrong** is a program that has to be refused, with the
error in the line where it is expected. Samples marked **new** follow a rule that the old
compiler does not know. What is decided and what is still open is at the end.

## What Ozone is

**Ozone is a better TypeScript for servers and web apps.** It looks familiar on the first day: `let`, `const`, `=>`, `` `${x}` ``, `??`, `?.`,
`async` and `await`. It differs where TypeScript lets faults through, and these differences are what there is to learn:

| In TypeScript                                                  | In Ozone                                                                         | Chapter |
| -------------------------------------------------------------- | -------------------------------------------------------------------------------- | ------- |
| Any call can throw, and its type does not say so.              | The type says what can go wrong, and nobody can overlook it.                     | 7       |
| `null` and `undefined`, and `any` or `!` switch the check off. | Only `undefined`, only with a `?` in the type, and no way around the check.      | 7       |
| `0` and `""` count as false in an `if`.                        | A condition is a `bool`.                                                         | 5       |
| One type `number`, which rounds money and large numbers.       | `int`, `long`, `double`, `decimal`. What does not fit is an error.               | 2       |
| A `const` object can still be changed.                         | `const` protects the object too.                                                 | 2       |
| A forgotten `break` runs into the next `case`.                 | Each `case` stands alone, and every case of an enum has to be there.             | 5, 8    |
| Types are gone when the program runs, so `as` can lie.         | Types are real. `as` between types of a trait gives `undefined` if it is wrong.  | 9       |
| A forgotten `await` and a failed promise can go unnoticed.     | Without `await` it does not build, and every exception of a task is handled.     | 10      |
| A garbage collector decides when memory is freed.              | What you make with `new`, you `delete`. Everything else ends by itself, at once. | 4       |
| Needs Node or a browser to run.                                | One small program in machine code.                                               | 1       |

The rule for every decision in this document: keep what a TypeScript developer knows if it is good, and change it if it lets faults through.

### The first hour

What you know under another name:

| You are used to                        | In Ozone                                                         |
| -------------------------------------- | ---------------------------------------------------------------- |
| `function add(a: number): number`      | `fn add(a: int): int`                                            |
| `class`, `constructor`, `this`         | `struct`, `init`, `self`                                         |
| `interface`, `implements`              | `trait`, `impl`                                                  |
| `new User()`, always                   | `User()`. `new` only if the object is to outlive its block (4.1) |
| `number[]` that grows                  | `List<int>`. `[1, 2, 3]` is an array with a fixed length         |
| `{ x: 1 }`                             | `Point { x: 1 }`, with the name of the struct                    |
| `null`, `x!`                           | `undefined`, and a check (7.1)                                   |
| `string \| undefined`, `name?: string` | `?string`                                                        |
| `===`, `!==`                           | `==`, `!=`, which never convert                                  |
| `ok ? a : b`                           | `if (ok) a else b`                                               |
| `for (const x of xs)`                  | `for (x in xs)`                                                  |
| `i++`                                  | `i += 1`                                                         |
| `throw new Error("..")`                | `return ShopException.NotFound;` (7.2)                           |
| `Promise.all(..)`                      | `spawn` and `await`, or `concurrency.map` (10.2)                 |
| `export`, `import .. from "./shop"`    | `pub`, `import .. from shop;`                                    |
| `(n: number) => number` as a type      | `(int) -> int`                                                   |

Whoever writes the form on the left out of habit gets a message that names the one on the right.

## 1. A program

```ozone
fn main(): void {
    let name = "Ozone";
    console.log(`Hello, ${name}!`);     // prints: Hello, Ozone!
}
```

- **P1.** A program begins with `main`, which has no parameters. It returns `void`, or an `int` that is the exit status. It can be `async` (chapter 10) and can fail (R16).
- **P2.** `let` declares a variable that can change, `const` one that cannot. Both have a value from the start.
- **P3.** The type follows from the value, or is written: `let n: long = 5;`.
- **P4.** A variable is declared before it is used, and only once in a block. The parameters belong to the block of the function. Functions and types can stand
  in any order.
- **P5.** If a program stops because of a fault, such as a position outside of an array, it names the file and the line, also with `--release`:
  `shop.ky:42: position 7 is outside of an array with 3 values`. The call stack follows. This ends the whole program, and `defer` does not run. What can happen in
  normal use, such as wrong input, has to be an exception (chapter 7). The exit status is 1.
- **P5a.** Functions that call each other too deeply are such a fault: `shop.ky:12: functions call each other too deeply`. Normal calls take no time for it, as the
  system notices the end of the stack by itself.
- **P6.** A program is compiled to machine code for macOS, Linux and Windows.

## 2. Values

```ozone
fn main(): void {
    let count = 3;              // int
    let price = 19.99m;         // decimal, exact
    let ratio = 0.5;            // double
    let ready = true;           // bool
    let big: long = count;      // an int always fits into a long

    console.log(price * 3m);    // prints: 59.97
    console.log(count / 2);     // prints: 1
    console.log(big + 1);       // prints: 4
    console.log(300 as byte);   // prints: 44
    if (ready) { console.log(ratio); }      // prints: 0.5
}
```

| Type                              | What it holds                                        |
| --------------------------------- | ---------------------------------------------------- |
| `bool`                            | `true` or `false`                                    |
| `sbyte`, `short`, `int`, `long`   | whole numbers with 8, 16, 32 and 64 bits             |
| `byte`, `ushort`, `uint`, `ulong` | the same without a sign                              |
| `float`, `double`                 | numbers with a point, 32 and 64 bits                 |
| `decimal`                         | exact numbers for money, 128 bits                    |
| `string`                          | text in UTF-8                                        |
| `str`                             | text that is written in the program, such as `"abc"` |
| `ptr`                             | an address, for C and the system                     |

- **V0.** These are the only names of these types. There is no second one such as `i32` or `u8`.
- **V1.** A whole number is an `int` and one with a point a `double`, unless the place asks for another type.
- **V1a.** A number that is written next to another value takes the type of that value if it fits: with `b: byte`, `b + 1` is a `byte`. Otherwise V1 counts.
- **V2.** A number becomes another type by itself only if every value fits: `int` to `long`, `double` or `decimal`, `uint` to `long`. Otherwise it
  needs `as`. One case is an error although it fits: `let d: double = 1 / 2;`, since the division of whole numbers drops the rest.
- **V3.** A number that is known to be too large is an error while compiling: `let a: int = 2147483647 + 1;`. A calculation of written numbers alone may
  not wrap around either, so `let b: byte = 200 + 100;` is an error. With anything else in it, such as the name of a constant, V4 counts.
- **V4.** While the program runs, `+`, `-` and `*` stop it if the result does not fit into a type with a sign. Types without a sign wrap around, as
  hashes and file formats need it.
- **V4a.** Two different types are calculated and compared in the smallest type that holds both, so `-4 < 3` is true for every pair of types. If
  there is none, as for `long` and `ulong`, it needs `as`.
- **V4b.** `a << n` and `a >> n` have the type of `a`, and bits that are pushed out are lost. If `n` is negative or not smaller than the number of bits
  of `a`, the program stops.
- **V4c.** `%` has the sign of the left side, as in TypeScript: `-7 % 3` is -1. `-` before a value needs a type with a sign.
- **V4d.** `a += b` means `a = a + b`, with the same types and the same checks. So do `-=`, `*=`, `/=`, `%=`, `&=`, `|=`, `^=`, `<<=` and `>>=`. What stands on
  the left is calculated only once.
- **V4e.** `a * b + c` and `a * b - c` with a `float` or a `double`, in one expression, may be rounded only once if the processor can do that, as in C. So
  the last digit can differ between computers: `a * 10 - 1` with 0.1 for `a` can give 0 or 0.00000000000000005551. A `decimal` is exact as long as its digits
  fit (V5a), and gives the same on every computer.
- **V5.** Dividing a whole number or a `decimal` by zero stops the program.
- **V5a.** A `decimal` holds every number with up to 36 digits, all of them in front of the point or behind it. If the digits in front of the point do not fit,
  the program stops. A written number whose digits do not fit is an error. Up to about 2.6 with 36 zeros, there is room for a 37th digit.
- **V5b.** Places behind the point that do not fit are rounded to the nearest number, and in the middle between two to the one with an even last digit. This
  happens above all when dividing: `10m / 3`.
- **V5e.** `price.round(2)` gives the `decimal` with at most this many places behind the point, rounded as in V5b: `0.125m.round(2)` is `0.12`. The number of places
  is from 0 to 36, and another one stops the program.
- **V5c.** The places stay: `1.50m` prints `1.50`, and `1.50m * 2` prints `3.00`. A sum has the places of the number with more of them, and a product
  those of both together. `a / b` keeps those that `a` has more than `b`, and gets as many others as it needs. When comparing they do not count:
  `1.50m == 1.5m`.
- **V5d.** A number that is written next to a `decimal` is one as well, exactly as it is written: `price * 1.19`. Whole numbers become one by themselves:
  `price * count`. A `double` or a `float` needs `as`.
- **V6.** `as` stops the program if the number does not fit into a type with a sign. To a type without a sign it keeps the low bits.
- **V6b.** `d as int` drops the places of a `decimal`, and `x as decimal` takes the digits that `x` prints. If the number does not fit, the program stops, as in
  V6a.
- **V6a.** `as` from a number with a point drops what is behind the point. The program stops if it is no number or has no place in 64 bits. `bool` and
  numbers cannot be converted into each other.

**New:**

```ozone
fn main(): void {
    let i = 0;
    i += 1;                     // the same as i = i + 1
    i += 6;
    i -= 1;
    i *= 4;
    i /= 3;
    i %= 5;
    console.log(i);             // prints: 3
    let bits = 12;
    bits &= 10;
    bits |= 1;
    bits ^= 3;
    bits <<= 2;
    bits >>= 1;
    console.log(bits);          // prints: 20
}
```

**New:**

```ozone
fn main(): void {
    let price = 19.90m;
    let count = 3;
    console.log(price * count);         // prints: 59.70
    console.log(price * 1.19);          // prints: 23.6810
    console.log(10m / 4);               // prints: 2.5
    console.log(0.1m + 0.2m == 0.3m);   // prints: true
    let half: decimal = 0.5;
    console.log(half);                  // prints: 0.5
    console.log(price as int);          // prints: 19
}
```

**Wrong:**

```ozone
fn main(): void {
    let price = 19.90m;
    let rate: double = 0.5;
    let less = price * rate;    // error E0309: write `rate as decimal`
    let cents: int = price;     // error E0302
    let bits = price & 1;       // error E0309
}
```

**Wrong:**

```ozone
fn main(): void {
    let b: byte = 1;
    let n = 300;
    b += 1;                     // fine: 1 takes the type of `b`
    b += n;                     // error E0302: write `b += n as byte`
    let ready = true;
    ready += 1;                 // error E0309
    let small = -b;             // error E0309: a byte has no sign
    let one = ready as int;     // error E0303
    let c: byte = 200 + 100;    // error E0301
    const most: byte = 255;
    let d = most + 1;           // fine: it wraps around to 0
}
```

**Arrays** have a fixed length. They are objects, so `let b = a;` is the same array (4.2):

**New:**

```ozone
fn main(): void {
    let a = [1, 2, 3];
    let b = a;                  // the same array
    b[0] = 9;
    console.log(a[0]);          // prints: 9
    let c = a.copy();           // another one
    c[0] = 1;
    console.log(a[0]);          // prints: 9
    console.log(b.length);      // prints: 3
    let zeros: byte[512] = [0; 512];
    console.log(zeros.length);  // prints: 512
}
```

**New:**

```ozone
const SIZE = 3;

struct User {
    name: string,
    init(name: string) { self.name = name; }
}

fn main(): void {
    let a = [1, 2.5];                       // a double[2]
    console.log(a[0] / 2);                  // prints: 0.5
    let b: byte[SIZE] = [1, 2, 3];
    b[2] += 1;
    console.log(b[2]);                      // prints: 4
    let grid = [[0; 8]; 2];                 // two arrays with 8 numbers each
    grid[1][7] = 5;
    console.log(grid[0][7] + grid[1][7]);   // prints: 5
    let users = [new User("Ada"), undefined];
    let user = users[0];                    // first into a variable, then the check
    if (user != undefined) { console.log(user.name); }      // prints: Ada
}
```

**Wrong:**

```ozone
fn main(): void {
    let a = [1, 2, 3];
    a[3] = 1;                               // error E0326
    let b: int[2] = [1, 2, 3];              // error E0314
    let c = [];                             // error E0315
    let n = 2;
    let d = [0; n];                         // error E0326: a length is known while compiling
}
```

- **V7.** `T[N]` holds `N` values of the type `T` in a row. A position outside of it stops the program.
- **V7m.** The elements have the written type, as in F1a. Without one, it is the smallest type that holds all of them, by the same rules as for an `if` (C3a, C3b).
- **V7n.** A length is a whole number that is not negative, written as a number or as a `const`.
- **V7o.** `[x; N]` means the same as `x` written `N` times: `[new User("Eve"); 3]` makes three users, and `[f(); 3]` calls `f` three times.
- **V7p.** If a position is known while compiling and lies outside, that is an error already.
- **V7q.** For the checks of the compiler, all elements of an array are one. A check of `users[i]` does not count for a later `users[i]`, so its value is put into a
  variable first. After `users[1] = ..`, no name for any element can be used.
- **V7a.** A text never changes. `s = s + "x"` makes a new one, `s[0]` reads a byte, and `s[0] = 65` is an error. Bytes that change are a `Buffer`.
- **V7r.** What may not be found gives a `?T`: `line.indexOf("=")` is a `?int`, because 0 is a position like any other, and `string.parseInt("x")` is `undefined`.
  Whoever only wants to know whether it is there writes `line.contains("=")`.
- **V7s.** `s.slice(start, end)` gives the bytes from `start` up to, but not including, `end`. A position outside of the text, or an `end` in front of the `start`,
  stops the program, as `s[i]` does.
- **V7b.** The functions of a text are called on it: `name.trim()`, `line.split(",")`, `path.startsWith("/")`. Only what does not start from a text begins with
  `string.`. `length` is there for everything that has one: text, array, `List`, `Map`, `Set` and `Buffer`.

```ozone
fn main(): void {
    let line = "name=Ada";
    let at = line.indexOf("=");
    if (at != undefined) { console.log(line.slice(0, at)); }        // prints: name
    let end = line.indexOf(";") ?? line.length;
    console.log(line.slice(5, end));                                // prints: Ada
}
```

**Writing text and characters**

```ozone
fn main(): void {
    let path = "/home";
    if (path[0] == '/') { console.log("from the root"); }       // prints: from the root
    let table = `<table>
</table>`;
    console.log(table.length);          // prints: 16
    console.log("a\tb".length);         // prints: 3
}
```

- **V7c.** `"..."` ends on its line. `` `...` `` can have several lines and takes values with `${ }`.
- **V7d.** `'/'` is the number of one character, for comparing it with `text[i]`. It is no text: `'abc'` is an error. It is the same as `47` everywhere, also in its
  type and in `console.log('/')`, which prints `47`.
- **V7e.** In all three, `\n`, `\t`, `\r`, `\\` and the closing sign after a `\` stand for one character.
- **V7f.** `//` begins a comment up to the end of the line, `///` one that describes what follows it.

**What has a text**

**New:**

```ozone
enum Light { Red, Green }

fn main(): void {
    let half = 0.5;
    console.log(`${half} of ${2.0}`);           // prints: 0.5 of 2
    console.log(Light.Green);                   // prints: Green
    console.log("Ozone" + "!" == "Ozone!");       // prints: true
    console.log(1e21);                          // prints: 1e21
    console.log(0.0000001);                     // prints: 1e-7
    console.log(1.0 / 0.0);                     // prints: Infinity
    console.log('/');                           // prints: 47
}
```

**Wrong:**

```ozone
struct Point { x: int }

fn show(user: ?string): void {
    console.log(user);                          // error E0401
}

fn main(): void {
    let p = Point { x: 1 };
    console.log(p);                             // error E0316
    let s = "a" + 1;                            // error E0304: write `a${1}`
    show(s);
}
```

- **V7g.** `${ }` and `console.log` take numbers, `bool`, texts and enums. An enum shows the text of its case (8.2). A struct has no text. A `?T` has to be checked
  first.
- **V7h.** A number with a point shows the fewest digits that give the same number again: `2`, `0.5`, `0.30000000000000004`.
- **V7l.** From `1e21` on, and below `0.000001`, it is written with a power of ten, as `1e21` or `1.5e-7`. What is no number is `NaN`, and what is too large for its
  type is `Infinity` or `-Infinity`.
- **V7i.** `+` joins two texts, and nothing else becomes a text by itself. `==` and `<` compare the bytes.
- **V7j.** `length` is an `int` and counts the bytes, and `s[i]` is a `byte`. A position outside of the text stops the program.
- **V7k.** `console.log` takes one value and ends the line. In a terminal, each line appears at once. Otherwise the lines are collected and written together, always before
  the program ends or stops with a message.

**Constants** never change:

```ozone
const LIMIT = 10;               // for the whole file

fn main(): void {
    const price = 5m;           // for this block
    let n = LIMIT;              // a copy, which can change
    n = n + 1;
    console.log(n);             // prints: 11
    console.log(price);         // prints: 5
}
```

**Wrong:**

```ozone
const LIMIT = 10;

struct Point {
    x: int,
    init(x: int) { self.x = x; }
}

fn main(): void {
    const price = 5m;
    price = 6m;                 // error E0318
    LIMIT = 11;                 // error E0318

    const days = [28, 30, 31];
    days[0] = 29;               // error E0318

    const p = Point(1);
    p.x = 2;                    // error E0318
}
```

```text
main.ky:10:5: error E0318: `price` is a constant
    use `let` for a variable that changes
```

- **V8.** A `const` gets its value once, where it is declared. Assigning to it is an error, also with `+=` and the like.
- **V9.** This holds for the whole value: also for the elements of an array and the fields of a struct.
- **V10.** A `const` outside of functions does not change inside either, not even behind a `*`, as all threads can see it. The exceptions are the types
  made for that: `Atomic`, `Locked` and channels.
- **V11.** A `const` protects the object too, also one made with `new`: after `const u = new User("Ada");`, both `u = ..` and `u.name = ..` are
  errors, and so is a method that changes the object. `delete u` is allowed, as it ends the object and does not change it. Who wants to
  change it writes `let`.
- **V11a.** Another name of the object, a part of it, and a function that gets it are no way around this: nothing that belongs to a `const` can be
  changed through them. The other name itself can get another object if it is a `let`. What `copy()` gives is a new object, which can change.

```ozone
struct Point {
    x: int,
    init(x: int) { self.x = x; }
}

fn show(point: Point): void { console.log(point.x); }
fn move(point: Point): void { point.x += 1; }

fn main(): void {
    const p = Point(1);
    let q = p;                  // the same point
    show(p);                    // prints: 1
    let other = Point(5);
    q = other;                  // now `q` is another one
    q.x = 6;
    let r = p.copy();
    move(r);
    console.log(r.x);           // prints: 2
    console.log(p.x);           // prints: 1
}
```

**Wrong:**

```ozone
struct Point {
    x: int,
    init(x: int) { self.x = x; }
}

fn move(point: Point): void { point.x += 1; }

fn main(): void {
    const p = Point(1);
    let q = p;
    q.x = 2;                    // error E0318: `q` is the constant `p`
    move(p);                    // error E0318: `move` changes its argument
}
```

## 3. Structs

### 3.1 Making an object

**New:**

```ozone
struct Point {
    x: int,
    y: int = 7,                 // a default

    init(x: int) { self.x = x; }

    pub fn sum(self: Point): int { return self.x + self.y; }
}

fn main(): void {
    let a = Point(1);
    console.log(a.sum());       // prints: 8
    let b = a;                  // the same point, see 4.2
    b.x = 5;
    console.log(a.sum());       // prints: 12
}
```

- **S1.** `T(..)` makes a value of the struct where it is needed: in the variable, or in the object that has it as a field.
- **S2.** `new T(..)` makes it on the heap and gives a `*T`. Whoever has it is responsible for it (4.3).
- **S2a.** `Point { x: 1 }` names the fields instead. It is only for structs without an `init`, so that no `init` is bypassed.
- **S2b.** Between `{` and `}`, only a field with a written default can be left out. Every other one has to be there, also a number, so that a new field
  is not forgotten anywhere.
- **S3.** First the fields get their defaults, then `init` runs.

### 3.2 Default values

A field starts empty only if "empty" is a normal value of its type. Otherwise you say what it is.

```ozone
struct User {
    name: string,
    init(name: string) { self.name = name; }
}

struct Session {
    count: int,                 // starts as 0
    title: string,              // starts as ""
    limit: int = 50,            // starts as 50
    user: ?*User,               // starts as undefined
    init() { }
}

fn main(): void {
    let s = Session();
    console.log(s.count);                       // prints: 0
    console.log(s.title.length);                // prints: 0
    console.log(s.limit);                       // prints: 50
    console.log(s.user?.name ?? "guest");       // prints: guest
}
```

**New:**

```ozone
import { List } from std.containers.list;

enum Role { Admin, Guest }

struct Member {
    role: Role = Role.Guest,    // an enum needs a default, or init sets it
    tags: List<string>,         // starts as an empty list
    init() { }
}

fn main(): void {
    let m = Member();
    m.tags.push("new");
    console.log(m.tags.length);                 // prints: 1
    console.log(m.role == Role.Guest);          // prints: true
}
```

**Wrong:**

```ozone
enum Role { Admin, Guest }

struct User {
    name: string,
    init(name: string) { self.name = name; }
}

struct One {
    user: *User,                // error E0703: it is not set
    init() { }
}

struct Two {
    user: *User,                // error E0703: it is not set on every path
    init(isLoggedIn: bool) {
        if (isLoggedIn) { self.user = new User("Ada"); }
    }
}

struct Three {
    role: Role,                 // error E0703: it is not set
    init() { }
}

struct Four {
    user: User,                 // error E0703: it is not set, and User needs a name
    init() { }
}

fn main(): void { }
```

| Type of the field               | If nobody sets it                                                  |
| ------------------------------- | ------------------------------------------------------------------ |
| numbers, `decimal`, `bool`      | `0`, `false`                                                       |
| `string`, `str`                 | `""`                                                               |
| `?T`                            | `undefined`                                                        |
| struct or container without `*` | its own `init` runs, if it needs no arguments. Otherwise an error. |
| array                           | each element by this table                                         |
| `*T`, enum, trait, function     | an error while compiling                                           |

- **S4.** `init` sets a field of the last line on every path, or the field has a default. A path that ends with an exception makes no object, so nothing
  has to be set there.
- **S5.** If the object may be missing, the field is `?User` or `?*User`, and is checked before it is used. `?User` is made for this field and stays there.
  `?*User` is handed on to it, or taken out again (4.7).
- **S6.** `init` cannot read a field before it has a value.
- **S6b.** If a field whose object needs an end has one on some paths only, `init` cannot assign to it again. Write an `else`, so that each path assigns once.
- **S6c.** Where an `init` can fail, a field whose object needs an end has been set on every path to that place or on none. After `if (isBig) self.file = File(1);`,
  a `try check();` is an error, as nobody would know whether there is a file to end.
- **S6a.** Until all fields have a value, `init` can use `self` only for its fields. It cannot call a method or give `self` to a function.

**Wrong:**

```ozone
struct Point { x: int, y: int = 7 }

struct Line {
    start: Point,
    end: Point,
    init(length: int) {
        self.start = Point { x: 0 };
        let first = self.end.x;                 // error E0704
        let all = self.length();                // error E0704: `end` has no value yet
        self.end = Point { x: length };
    }
    pub fn length(self: Line): int { return self.end.x - self.start.x; }
}

fn main(): void {
    let p = Point { y: 1 };                     // error E0706: `x` is missing
    let line = Line(5);
}
```

### 3.3 Two more rules

- **S7.** `init` and `deinit` are called only by the compiler. They are written without `fn`, `pub` and `self` in the brackets.
- **S8.** A struct cannot contain itself. It can contain a `?*T` to another one.

### 3.4 Fields that others only read

A counter that anybody can set to any number counts nothing. With `readonly`, a field is there for everyone to read, and only its own struct changes it.

```ozone
struct Counter {
    readonly count: int,
    init() { }
    fn add(self: Counter): void { self.count += 1; }
}

fn main(): void {
    let visits = Counter();
    visits.add();
    console.log(visits.count);      // prints: 1
}
```

**Wrong:**

```ozone
struct Counter {
    readonly count: int,
    init() { }
}

fn main(): void {
    let visits = Counter();
    visits.count = 99;              // error E0318: only `Counter` changes `count`
    visits.count += 1;              // error E0318
}
```

- **S9.** A `readonly` field gets a value only in the functions of its struct: in `init`, `deinit`, the methods and those without a `self`. Everywhere else it
  is only read, also in the same file. `Point { x: 1 }` can name it, as this makes the object.
- **S9a.** `readonly` protects the field, and not what is in the object that stands there. With `readonly address: Address`, `user.address = other` is an
  error, and whether `user.address.city = "Pune"` is one is said by `city` itself.

## 4. Memory

### 4.1 Three rules

> 1. **What you make with `new`, somebody has to `delete`. Everything else ends by itself.**
> 2. **`*User` means: whoever has it is responsible for it.** They delete it or hand it on.
> 3. **An object cannot be used after its end.** The compiler refuses a program that tries.

**New:**

```ozone
struct User {
    name: string,
    init(name: string) { self.name = name; }
    deinit() { console.log(`end ${self.name}`); }
}

fn main(): void {
    let a = User("Ada");        // ends by itself
    let b = new User("Bob");    // b is a *User: you are responsible
    defer delete b;
    console.log("working");     // prints: working
}                               // prints: end Bob
                                // prints: end Ada
```

- **M1.** An object made without `new` ends when its block ends. If there are several, the last one ends first.
- **M1a.** An object without a name ends at the end of its statement, or with the condition or the branch in which it was made. So nothing can become
  another name for a part of it.
- **M2.** Forgetting `delete`, deleting twice, and `delete` for something made without `new` are errors.
- **M3.** Use `new` only for an object that changes hands, that may be absent and is exchanged, or that contains others of its own type.
  Most objects need no `new`, also `List<int>()` and `Buffer()`.
- **M4.** If there is no memory left, the program stops. No function has to handle that.

### 4.2 Values and objects

**Numbers, `bool` and text are values. Structs, arrays and containers are objects**:

**New:**

```ozone
struct User {
    name: string,
    init(name: string) { self.name = name; }
}

fn rename(u: User): void { u.name = "Bob"; }

fn main(): void {
    let n = 1;
    let m = n;
    m = 5;
    console.log(n);             // prints: 1

    let a = User("Ada");
    let b = a;                  // the same object
    b.name = "Eve";
    console.log(a.name);        // prints: Eve
    rename(a);                  // the function gets the same object
    console.log(a.name);        // prints: Bob

    let c = a.copy();           // another object
    c.name = "Zoe";
    console.log(a.name);        // prints: Bob
}
```

- **M5.** `let b = a;` and passing `a` to a function never copy an object. A copy is always written: `a.copy()`.
- **M5a.** A variable for an object either has an object of its own or is another name for one, and that never changes. What it gets first decides it. A
  parameter `u: User` is always another name.
- **M5b.** With `a = Point(a.x + 1);`, the new object is made first, and then the old one ends.
- **M6.** Every array and struct has `copy()`, unless something in it cannot be copied: a `*User`, or an object with a `deinit`, such as an
  open file. Such a struct can have a `copy` of its own.
- **M6a.** If a field or an element has a `copy` of its own, copying the object around it calls that one.
- **M7.** Text behaves like a number. Changing one variable never changes another, and nobody has to think about its memory.
- **M8.** Values and optional values such as `?int` and `decimal` never need memory of their own.

Nobody has to write a `copy` for that. An ordinary struct has one already:

```ozone
struct Ticket { number: int }
struct Booking { name: string, ticket: Ticket }

fn main(): void {
    let a = Booking { name: "Ada", ticket: Ticket { number: 7 } };
    let b = a.copy();
    b.ticket.number = 8;
    console.log(b.ticket.number);   // prints: 8
    console.log(a.ticket.number);   // prints: 7
}
```

Only a struct with a `deinit` or a `*User` in it needs one of its own, because the compiler cannot know what a second one of these means:

```ozone
struct Lock {
    name: string,
    init(name: string) { self.name = name; console.log(`open ${name}`); }
    deinit() { console.log(`close ${self.name}`); }
    fn copy(self: Lock): Lock { return Lock(`${self.name}2`); }
}

struct Room { number: int, lock: Lock }

fn main(): void {
    let a = Room { number: 1, lock: Lock("door") };     // prints: open door
    let b = a.copy();                                   // prints: open door2
    console.log(b.lock.name);                           // prints: door2
    // prints: close door2
    // prints: close door
}
```

### 4.3 Who is responsible

The type says it. `User` only uses the object, `*User` is responsible for it:

```ozone
struct User {
    name: string,
    init(name: string) { self.name = name; }
}

fn make(): *User { return new User("Ada"); }            // the caller becomes responsible
fn greet(u: User): void { console.log(`Hello ${u.name}`); }     // only uses it
fn close(u: *User): void { delete u; }                  // becomes responsible, and ends it

fn main(): void {
    let u = make();
    greet(u);                   // prints: Hello Ada
    close(u);                   // u no longer exists
}
```

- **M9.** A function that gets a `*User` deletes it, stores it, or returns it, on every path.
- **M10.** An object is handed on by naming the variable that has the `*User`: in a call, with `return`, or by storing it. After that, the
  variable cannot be used. `let b = a;` hands nothing on.
- **M10a.** Naming it hands it on wherever a `*User` is wanted, so `let b: *User = a;` does. Where a `User` is wanted, or no type is written, it is only used.
- **M11.** A `*User` can be passed where a `User` is wanted. It stays yours.
- **M12.** A result without `*` leaves you nothing to do: it was made for you and ends by itself, or it belongs to one of the arguments and can
  be used as long as that exists.
- **M12c.** A function can return an object from its own variable. No `copy()` is needed. If it is always the same variable, the
  object is made directly in the place of the caller. If it can be one of several, it moves there with the `return`.

```ozone
struct Point {
    x: int,
    init(x: int) { self.x = x; }
}

fn middle(a: Point, b: Point): Point {
    let m = Point(0);
    m.x = (a.x + b.x) / 2;
    return m;
}

fn main(): void { console.log(middle(Point(2), Point(6)).x); }      // prints: 4
```

```ozone
struct Point {
    x: int,
    init(x: int) { self.x = x; }

    pub fn double(self: Point): int { return self.x * 2; }
}

struct Line {
    start: Point,
    init() { self.start = Point(1); }
}

fn main(): void {
    let n = Point(3).double();  // this point ends here
    let a = Point(n);
    a = Point(a.x + 1);         // the old point ends when the new one is there
    let b = a;
    let c = Point(5);
    b = c;                      // another name for `c`
    b.x = 9;
    console.log(a.x + c.x);     // prints: 16
}
```

**Wrong:**

```ozone
struct Point {
    x: int,
    init(x: int) { self.x = x; }
}

struct Line {
    start: Point,
    init() { self.start = Point(1); }
}

fn main(): void {
    let s = Line().start;       // error E0513: the line has ended
    let a = Point(1);
    let b = a;
    b = Point(2);               // error E0508: `b` is only a name, so nobody would have the new point
    a = b;                      // error E0508: write `b.copy()`
}
```

- **M12a.** If the function has no body to look into, as in a trait, an object as its result is always made for you. An implementation that wants to
  show a part of itself takes a function for that, `withRow((row) => { .. })`, and copies nothing.
- **M12b.** A function either makes its result on every path, or gives a part of an argument on every path. A mixture is an error, as nobody could know
  whether the object ends.

**Best practice:** delete an object where you made it. Let a function take a `*User` only if it keeps the object, or if ending it is its purpose.

### 4.4 Using something after its end

This is refused, in each of its forms:

**Wrong:**

```ozone
struct User {
    name: string,
    init(name: string) { self.name = name; }
}

fn close(u: *User): void { delete u; }

fn one(): void {
    let u = new User("Ada");
    close(u);
    console.log(u.name);        // error E0504
}

fn two(isDone: bool): void {
    let u = new User("Ada");    // error E0501: nobody deletes `u` if `isDone` is false
    if (isDone) { close(u); }
    console.log(u.name);        // error E0510
}

fn main(): void { one(); two(true); }
```

```text
main.ky:11:17: error E0504: `u` no longer exists here
    close(u) in line 10 deleted it
```

- **M13.** This also holds for another name of the same object, for a part of it, and for something that was taken out of a container that has
  changed since.
- **M13b.** An object can end while it has other names, but none of them can be used afterwards. The error stands at the use, and not where the object ends.

**Wrong:**

```ozone
struct User {
    age: int,
    init(age: int) { self.age = age; }
}

struct Team {
    lead: *User,
    init() { self.lead = new User(1); }
}

fn main(): void {
    let t = Team();
    let old = t.lead;
    t.lead = new User(2);       // the first user ends here
    let n = old.age;            // error E0504
}
```

- **M13a.** The same object can be given to a function twice, unless the function removes or moves something in it: `list.append(list)` is an error.
- **M14.** A message says in plain words which object it is, and in which line it was deleted or handed on.
- **M15.** The compiler cannot check what is done through a `ptr` or by a C function.

### 4.5 Every way out

```ozone
struct User {
    name: string,
    init(name: string) { self.name = name; }
    deinit() { console.log(`end ${self.name}`); }
}

exception LoadException impl Exception {
    Refused,

    pub fn message(self: LoadException): string { return "refused"; }
}

fn load(ok: bool): LoadException!*User {
    let u = new User("Ada");
    errdefer delete u;          // only if an exception is returned
    if (!ok) { return LoadException.Refused; }
    return u;
}

fn show(ok: bool): LoadException!void {
    let u = try load(ok);
    defer delete u;             // on every way out from here on
    console.log(u.name);
}

fn main(): void {
    show(true) catch (e) console.log(e.message());      // prints: Ada
                                                        // prints: end Ada
    show(false) catch (e) console.log(e.message());     // prints: end Ada
                                                        // prints: refused
}
```

**Best practice:** the line after `new` says how the object ends.

| What happens to the object                      | Next line            |
| ----------------------------------------------- | -------------------- |
| It is used only in this function.               | `defer delete x;`    |
| It is handed on at the end: returned or stored. | `errdefer delete x;` |

Never both, as the object would be deleted twice after an exception. Without either, an exception in between would lose the object:

**Wrong:**

```ozone
struct User {
    name: string,
    init(name: string) { self.name = name; }
}

exception LoadException impl Exception {
    Refused,

    pub fn message(self: LoadException): string { return "refused"; }
}

fn check(name: string): LoadException!void {
    if (name.length == 0) { return LoadException.Refused; }
}

fn load(name: string): LoadException!*User {
    let u = new User("Ada");
    try check(name);            // error E0501: on an exception, u would be lost
    return u;
}

fn main(): void {
    let u = load("a") catch undefined;
    if (u != undefined) { delete u; }
}
```

- **M16.** `return`, `break`, `continue` and `try` end the same objects as the end of the block, in the same order.
- **M17.** `defer` runs when its block is left, `errdefer` only when an exception leaves the block: one that the
  function returns, or one that goes to the `catch` of a `try` block around it. The last one runs first.

### 4.6 Objects in objects

```ozone
struct User {
    name: string,
    init(name: string) { self.name = name; }
    deinit() { console.log(`end ${self.name}`); }
}

struct Team {
    title: string,
    lead: *User,                // the team is responsible for it
    init(lead: *User) { self.title = "Ozone"; self.lead = lead; }
}

fn main(): void {
    let u = new User("Ada");
    let t = new Team(u);        // u is handed on to the team
    console.log(t.lead.name);   // prints: Ada
    delete t;                   // prints: end Ada
}
```

- **M18.** When an object ends, first its `deinit` runs, then its fields end, the last one first. A field of the type `*User` ends the user as
  well. You never write that yourself.
- **M18a.** A field that leads to an object of the same struct, such as `next: ?*Node`, ends last. If there are several, the first one does. So a list of any
  length ends without a call in a call for each of its objects.
- **M19.** A field `lead: User`, without `*`, lies inside the team. It is made there, `self.lead = User("Ada")`, or copied into it,
  `self.lead = u.copy()`. Storing `u` itself is an error, since `u` ends with its own block.
- **M20.** A field cannot point to an object for which somebody else is responsible. Use `Arc` (4.8), or store its number or name.

**`deinit` is only for what the compiler cannot see**, such as memory from C, a file or a socket of the system:

```ozone
extern("c") fn malloc(size: long): ptr;
extern("c") fn free(p: ptr): void;

struct Memory {
    at: ptr,                    // only an address: the compiler does not know who has to free it
    init(size: long) { self.at = malloc(size); }
    deinit() { free(self.at); }
}

fn main(): void {
    let m = new Memory(100);
    delete m;
}
```

**Wrong:**

```ozone
struct User {
    name: string,
    init(name: string) { self.name = name; }
}

struct Team {
    lead: *User,
    init() { self.lead = new User("Ada"); }
    deinit() {
        delete self.lead;       // error E0506
    }
}

fn main(): void {
    let t = new Team();
    delete t;
}
```

- **M21.** `deinit` cannot delete a field. It can still use all of them.

### 4.7 Taking an object out

```ozone
import std.mem;

struct User {
    name: string,
    init(name: string) { self.name = name; }
}

struct Seat {
    who: ?*User,
    init() { }
}

fn main(): void {
    let seat = new Seat();
    defer delete seat;
    seat.who = new User("Ada");
    let old = mem.replace(seat.who, new User("Bob"));
    if (old != undefined) {
        console.log(old.name);              // prints: Ada
        delete old;
    }
    let last = mem.take(seat.who);          // the seat is empty now
    if (last != undefined) {
        console.log(last.name);             // prints: Bob
        delete last;
    }
    console.log(seat.who == undefined);     // prints: true
}
```

- **M22.** Reading `seat.who` only uses the user. `mem.take` and `mem.replace` make you responsible for it.
- **M23.** Assigning to a field or an element ends what was there. It is an error while the old object is in use elsewhere (M13). For a variable with
  a `*User` it is always an error as long as it has one, since there you are responsible yourself.

### 4.8 Sharing

**New:**

```ozone
import { Arc } from std.sync;

fn main(): void {
    let a = Arc<int>(5);
    let b = a.clone();          // both have the same number
    console.log(b.get());       // prints: 5
}                               // the last one ends it
```

- **M24.** `Arc<T>` is for an object that several others need, when nobody can say which of them ends last. What is inside cannot be changed; for
  that there are `Locked<T>` and `Atomic<T>`.

## 5. Control flow

### 5.1 `if`

```ozone
fn find(id: int): ?string { return if (id == 1) "Ada" else undefined; }

fn main(): void {
    let n = 7;
    if (n > 100) {
        console.log("large");
    } else if (n > 5) {
        console.log("medium");              // prints: medium
    } else {
        console.log("small");
    }

    let size = if (n > 5) "big" else "little";      // if as a value
    console.log(size);                      // prints: big

    let name = find(1);                     // a ?string
    if (name != undefined) {
        console.log(name.length);           // prints: 3
    }
}
```

**Wrong:**

```ozone
fn length(name: ?string): int {
    return name.length;             // error E0401
}

fn main(): void {
    let n = 3;
    if (n) { console.log("yes"); }  // error E0312
    console.log(length("Ada"));
}
```

- **C1.** A condition is a `bool`. A number, a text or an object is none, so write `n != 0` or `name != undefined`.
- **C2.** After a check with `!= undefined`, the variable has the type without `?` in that branch. After `if (name == undefined) { return; }`
  it has it for the rest of the block.
- **C3.** `if` as a value needs both branches, and both have the same type.
- **C3a.** If the place has a written type, each branch has to fit it, as in F1a. Otherwise a written number takes the type of the other branch: with
  `b: byte`, `if (x) b else 0` is a `byte`.
- **C3b.** With objects, both branches make a new one, or both name one that exists. A mixture is an error, as nobody could know whether the object ends.

**Wrong:**

```ozone
struct Point { x: int }

fn main(): void {
    let p = Point { x: 1 };
    let q = if (p.x > 0) p else Point { x: 2 };     // error E0515
}
```

- **C4.** `a && b` and `a || b` look at `b` only if `a` does not decide it already.

### 5.2 `while`

```ozone
struct Steps {
    left: int,
    init(n: int) { self.left = n; }

    pub fn next(self: Steps): ?int {
        if (self.left == 0) { return undefined; }
        self.left = self.left - 1;
        return self.left;
    }
}

fn main(): void {
    let n = 1;
    while (n < 10) { n = n * 2; }
    console.log(n);                 // prints: 16

    let steps = Steps(2);
    while (let step = steps.next()) {       // until it gives undefined
        console.log(step);          // prints: 1
    }                               // prints: 0
}
```

- **C5.** `while (let x = f())` calls `f` before each round, and ends when it gives `undefined`. Inside, `x` always has a value, also `0` or `""`.
- **C5a.** `while (true)` and `for (;;)` without a `break` never end. What stands behind them never runs (C21), and a function needs no `return` there.

### 5.3 `for` with a counter

For every kind of counting:

```ozone
fn main(): void {
    for (let i = 10; i > 0; i -= 5) { console.log(i); }      // prints: 10
                                                                // prints: 5
}
```

- **C6.** The first part runs once, the second before each round, the third after each round, also after `continue`. Each part can be left out.
- **C7.** The counter exists only in the loop. A closure made in the loop keeps the number of its round.

### 5.4 `for .. in`

Shorter, for numbers one after the other and for everything in a container:

```ozone
fn main(): void {
    for (i in 0..3) { console.log(i); }         // prints: 0
                                                // prints: 1
                                                // prints: 2
    for (i in 1..=2) { console.log(i); }        // prints: 1
                                                // prints: 2
    for (day in ["Mon", "Tue"]) { console.log(day); }       // prints: Mon
                                                            // prints: Tue
}
```

**New:**

```ozone
import { List } from std.containers.list;
import { Map } from std.containers.map;

struct User {
    name: string,
    age: int,
    init(name: string) { self.name = name; }
}

fn main(): void {
    let names = List<string>();
    names.push("Ada");
    for (name in names) { console.log(name); }  // prints: Ada

    let ages = Map<string, int>();
    ages.set("Ada", 36);
    for ((name, age) in ages) { console.log(`${name} is ${age}`); }     // prints: Ada is 36

    let users = [User("Eve"), User("Bob")];
    for (user in users) { user.age = 50; }      // the objects in the array, not copies
    console.log(users[1].age);                  // prints: 50
}
```

**Wrong:**

```ozone
import { List } from std.containers.list;

fn main(): void {
    for (i in 0..3) {
        i = 9;                      // error E0318
    }
    let all = List<int>();
    all.push(1);
    for (n in all) {
        all.push(n);                // error E0507
    }
}
```

- **C8.** `0..3` ends before 3, `1..=3` includes it. If the end lies before the beginning, there is no round. The numbers are calculated once,
  before the first round.
- **C8a.** Both ends are whole numbers, and `i` has the type in which they would be compared (V4a). `0..=255` also ends if that is the largest number of
  the type.
- **C9.** `for (x in xs)` goes through an array or a container in its order. `for ((k, v) in m)` goes through a map, in no fixed order.
- **C10.** `x` is a value, or the object in the container itself. It cannot be assigned.
- **C11.** During the loop, nothing can be added to the container or taken out of it. The objects in it can change.
- **C12.** Every container can be used that has `length` and `at(i)`, or `keys()` and `at(k)`.

### 5.5 `break` and `continue`

```ozone
struct Item {
    n: int,
    init(n: int) { self.n = n; }
    deinit() { console.log(`end ${self.n}`); }
}

fn main(): void {
    for (i in 0..5) {
        let item = new Item(i);
        defer delete item;          // on every way out of this round
        if (i == 0) { continue; }   // prints: end 0
        console.log(item.n);        // prints: 1
        break;                      // prints: end 1
    }
}
```

- **C13.** `break` ends the innermost loop, `continue` its current round. There are no labels. To leave several loops at once, put them into a
  function and use `return`.
- **C14.** What was made in a round ends with it.

### 5.6 `switch`

```ozone
fn kind(status: int): string {
    switch (status) {
        case 200, 201, 204: { return "good"; }
        case 404: { return "missing"; }
        default: { return "other"; }
    }
}

fn main(): void {
    console.log(kind(201));         // prints: good
    console.log(kind(404));         // prints: missing
    switch (5) {
        case 5: { console.log("five"); }        // prints: five
        default: { console.log("never"); }
    }
}
```

**New:**

```ozone
const ADMIN = "admin";

fn rights(role: string): int {
    switch (role) {
        case ADMIN: { return 3; }
        case "editor", "author": { return 2; }
        default: { return 0; }
    }
}

fn main(): void { console.log(rights("author")); }      // prints: 2
```

**Wrong:**

```ozone
fn show(n: int): void {
    for (i in 0..3) {
        switch (n) {
            case 1: { console.log("one"); break; }      // error E0114
            case 1: { console.log("again"); }           // error E0322
            default: { console.log(i); }
        }
    }
}

fn main(): void { show(1); }
```

- **C15.** `switch` works with whole numbers, text and enums (chapter 8). A `case` names one or more values that are known while compiling:
  numbers, texts, or constants of them.
- **C15a.** The value of a `case` has to fit the type of the value behind `switch`: `case 300` for a `byte` is an error.
- **C16.** Exactly one block runs. It does not run on into the next `case`, so there is no `break` at its end. The blocks need `{ }`.
- **C17.** Because `break` ends a `switch` in TypeScript and a loop in many other languages, it is an error directly in a `case`.
- **C18.** Each value stands in one `case` only. `default` is the last one. Without it, nothing happens for other numbers and texts; for an enum, every
  variant has to be there.
- **C19.** `case 5 if isOpen: { .. }` adds a condition. If it is not true, the next cases are tried.
- **C18a.** A `case` with a condition does not use up its value, so another `case 5` can follow.

```ozone
fn price(day: byte, isMember: bool): int {
    switch (day) {
        case 6 if isMember: { return 5; }
        case 6, 7: { return 12; }
        default: { return if (isMember) 7 else 10; }
    }
}

fn firstSquareAbove(limit: int): int {
    for (let i = 1; ; i += 1) {
        if (i * i > limit) { return i * i; }
    }
}

fn main(): void {
    console.log(price(6, true));            // prints: 5
    console.log(price(6, false));           // prints: 12
    console.log(firstSquareAbove(50));      // prints: 64
}
```

**Wrong:**

```ozone
fn check(day: byte, big: long, ready: bool): void {
    let a = if (ready) day else big;        // error E0313
    let b: int = if (ready) 1 else big;     // error E0302
    for (x in 0..1.5) { }                   // error E0309
    switch (day) {
        case 300: { }                       // error E0301
        case a: { }                         // error E0323
    }
    switch (ready) { default: { } }         // error E0309
    while (true) { }
    let c = 1;                              // warning W0301
}

fn main(): void { check(1, 2, true); }
```

### 5.7 Leaving a function

- **C20.** A function with a result ends every path with `return` and a value. A function without one can use `return;`.
- **C21.** Code that can never run, such as after `return`, gives a warning.
- **C21a.** There is one warning for a block, at the first statement that never runs, and none for what stands behind it or inside of it.

```ozone
fn first(): int {
    return 1;
    let n = 2;                  // warning W0301
    return n;
}

fn main(): void { console.log(first()); }       // prints: 1
```

## 6. Functions and closures

### 6.1 Functions

```ozone
fn add(a: int, b: int): int { return a + b; }

fn show(text: string): void { console.log(text); }

fn factorial(n: int): int {
    return if (n < 2) 1 else n * factorial(n - 1);
}

fn main(): void {
    console.log(add(2, 3));         // prints: 5
    show("done");                   // prints: done
    console.log(factorial(5));      // prints: 120
}
```

**New:**

```ozone
fn page(number: int, size: int = 20): string { return `${number} of ${size}`; }

fn main(): void {
    console.log(page(3));           // prints: 3 of 20
    console.log(page(3, 50));       // prints: 3 of 50
}
```

**Wrong:**

```ozone
fn add(a: int, b: int): int { return a + b; }

fn sign(n: int): int {              // error E0320
    if (n > 0) { return 1; }
}

fn main(): void {
    console.log(add(1));            // error E0305
    console.log(add(1, "2"));       // error E0304
    console.log(sign(1));
}
```

**Wrong:**

```ozone
fn name(): string { return 5; }             // error E0304: an int is not a string
fn count(): int { return "5"; }             // error E0304
fn half(n: long): int { return n; }         // error E0302: write `n as int`
fn wide(n: int): long { return n; }         // fine: every int fits into a long
fn find(id: int): ?int { return id; }       // fine: an int for a ?int

fn main(): void {
    let text: string = 5;                   // error E0304
    let list: int[2] = ["a", "b"];          // error E0314
}
```

**Wrong:**

```ozone
fn page(size: int = 20, number: int): int { return number * size; }     // error E0325
fn range(from: int, to: int = from): int { return to - from; }          // error E0201

fn main(): void {
    console.log(page(3, 50));
    console.log(range(1));
}
```

- **F1.** Every parameter of a function has a type; for closures see F14. The result has one too; without it, the function gives nothing (`void`).
- **F1a.** An argument has the type of its parameter, and what stands after `return` has the type of the result. The same holds wherever a value meets
  a written type: a variable, a field, an element. Only these fit as well, also two of them together, such as an `int` for a `?long`:
  - a number whose type fits completely, such as `int` for `long` (V2)
  - a `str` for a `string`
  - a `T` for a `?T`, and `undefined` (O1)
  - a value or a case of the exception for `E!T` (R2)
  - a `*User` where a `User` is only used (M11)
  - an object for a trait that its type implements (T4)

  Nothing else is converted by itself, and never into a text.

- **F2.** Functions can stand in any order in a file and can call themselves.
- **F3.** A name belongs to one function only. There are no two functions with the same name and different parameters.
- **F4.** The last parameters can have a default. It is calculated anew for each call that leaves the argument out.
- **F4a.** Behind a parameter with a default, all others need one as well.
- **F4b.** A default can use constants and functions, but no parameter of its function. It is calculated after the arguments that are written.
- **F5.** A function gives one result. For several, it gives a struct.
- **F6.** Arguments are calculated from left to right.
- **F7.** A parameter is a variable of the function. Assigning to it changes nothing for the caller. Changing the **object** in it does (4.2).
- **F8.** A result can be ignored, except an exception, which has to be handled, and a `*User`, which would be lost.

### 6.2 Methods

```ozone
struct Counter {
    n: int,
    init(n: int) { self.n = n; }

    pub fn from(text: string): Counter { return Counter(text.length); }     // without self
    pub fn up(self: Counter): void { self.n = self.n + 1; }                 // with self
}

fn main(): void {
    let c = Counter.from("abc");
    c.up();
    console.log(c.n);               // prints: 4
}
```

How `self` is written follows the rule for every parameter (4.3):

| First parameter  | The method                                                              | Use it                                                |
| ---------------- | ----------------------------------------------------------------------- | ----------------------------------------------------- |
| `self: Counter`  | uses the object and can change it. It stays with the caller.            | nearly always                                         |
| `self: *Counter` | becomes responsible for the object. For the caller it no longer exists. | if the call is the last one, or gives the object back |
| none             | belongs to the type: `Counter.from("abc")`                              | to make an object                                     |

**New:**

```ozone
struct Report {
    text: string,
    init() { }

    pub fn add(self: Report, line: string): void { self.text = self.text + line; }

    pub fn finish(self: *Report): string {      // the last call
        let text = self.text;
        delete self;
        return text;
    }
}

fn main(): void {
    let r = new Report();
    r.add("a");
    r.add("b");
    console.log(r.finish());        // prints: ab
}                                   // no delete: `finish` did it
```

**Wrong:**

```ozone
struct Report {
    text: string,
    init() { }

    pub fn wrong(self: Report): void { delete self; }       // error E0506: it belongs to the caller
    pub fn finish(self: *Report): void { delete self; }
}

fn main(): void {
    let a = new Report();
    a.finish();
    console.log(a.text);            // error E0504: `finish` in line 11 ended it
    let b = Report();
    b.finish();                     // error E0506: `b` was made without `new`
}
```

- **F8a.** A method can have any word as its name, also `delete` or `spawn`: `map.delete(key)`.
- **F9.** `self: Counter` can change the object, as every parameter can. A `*` is not needed for that.
- **F10.** `self: *Counter` can be called only on an object made with `new`, by the one who is responsible for it. As with every `*T`, the method
  deletes it, stores it or returns it on every path.
- **F11.** The type of `self` is always written.

### 6.3 Functions as values

```ozone
fn twice(f: (int) -> int, n: int): int { return f(f(n)); }

fn plusOne(n: int): int { return n + 1; }

fn main(): void {
    console.log(twice(plusOne, 1));             // prints: 3
    console.log(twice((n) => n * 3, 1));        // prints: 9
    let half = (n: int) => { return n / 2; };
    console.log(half(10));                      // prints: 5
}
```

- **F12.** `(int) -> int` is the type of a function that gets an `int` and gives one.
- **F13.** `(n) => n * 3` is a closure, a function without a name. After `=>` stands a value, or a block with `return`.
- **F14.** The types of its parameters follow from the place where it is used. If they don't, they are written.
- **F15.** A function cannot be declared in another one. A closure does that.

### 6.4 What a closure uses from outside

A closure uses the variables around it themselves, not a copy:

**New:**

```ozone
import { List } from std.containers.list;

fn main(): void {
    let prices = List<int>();
    prices.push(3);
    prices.push(4);

    let sum = 0;
    prices.forEach((p) => { sum += p; });
    console.log(sum);               // prints: 7
}
```

Some closures are **kept**: they are returned, stored in an object, or given to a thread or task. They can live longer than the variables
around them. So they take the values with them, and these can no longer change:

**New:**

```ozone
struct Button {
    click: () -> void,
    init(click: () -> void) { self.click = click; }
}

fn main(): void {
    let id = 7;
    let b = Button(() => { console.log(id); });     // kept in the button
    b.click();                      // prints: 7
}                                   // the button ends, and with it the closure
```

**Wrong:**

```ozone
struct User {
    name: string,
    init(name: string) { self.name = name; }
}

fn counter(): () -> int {
    let n = 0;
    return () => {
        n = n + 1;                  // error E0522
        return n;
    };
}

fn nameLength(): () -> int {
    let u = User("Ada");
    return () => u.name.length;     // error E0513
}

fn main(): void { }
```

```text
main.ky:9:9: error E0522: `n` cannot change in a closure that is kept
    keep the number in an object, such as a struct Counter
```

- **F16.** A closure that is only called or passed on uses the variables themselves. Changes are seen on both sides.
- **F17.** For a closure that is kept, numbers and texts from outside are fixed when it is made. Changing one of them afterwards, inside or outside,
  is an error. The counter of a `for` is new in each round, so every closure keeps its own.
- **F18.** An object made without `new` cannot be used by a closure that is kept, as it ends with its block.
- **F19.** A `*User` used by a closure that is kept is handed on to it (M10), and ends with it.
- **F20.** A closure ends by itself: at the end of its block, or with the object that keeps it.
- **F21.** The compiler sees in the body of a function whether it keeps a closure that it gets. If the body is not known, as for a method of a trait or a
  function value, the closure counts as kept.

## 7. Missing values and exceptions

Two different things can happen instead of a value. Something is **missing**: there is no user with this number. Or something **failed**: the
database does not answer. The type says which one is possible, and the compiler makes sure that nobody forgets it.

| Type                  | Holds                                     |
| --------------------- | ----------------------------------------- |
| `User`                | always a user                             |
| `?User`               | a user, or `undefined`                    |
| `ShopException!User`  | a user, or an exception that says why not |
| `ShopException!?User` | a user, or `undefined`, or an exception   |

### 7.1 Missing values

```ozone
fn find(id: int): ?string { return if (id == 1) "Ada" else undefined; }

fn greet(id: int): string {
    let name = find(id) ?? return "nobody";     // leaves the function
    return `Hello ${name}`;
}

fn main(): void {
    console.log(find(2) ?? "guest");            // prints: guest
    console.log(find(1)?.length ?? 0);          // prints: 3
    console.log(greet(1));                      // prints: Hello Ada
    console.log(greet(2));                      // prints: nobody

    let name = find(1);
    if (name != undefined) {
        console.log(name.length);               // prints: 3
    }
}
```

**Wrong:**

```ozone
fn find(id: int): ?string { return if (id == 1) "Ada" else undefined; }

fn main(): void {
    console.log(find(1).length);        // error E0401
    let name: string = find(1);         // error E0401
    let age: int = undefined;           // error E0304
}
```

- **O1.** Only a type with `?` can be `undefined`. Every other variable always has a value.
- **O2.** `0`, `false` and `""` are values. `??` replaces only `undefined`.
- **O2a.** A `?T` can only be compared with `undefined`. For anything else it needs a value first: `(age ?? 0) == 3`.
- **O3.** `a ?? b` gives `b` if `a` is missing. After `??` can also stand `return`, `break` or `continue`.
- **O3a.** With objects, both sides of `??` are new, or both exist already, as with `if` (C3b).
- **O4.** `a?.b` is `undefined` if `a` is. The rest of the chain is then skipped.
- **O4a.** What `?.` gives always has one `?`, also if the field has one itself. It calls methods too, and one that gives nothing is skipped if the
  object is missing. Nothing can be assigned through it.
- **O5.** After a check, a variable has its type without `?` (C2). The same holds for a field such as `session.user`, until the session is changed or
  given to a function that could change it. In case of doubt, put it into a variable: `let user = session.user ?? return;`.
- **O5a.** A check also counts in `&&`, `||` and `!`. It ends when the variable gets something that can be missing.
- **O6.** There is no `??T`. Something is there or it is not.
- **O7.** A `?*User` has to be deleted or handed on wherever there can be one. Where it is known to be missing, nothing has to be done.
- **O8.** A variable of the type `?User` that starts as `undefined` is a name for objects that exist elsewhere (M5a). For a new object, write `?*User`.

```ozone
fn find(id: int): ?int { return if (id == 1) 36 else undefined; }

fn isAdult(id: int): bool {
    let age = find(id);
    if (age == undefined || age < 18) return false;
    return age > 17;                    // from here on, `age` is an int
}

fn main(): void {
    console.log(isAdult(1));            // prints: true
    console.log(isAdult(2));            // prints: false
}
```

**Wrong:**

```ozone
fn find(id: int): ?int { return if (id == 1) 36 else undefined; }

fn main(): void {
    let age = find(1);
    if (age == 36) { }                  // error E0401
    if (age != undefined) {
        age = find(2);                  // and now a ?int again
        let next = age + 1;             // error E0401
    }
}
```

```ozone
struct User {
    age: int,
    init(age: int) { self.age = age; }
    pub fn rename(self: User, n: int): void { self.age = n; }
}

struct Session {
    user: ?*User,
    init() { }
}

struct Node {
    n: int,
    next: ?*Node,
    init(n: int, next: ?*Node) { self.n = n; self.next = next; }
}

fn sum(list: ?Node): int {
    let all = 0;
    let at = list;
    while (at != undefined) {
        all += at.n;
        at = at.next;
    }
    return all;
}

fn main(): void {
    let s = Session();
    s.user?.rename(5);                          // does nothing
    console.log(s.user?.age ?? 0);              // prints: 0
    s.user = new User(36);
    s.user?.rename(40);
    console.log(s.user?.age ?? 0);              // prints: 40

    let old = User(70);
    let oldest: ?User = undefined;
    if (old.age > 60) oldest = old;             // another name for `old`
    console.log(oldest?.age ?? 0);              // prints: 70

    let list: ?*Node = undefined;
    for (i in 1..=3) list = new Node(i, list);
    console.log(sum(list));                     // prints: 6
    if (list != undefined) delete list;
}
```

**Wrong:**

```ozone
struct User {
    age: int,
    init(age: int) { self.age = age; }
}

struct Session {
    user: ?*User,
    init() { }
}

fn find(n: int): ?*User { return if (n > 0) new User(n) else undefined; }

fn main(): void {
    let s = Session();
    let age = s.user.age;               // error E0401
    s.user?.age = 3;                    // error E0401
    let u = find(1);
    delete u;                           // error E0401
    if (u != undefined) delete u;
    let v = s.user ?? new User(1);      // error E0515
}
```

### 7.2 Exceptions

An exception says what went wrong. A function **returns** it, like any other value. Nothing is thrown past you.
It is an enum with functions that implements the trait `Exception`, and the only type that can stand before a `!`.

Every exception implements the trait `Exception`. The library defines it in `src/lib/std/exception.ky`:

```ozone-library
pub trait Exception {
    fn message(self: Self): string;                                 // what happened: only 5 left
    fn trace(self: Self): string { return @exceptionTrace(self); }  // where: the lines it went through
}
```

`message` has no body, so every exception has to write it. `trace` has one, so every exception gets it from the trait. The function with `@` is part of
the compiler, as only it knows the lines.

```ozone
exception ShopException impl Exception {
    NotFound,
    TooFew(left: int),

    pub fn message(self: ShopException): string {
        switch (self) {
            case ShopException.NotFound: { return "there is no such article"; }
            case ShopException.TooFew(left): { return `only ${left} left`; }
        }
    }
}

fn order(article: string, count: int): ShopException!int {
    if (article != "tea") { return ShopException.NotFound; }
    if (count > 5) { return ShopException.TooFew(5); }
    return count * 3;
}

fn total(count: int): ShopException!int {
    let price = try order("tea", count);        // an exception goes on to the caller of total
    return price + 1;
}

fn report(e: ShopException): int {
    console.log(e.message());
    return 0;
}

fn main(): void {
    console.log(total(2) catch 0);              // prints: 7
    console.log(total(9) catch (e) report(e));  // prints: only 5 left
                                                // prints: 0
}
```

**Wrong:**

```ozone
exception MailException impl Exception { NoAddress }        // error E0408: `message` is missing

exception ShopException impl Exception {
    NotFound,

    pub fn message(self: ShopException): string { return "there is no such article"; }
}
exception DiskException impl Exception {
    Full,

    pub fn message(self: DiskException): string { return "the disk is full"; }
}

fn order(id: int): ShopException!int {
    if (id == 0) { return ShopException.NotFound; }
    return id;
}

fn save(id: int): DiskException!void {
    let n = try order(id);              // error E0404
}

fn main(): void {
    order(1);                           // error E0403
    let price: int = order(1);          // error E0402
}
```

- **R1.** `exception ShopException impl Exception` declares what can go wrong in one area. It has cases, which can carry values, and the function
  `message`. Without `impl Exception` or without `message` it is an error.
- **R1a.** The name of an exception ends with `Exception`: `ShopException`, `DiskException`. So everybody sees in a type such as
  `ShopException!int` what it is.
- **R2.** `ShopException!int` gives an `int` or one of the cases of `ShopException`, no others. A function names one such type.
- **R2a.** `E!T` is only the type of a result. A variable, a field or a parameter cannot have it: what a call gives is handled where the call stands.
- **R3.** `try f()` gives the value, or returns the exception to the caller at once. The function has to have the same exception type.
- **R3a.** In a `try` block (7.3), `try f()` goes to the `catch` of the block, as a call without `try` does. `return` leaves the function there too.
  A `defer` or `errdefer` cannot contain a `try`, as the function is being left already: `defer save() catch (e) report(e);`.
- **R3b.** A `defer` or `errdefer` cannot contain `return`, `break` or `continue` either, as its block is being left already.
- **R4.** `f() catch b` gives `b` if there is an exception. `catch (e) report(e)` also gives you the exception. In place of the value can stand `return`,
  `break` or `continue`.
- **R4a.** `f() catch undefined` gives a `?T`: `let u = load("a") catch undefined;` is a `?*User` if `load` gives a `*User`.
- **R5.** Nobody can overlook an exception. A call that can fail has `try` or `catch`, or stands in a `try` block, also if its result is not needed.
- **R6.** To go from one type to another, say how: `f() catch (e) return ShopException.Storage(e.message())`.

### 7.3 The `try` block

For several calls that are handled in one place:

```ozone
exception ShopException impl Exception {
    NotFound,

    pub fn message(self: ShopException): string { return "there is no such article"; }
}
exception DiskException impl Exception {
    Full,

    pub fn message(self: DiskException): string { return "the disk is full"; }
}

fn order(id: int): ShopException!int {
    if (id == 0) { return ShopException.NotFound; }
    return id * 3;
}

fn save(price: int): DiskException!void {
    if (price > 100) { return DiskException.Full; }
}

fn buy(id: int): void {
    try {
        let price = order(id);          // no try and no catch needed here
        save(price);
        console.log(`paid ${price}`);
    } catch (e) {
        console.log(e.message());
    }
}

fn main(): void {
    buy(2);                             // prints: paid 6
    buy(0);                             // prints: there is no such article
    buy(50);                            // prints: the disk is full
}
```

- **R7.** In a `try` block, the first call that fails ends the block, and the program goes on in `catch`. If nothing fails, `catch` is left out.
- **R7a.** A `try` block in which nothing can fail is an error, as with a single `try`: `try { show(1); } catch (e) { }`.
- **R8.** What was made in the block ends before `catch` begins, and `defer` and `errdefer` in it run.
- **R9.** If all calls in the block have the same exception type, `e` has this type. If there are several, `e` is an `Exception` (7.4).
- **R10.** The block only handles the calls that stand in it. It is not a net for faults such as a wrong position in an array: they stop the program
  (P5).

### 7.4 One function for all exceptions

As every exception implements `Exception`, a function can take any of them:

```ozone
exception ShopException impl Exception {
    NotFound,

    pub fn message(self: ShopException): string { return "there is no such article"; }
}

fn order(id: int): ShopException!int {
    if (id == 0) { return ShopException.NotFound; }     // line 8
    return id;
}

fn total(id: int): ShopException!int {
    return try order(id) + 1;                       // line 13
}

fn log(e: Exception): void {
    console.log(e.message());
    console.log(e.trace());
}

fn main(): void {
    try { console.log(total(0)); } catch (e) { log(e); }        // line 22
}
```

```text
there is no such article
    shop.ky:8   order
    shop.ky:13  total
    shop.ky:22  main
```

For a single call it is `let price = order(id) catch (e) log(e);`, if `log` gives a value to go on with.

- **R11.** A parameter of the type `Exception` takes every exception. It has the two functions of the trait. `switch` needs the exact type, which
  `e as ShopException` gives (T5).
- **R12.** `trace()` gives the way of the exception: the line where it was returned first, then each `try` that passed it on, up to the `catch`. It
  has the file, the line and the function, also with `--release`, and also through `async` functions.
- **R12a.** The trace ends at the `catch`. Who called the function with the `catch` is not in it.
- **R13.** `return` in a `catch`, as in R6, continues the way. So the trace of a `ShopException.Storage` also shows where the disk failed.
- **R14.** `trace()` belongs to the `catch` that handles the exception. Whoever needs it later keeps the text.
- **R15.** Collecting the trace costs nothing as long as nothing fails, and no memory from the heap if something does. It holds the last 32 lines.
- **R16.** `main` can fail as well: `fn main(): ShopException!void`. Then the program prints the case, such as `ShopException.NotFound`, with
  the message and the trace, and ends with the status 1.
- **R17.** If `init` can fail, it says so: `init(path: string): FileException!void`. Then `try File(path)` or `try new File(path)` makes the object. If it
  fails, there is no object, and what was already made ends by itself.
- **R17a.** A field whose `init` can fail never starts by itself, even if that `init` needs no arguments. The `init` around it has to set it:
  `self.file = try File();`.

### 7.5 Which one to use

| Situation                                                                               | Use                             |
| --------------------------------------------------------------------------------------- | ------------------------------- |
| Not finding something is normal                                                         | `?User`                         |
| The caller should know why it did not work                                              | `ShopException!User`            |
| It can only happen through a fault in the program, such as a wrong position in an array | nothing: the program stops (P5) |

## 8. Enums

### 8.1 One of several cases

```ozone
enum Shape {
    Circle(radius: int),
    Rect(width: int, height: int),
    Empty,

    pub fn area(self: Shape): int {
        switch (self) {
            case Shape.Circle(r): { return r * r * 3; }
            case Shape.Rect(w, h): { return w * h; }
            case Shape.Empty: { return 0; }
        }
    }
}

fn main(): void {
    let a = Shape.Circle(2);
    let b = Shape.Rect(3, 4);
    console.log(a.area());              // prints: 12
    console.log(b.area());              // prints: 12
    console.log(a == Shape.Circle(2));  // prints: true
}
```

**Wrong:**

```ozone
enum Light { Red, Green }

fn go(light: Light): bool {
    switch (light) {                    // error E0321: Light.Green is missing
        case Light.Red: { return false; }
    }
}

fn main(): void {
    go(Light.Yellow);                   // error E0210
    go(1);                              // error E0304
}
```

- **G1.** An enum has exactly one of its cases. A case can carry values, each with a name and a type.
- **G2.** A case is always written with the name of its enum: `Shape.Circle(2)`.
- **G3.** `switch` gets the values out, in their order. The names are chosen there. `_` stands for one that is not needed.
- **G4.** A `switch` handles every case or has a `default`. If a case is added to the enum later, the compiler shows every `switch` that has to be
  extended.
- **G5.** An enum never changes. A variable gets a new one: `light = Light.Green;`.
- **G6.** `==` and `!=` compare the case and the values in it. Only an enum that carries a `ptr` cannot be compared.
- **G7.** An enum can have methods, like a struct, and no fields besides its cases.
- **G8.** An enum is always a value, like a number: `let b = a;` copies it, and nothing has to be deleted. So a case carries only values: numbers, `bool`,
  texts and other enums, also with a `?`. An object belongs in a struct, with an enum beside it that says which kind it is.

### 8.2 An enum as a text

Every enum has a text for people, which the compiler makes from the names of its cases. `from` leads back from the text to the case.

```ozone
enum Status { file_not_found, internal_server_error }

fn main(): void {
    let s = Status.file_not_found;
    console.log(s.toString());                          // prints: File Not Found
    console.log(s);                                     // prints: File Not Found
    console.log(s.name());                              // prints: file_not_found

    let back = Status.from("File Not Found") ?? return; // a ?Status, as the text could be anything
    console.log(back == Status.file_not_found);         // prints: true
    console.log(Status.from("nothing") == undefined);   // prints: true
}
```

It does not matter in which style the names are written:

```ozone
enum Styles { fileNotFound, FileMissing, FILE_TOO_LARGE, File_IsOpen, HTTPError, OK, error_404, Http2Error, not_found = "404 Not Found", active }

fn main(): void {
    console.log(Styles.fileNotFound);       // prints: File Not Found
    console.log(Styles.FileMissing);        // prints: File Missing
    console.log(Styles.FILE_TOO_LARGE);     // prints: File Too Large
    console.log(Styles.File_IsOpen);        // prints: File Is Open
    console.log(Styles.HTTPError);          // prints: HTTP Error
    console.log(Styles.OK);                 // prints: OK
    console.log(Styles.error_404);          // prints: Error 404
    console.log(Styles.Http2Error);         // prints: Http2 Error
    console.log(Styles.not_found);          // prints: 404 Not Found
    console.log(Styles.active);             // prints: Active
}
```

**Wrong:**

```ozone
enum Twice { file_not_found, FileNotFound }     // error E0206: both have the text `File Not Found`

enum Shape {
    Circle(radius: int),
    Empty,

    fn name(self: Shape): string { return ""; } // error E0206: every enum has a `name`
    fn hash(self: Shape): ulong { return 1; }   // error E0206: every enum has a `hash`
}

fn main(): void {
    let s = Shape.from("Empty");                // error E0209: nobody could say what is in a circle
}
```

- **G9.** `toString()` gives the text of a case, and so do `${ }` and `console.log`. It is made from the name: a `_` or a capital letter begins a new word, and
  each word gets a capital letter. Several capital letters in a row stay together, as in `HTTPError`. If a name has a `_` and no small letters, its words are
  written like all others.
- **G9a.** A text that stands beside a case is taken instead: `not_found = "404 Not Found"`. Write one for everything that is stored or sent, because a text that
  is made from the name changes with the name.
- **G9b.** Two cases of an enum cannot have the same text.
- **G10.** `from(text)` finds the case with exactly this text, or gives `undefined`. An enum whose cases carry values does not have it.
- **G11.** `name()` gives the name of the case as it is written. An exception does not have it: `message()` says what happened, and `trace()` where.
- **G11a.** An enum cannot declare functions with the names `toString`, `name`, `value` and `from`, nor `equals` and `hash`, which it has because of `Equal` and
  `Hash` (N6). Its cases can have these names.

### 8.3 Cases with a number

For numbers that come from outside or go there, such as in a protocol or a database:

```ozone
enum Level { Low = 1, High = 10 }

fn main(): void {
    console.log(Level.High.value());                // prints: 10
    console.log(Level.High);                        // prints: High

    let level = Level.from(1) ?? return;            // a ?Level, as the number could be any
    console.log(level == Level.Low);                // prints: true
    console.log(Level.from(5) == undefined);        // prints: true
}
```

**Wrong:**

```ozone
enum Level { Low = 1, High }            // error E0214: `High` has no number
enum Twice { One = 1, First = 1 }       // error E0206: both have the number 1

fn main(): void { }
```

- **G12.** Either every case has a whole number beside it or none, and no number twice. Such cases carry nothing.
- **G12a.** `value()` gives the number, and `from(number)` finds the case, or `undefined`. It is an `int`, or a `long` if one of the numbers needs it.
- **G12b.** A number does not become an enum by itself, nor the other way round.

### 8.4 `switch` over an exception

An exception (7.2) implements the trait `Exception` and has cases, as an enum has. `switch` tells them apart in the same way:

```ozone
exception ShopException impl Exception {
    NotFound,
    TooFew(left: int),

    pub fn message(self: ShopException): string {
        switch (self) {
            case ShopException.NotFound: { return "there is no such article"; }
            case ShopException.TooFew(left): { return `only ${left} left`; }
        }
    }
}

fn status(e: ShopException): int {
    switch (e) {
        case ShopException.NotFound: { return 404; }
        case ShopException.TooFew(_): { return 409; }
    }
}

fn main(): void {
    console.log(status(ShopException.TooFew(3)));   // prints: 409
}
```

## 9. Traits and generics

### 9.1 Traits

A trait says what a type can do, and its functions can bring their body along, which an `interface` cannot. A type says with `impl` that it can do it:

```ozone
trait Shape {
    fn area(self: Self): int;                                       // no body: every type has to write it
    fn describe(self: Self): string { return `${self.area()} m2`; } // with a body: can be left out
}

struct Square impl Shape {
    side: int,
    init(side: int) { self.side = side; }

    pub fn area(self: Square): int { return self.side * self.side; }
}

struct Garden impl Shape {
    size: int,
    init(size: int) { self.size = size; }

    pub fn area(self: Garden): int { return self.size; }
    pub fn describe(self: Garden): string { return `a garden of ${self.size} m2`; }
}

fn show(s: Shape): void { console.log(s.describe()); }

fn main(): void {
    show(Square(3));                // prints: 9 m2
    show(Garden(50));               // prints: a garden of 50 m2

    let shapes: *Shape[2] = [new Square(1), new Garden(2)];     // different types in one array
    for (s in shapes) { show(s); }  // prints: 1 m2
}                                   // prints: a garden of 2 m2
```

**Wrong:**

```ozone
trait Shape { fn area(self: Self): int; }

struct Line impl Shape { length: int }      // error E0709: `area` is missing

struct Point { x: int }

fn show(s: Shape): void { console.log(s.area()); }

fn main(): void {
    show(Point { x: 1 });                   // error E0308: Point does not implement Shape
}
```

```ozone
trait Named { fn name(self: Self): string; }

enum Light impl Named { Red, Green }        // error E0715: an enum has no traits

trait Same { fn same(self: Self, other: Self): bool; }

fn test(a: Same, b: Same): bool {           // error E0716: nobody knows whether both have the same type
    return a.same(b);
}

fn main(): void { }
```

A trait can have type parameters as well. The type that implements it says what they are:

```ozone
trait Source<T> { fn next(self: Self): ?T; }

struct Countdown impl Source<int> {
    left: int,
    pub fn next(self: Countdown): ?int {
        if (self.left == 0) return undefined;
        self.left -= 1;
        return self.left + 1;
    }
}

fn take<S, T>(from: S): ?T where S: Source<T> { return from.next(); }

fn main(): void {
    let c = Countdown { left: 1 };
    console.log(take(c) ?? 9);      // prints: 1
    console.log(take(c) ?? 9);      // prints: 9
}
```

- **T1.** A function without a body has to be written by every type that implements the trait. One with a body can be left out, or replaced by
  the type's own.
- **T2.** The functions have the same parameters, result and `async` as in the trait. `Self` stands for the type that implements it.
- **T3.** Structs can implement traits, also several: `struct Dog impl Speaker, Named`. An exception implements `Exception` and no other trait (7.2), and an
  enum none. The `impl` stands at the type itself. A type that only happens to have the right functions does not count, so nothing fits by accident.
- **T4.** A parameter `Shape` takes an object of every type that implements it, and only uses it. `*Shape` is responsible for it, as with every `*`
  (chapter 4). A field, an element and a result need `*Shape`, as the types differ in size.
- **T4a.** There is no `*Exception`, as an exception is a value and nothing has to be deleted.
- **T5.** `s as Square` gives a `?Square`: `undefined` if it is another type. It is the same object and no copy, and whoever is responsible for it stays so. Of an
  exception, it gives the value.
- **T6.** A trait has no fields.
- **T7.** If a trait has `Self` in another place than at `self`, or a function without `self`, it cannot be the type of a parameter, a field or a result. It can
  only stand behind `where` (9.2), where the type is known.
- **T8.** If two traits have the same function, the one that the type writes counts for both, and has to fit both. If both bring a body along, the type has to
  write its own.
- **T9.** A type implements a trait with type parameters only once, so there is no `struct A impl Source<int>, Source<string>`. Because of that, `T` follows
  from `S: Source<T>`.

### 9.2 Generics

`T` stands for a type that is chosen later:

```ozone
struct Box<T> {
    value: T,
    init(value: T) { self.value = value; }

    pub fn get(self: Box<T>): T { return self.value; }
}

fn first<A, B>(a: A, b: B): A { return a; }

fn main(): void {
    let n = Box<int>(7);
    console.log(n.get());           // prints: 7
    console.log(first("a", 5));     // prints: a
}
```

If the function needs something from the type, `where` says what:

```ozone
trait Named { fn name(self: Self): string; }

struct City impl Named {
    pub fn name(self: City): string { return "Pune"; }
}

fn greet<T>(x: T): string where T: Named { return `Hello ${x.name()}`; }

fn main(): void { console.log(greet(City {})); }       // prints: Hello Pune
```

A struct can ask for it as well, and then every method can use it. A `where` at a single method, about a `T` of its struct, asks only there:

```ozone
struct Pair<T> {
    a: T,
    b: T,
    pub fn first(self: Pair<T>): T { return self.a; }                                   // for every T
    pub fn isSame(self: Pair<T>): bool where T: Equal { return self.a == self.b; }      // only if a T can be compared
}

struct Best<T> where T: Order {
    top: T,
    pub fn isBeatenBy(self: Best<T>, x: T): bool { return self.top < x; }
}

struct Door { open: bool }

fn main(): void {
    console.log(Pair<int> { a: 2, b: 2 }.isSame());             // prints: true
    let doors = Pair<Door> { a: Door { open: true }, b: Door { open: false } };
    console.log(doors.first().open);                            // prints: true
    console.log(Best<int> { top: 5 }.isBeatenBy(7));            // prints: true
}
```

**New:**

```ozone
import { List } from std.containers.list;

struct User {
    name: string,
    init(name: string) { self.name = name; }
    deinit() { console.log(`end ${self.name}`); }
}

fn main(): void {
    let team = List<*User>();
    team.push(new User("Ada"));             // the list is responsible now
    team.push(new User("Bob"));
    console.log(team.at(0).name);           // prints: Ada
    let last = team.pop() ?? return;        // now you are
    delete last;                            // prints: end Bob
}                                           // prints: end Ada
```

**Wrong:**

```ozone
fn nameLength<T>(x: T): int {
    return x.name().length;         // error E0209: not every T has `name`, add `where T: Named`
}

fn second<A, B>(a: A, b: B): A {
    return b;                       // error E0304: a B is not an A
}

fn main(): void { }
```

**Wrong:**

```ozone
struct Box<T> { value: T }

fn put<T>(box: Box<T>, x: T, ok: bool): void {
    if (ok) { box.value = x; }      // error E0524: x is kept on one path only
}

fn show<T>(x: *T): void { }         // error E0208: write `T`, whoever uses it decides about the `*`

fn main(): void {
    let a = Box<?int> { value: 5 }; // error E0327: a `T` cannot be missing
    let b = Box { value: 5 };       // error E0306: write `Box<int>`
    show<int, int>(5);              // error E0306: `show` needs one type
}
```

**Wrong:**

```ozone
struct Door { open: bool }

struct Pair<T> {
    a: T,
    b: T,
    pub fn isSame(self: Pair<T>): bool where T: Equal { return self.a == self.b; }
}

struct Best<T> where T: Order { top: T }

fn show(p: Pair<Door>, q: Best<Door>): bool {       // error E0308: a Door has no `Order`
    return p.isSame();                              // error E0308: a Door has no `Equal`
}

fn main(): void { }
```

**Wrong:**

```ozone
struct Box<T> { value: T }

fn deep<T>(x: T, n: int): int {
    if (n == 0) return 0;
    return deep(Box<T> { value: x }, n - 1);    // error E0328: every call would need a new type
}

fn main(): void { deep(5, 3); }
```

- **N1.** Structs, enums, traits and functions can have type parameters. A function finds them from its arguments. For a type they are written:
  `Box<int>(7)`.
- **N2.** A generic function is checked where it is written, once for all types. So an error in it shows up there, not at the one who uses it.
- **N3.** Without `where`, a `T` can only be stored, passed on and returned. `where T: Named + Shape` asks for several traits, `where A: Named, B: Shape`
  for traits of several types. What a `T` can do is then known where the function is written, and a type without the trait is an error where it is used.
- **N3a.** A struct can have a `where` too, behind its `impl`. All its functions can rely on it.
- **N3b.** A method can have a `where` about a type parameter of its struct. Then only this method needs the trait, and a `Pair<Door>` has all the others.
- **N4.** `Box<int>` and `Box<long>` are different types. The compiler makes fast code of its own for each type that is used.
- **N4a.** For a `T`, the body says whether the function keeps the value or gives it away, as the type could be anything. So in a `List<*User>`,
  `at` only shows a user, `push` takes one over, and `pop` hands one to you. For a function of a trait, the body in the trait says it for every type that
  implements it. Without a body there, the function only uses its `T`.
- **N4b.** A function keeps a `T` always or never. If it is kept on one path and not on another, it is an error, as nobody could tell who is responsible
  for it.
- **N4c.** A `T` stands for a type without `?`, so there is no `Box<?int>`. Where something can be missing, the generic code itself writes `?T`, and
  `?T` of a `?int` would be a `??int` (O6).
- **N4d.** Generic code writes `T` and never `*T`. Whoever uses it decides: `List<*User>` is responsible for objects from `new`, and `List<User>` has
  the objects in itself.
- **N4e.** A generic function that calls itself with a larger and larger type, such as `f<T>` with `f<Box<T>>`, is an error, as is a struct that
  contains itself in this way. The compiler would never come to an end.
- **N5.** There is no type that takes everything, such as `any`. A type parameter, a trait or an enum does that.

### 9.3 Traits of the language

| Trait   | Gives      | Needed for                                  |
| ------- | ---------- | ------------------------------------------- |
| `Equal` | `a == b`   | `list.contains(x)`                          |
| `Order` | `a < b`    | `list.sort()`                               |
| `Hash`  | `a.hash()` | the key of a `Map`, the elements of a `Set` |
| `Copy`  | `a.copy()` | `list.copy()`, `[value; 10]`                |

```ozone
fn largest<T>(a: T, b: T): T where T: Order { return if (a < b) b else a; }

fn main(): void {
    console.log(largest(3, 8));         // prints: 8
    console.log(largest("a", "b"));     // prints: b
}
```

```ozone
struct Point impl Equal, Order, Hash {
    x: int,
    y: int,

    pub fn equals(self: Point, other: Point): bool { return self.x == other.x && self.y == other.y; }
    pub fn less(self: Point, other: Point): bool { return self.x < other.x || self.x == other.x && self.y < other.y; }
    pub fn hash(self: Point): ulong { return self.x.hash() * 31 + self.y.hash(); }
}

fn twice<T>(x: T): T where T: Copy { return x.copy(); }

fn main(): void {
    let a = Point { x: 1, y: 2 };
    let b = twice(a);                                       // a new object
    b.y = 5;
    console.log(`${a == b} ${a < b} ${a >= b}`);            // prints: false true false
    console.log(a.hash() == a.copy().hash());               // prints: true
}
```

**Wrong:**

```ozone
struct Point impl Hash { x: int }           // error E0709: `hash` is missing

struct Door { open: bool }

struct Key impl Copy { id: int }            // error E0715: `Copy` is never written

fn isSame(a: Door, b: Door): bool {
    return a == b;                          // error E0311: write `impl Equal`
}

fn main(): void { }
```

- **N6.** Numbers and texts have all four by themselves. `bool` and enums have `Equal` and `Hash`. Everything with a `copy()` has `Copy` (M6), so nobody writes
  `impl Copy`. A `*User` has no `Copy`, whatever `User` can do.
- **N7.** A struct writes `impl Hash` and the function, if it is to be a key. `==` for structs does not exist without `impl Equal`.
- **N7a.** The functions are `equals(self: Self, other: Self): bool`, `less(self: Self, other: Self): bool` and `hash(self: Self): ulong`. `!=` asks `equals`, and
  `>`, `<=` and `>=` ask `less`: `a <= b` is `!(b < a)`.
- **N7b.** The four traits are known in every file without an import.
- **N8.** Two values that are `==` have to have the same `hash()`. For what the language brings along, this holds, also for `0.0` and `-0.0`, and for `1.0m` and
  `1.00m`. A hash can be another number in the next run of the program, so it is nothing to store.

## 10. `async` and threads

### 10.1 Waiting

A function that waits for something, such as a socket, a database or a timer, is `async`. While it waits, its thread does other work:

```ozone
import { sleep } from std.concurrency;

async fn load(id: int): string {
    await sleep(10);
    return `user ${id}`;
}

async fn main(): void {
    let user = await load(1);
    console.log(user);              // prints: user 1
}
```

**Wrong:**

```ozone
async fn load(id: int): int { return id; }

fn plain(): int {
    return await load(1);           // error E0601: `plain` is not async
}

async fn main(): void {
    let n = load(1);                // error E0602: `await` or `spawn` is missing
    load(2);                        // error E0602
}
```

- **W1.** A call of an `async` function has `await` or `spawn`. Nobody can forget it.
- **W2.** `await` and `spawn` stand only in `async` functions and closures. A normal function cannot call an `async` one. `main` and tests can be
  `async`.
- **W3.** If the function can fail, the call is `try await load(1)` or `await load(1) catch 0`. In a `try` block, `await load(1)` is enough.

### 10.2 Several things at the same time

`spawn` starts a **task** and goes on at once. `await` gets its result:

```ozone
import { sleep } from std.concurrency;

async fn load(what: string, ms: int): string {
    await sleep(ms);
    return what;
}

async fn main(): void {
    let user = spawn load("Ada", 20);
    let orders = spawn load("3 orders", 20);        // both run now: 20 ms together, not 40
    console.log(`${await user}: ${await orders}`);  // prints: Ada: 3 orders
}
```

**New**, for every element of a list:

```ozone
import std.concurrency;

async fn price(id: int): int { return id * 10; }

async fn main(): void {
    let ids = [1, 2, 3];
    let prices = await concurrency.map(ids, async (id) => await price(id));
    console.log(prices[2]);         // prints: 30
}
```

**Wrong:**

```ozone
import { List } from std.containers.list;

async fn fill(all: List<int>): void { all.push(1); }
async fn risky(): int { return 1; }

async fn main(): void {
    let all = List<int>();
    let a = spawn fill(all);
    all.push(2);                    // error E0605: the task `a` may change it at this moment
    await a;

    let b = spawn risky();          // error E0603: nobody awaits `b`
    spawn fill(all);                // error E0604: this task could live longer than `all`
}
```

- **W4.** A task in a variable is awaited once, on every path that goes through the block to its end.
- **W5.** If the block ends early, by `return`, `break` or an exception, its open tasks are cancelled, and it waits until they have ended. So no
  task is left over.
- **W6.** `await user.cancel()` ends a task that is no longer needed. It stops at its next `await` or the next round of a loop. Its `defer` runs, and
  its objects end.
- **W7.** A task in a variable can use the objects of the block. As long as it runs, nobody else changes an object that it uses, and nobody uses one
  that it changes.
- **W8.** `spawn work();` without a variable runs on its own. It gets only values and objects that are handed on to it (`*T`). The function gives
  `void` and cannot fail, so that no exception is lost: it handles its own. When the program ends, it is cancelled.
- **W9.** `concurrency.map` gives the results in the order of the list. A third argument limits how many run at the same time. If one fails, the
  others are cancelled, and `map` gives its exception.

### 10.3 Channels

Tasks and threads send each other values through a channel:

**New:**

```ozone
import { Channel } from std.concurrency;

async fn produce(out: Channel<int>): void {
    for (i in 1..=3) { await out.send(i); }
    out.close();
}

async fn main(): void {
    let numbers = Channel<int>(2);              // holds 2 values, then `send` waits
    let producer = spawn produce(numbers);
    let sum = 0;
    while (let n = await numbers.receive()) { sum += n; }       // until it is closed and empty
    await producer;
    console.log(sum);               // prints: 6
}
```

- **W10.** `send` waits while the channel is full, `receive` while it is empty. `receive` gives a `?T`: `undefined` if the channel is closed and empty.
- **W11.** Who sends a `*User` hands it on. Values that nobody receives end with the channel.

### 10.4 What several can change

Tasks run on all processors at the same time, so what several of them change needs protection. Without it, the program does not build:

```ozone
import { Atomic, Locked } from std.sync;
import { List } from std.containers.list;

async fn visit(name: string, hits: Atomic<int>, names: Locked<List<string>>): void {
    hits.add(1);
    names.with((all) => { all.push(name); });       // one after the other
}

async fn main(): void {
    let hits = Atomic<int>(0);
    let names = Locked<List<string>>(List<string>());
    let a = spawn visit("Ada", hits, names);
    let b = spawn visit("Eve", hits, names);
    await a;
    await b;
    console.log(hits.load());                       // prints: 2
    names.with((all) => { console.log(all.length); });      // prints: 2
}
```

| For                                                           | Use                                                   |
| ------------------------------------------------------------- | ----------------------------------------------------- |
| a number or a `bool`                                          | `Atomic<T>`                                           |
| an object                                                     | `Locked<T>`: only one at a time gets to it, in `with` |
| an object that nobody changes, and nobody knows who ends last | `Arc<T>` (4.8)                                        |
| values that go from one to another                            | `Channel<T>`                                          |
| an object with a task of its own that does all the work on it | an actor, `std.actor`                                 |

- **W12.** Only these types can be changed by several tasks or threads. Everything else is handed on, or only read.
- **W13.** In `with`, there is no `await`. So nobody waits for a socket while others wait for the lock.
- **W14.** Two locks that wait for each other are not found by the compiler. Take one at a time.

### 10.5 Threads

For work that computes for long, or calls C code that blocks:

```ozone
import std.thread;

fn count(to: int): int {
    let n = 0;
    for (i in 0..to) { n = n + 1; }
    return n;
}

fn main(): void {
    let t = thread.spawn(() => { console.log(count(1000)); });      // prints: 1000
    t.join();                       // waits until it is done
}
```

- **W15.** The closure of a thread is kept (6.4). It takes numbers and texts with it, and a `*User` is handed on to it.
- **W16.** A thread in a variable is joined on every path, as a task is awaited. In an `async` function, `await t.done()` waits without blocking others.
- **W17.** A server needs no threads of its own. Tasks already use all processors.

## 11. Modules and packages

### 11.1 Modules

Each file is a module. Its name is its path with dots: `shop/price.ky` is `shop.price`.

```ozone-files
// shop/price.ky
pub const TAX = 18;                                     // pub: others can use it

pub fn withTax(price: int): int { return add(price, TAX); }

fn add(price: int, percent: int): int {                 // only for this file
    return price + price * percent / 100;
}

// main.ky
import { withTax } from shop.price;                     // some names
import shop.price;                                      // the module, as `price`
import * as p from shop.price;                          // the module, with a name of your own

fn main(): void {
    console.log(withTax(100));          // prints: 118
    console.log(price.TAX);             // prints: 18
    console.log(p.withTax(200));        // prints: 236
}
```

**Wrong:**

```ozone-files
// shop/offer.ky
pub fn price(): int { return 90; }

// main.ky
import shop.price;
import { add } from shop.price;         // error E0205: `add` is not pub
import { price } from shop.offer;       // error E0206: `price` is already the module shop.price

fn main(): void {
    console.log(withTax(100));          // error E0202: write price.withTax, or import { withTax }
    console.log(shop.price.TAX);        // error E0202: write price.TAX
}
```

- **X1.** `import { A, B as C } from path;` brings names, `import path;` the module under its last name, `import * as x from path;` under a name of
  your own.
- **X2.** A file knows only what it declares and what it imports itself.
- **X3.** All names of a file are different: declared and imported ones, functions, types and modules. With two modules of the same last name, one needs
  `* as`.
- **X4.** `pub` makes a declaration or a method usable in other files. Fields need none; one with `readonly` can only be read there (S9).
- **X5.** `pub import shop.price;` passes on everything that is `pub` there. So a package can offer many files under one name.
- **X6.** An import runs no code. There is none outside of functions, except the values of `const`, which are calculated when they are first used.
- **X7.** Modules cannot import each other in a circle. The message shows the circle.
- **X8.** `console`, `Exception`, `string` and `simd` are known everywhere. Everything else is imported.

### 11.2 Packages

`project.json` lies in the main folder of a project and names the packages that it uses:

```json
{
  "name": "shop",
  "version": "1.0.0",
  "type": "web",
  "dependencies": [
    "https://github.com/ozonelang/ozone-ui#v1.1.0",
    "../my-package"
  ]
}
```

- **X9.** An address with `https://` names a Git repository and, behind `#`, the version. `ozone build` gets it once into `~/ozone/cache`. `ozone get <address>`
  adds it to the file and gets it.
- **X10.** A path that begins with `./`, `../` or `/` is that folder itself. Changes in it count at the next build.
- **X11.** The modules of a package are imported like your own. The library begins with `std.`.
- **X12.** If two packages, or a package and the project, have a module with the same path, importing it is an error.

### 11.3 Code for one system

```ozone
@os(windows) { const SEPARATOR = "\\"; }
@os(posix) { const SEPARATOR = "/"; }

fn main(): void { console.log(SEPARATOR.length); }      // prints: 1
```

- **X13.** What stands in `@os(..)` exists only on this system: `windows`, `linux`, `darwin` (macOS), or `posix` for the last two.

## 12. Pages and routes

### 12.1 KYX: HTML in the code

A file that ends with `.kx` can contain HTML, as JSX does for React. The difference: there is no virtual page and no script in the browser. An
element is a value of the type `Html`, made on the server and sent as text.

```ozone-files
// page.kx
pub fn products(names: string[2], isOpen: bool): Html {
    return <section class="products">
        <h3>Products</h3>
        <ul>
            {for (name in names) { <li>{name}</li> }}
        </ul>
        {if (isOpen) { <b>open</b> } else { <i>closed</i> }}
    </section>;
}
```

`products(["Tea", "<b>"], true)` gives:

```html
<section class="products">
  <h3>Products</h3>
  <ul>
    <li>Tea</li>
    <li>&lt;b&gt;</li>
  </ul>
  <b>open</b>
</section>
```

For those who know JSX:

| JSX                              | KYX                                                                 |
| -------------------------------- | ------------------------------------------------------------------- |
| `{names.map(n => <li>{n}</li>)}` | `{for (n in names) { <li>{n}</li> }}`                               |
| `{isOpen && <b>open</b>}`        | `{if (isOpen) { <b>open</b> }}`                                     |
| `{isOpen ? "yes" : "no"}`        | `{if (isOpen) "yes" else "no"}`                                     |
| `className`, `htmlFor`           | `class`, `for`: the names of HTML                                   |
| `onClick={() => ..}`             | `data-on:click={..}` of Datastar, as the page is made on the server |
| `{children}`                     | `<slot/>`                                                           |
| `{...props}`                     | `{rest}`                                                            |
| `key`                            | not needed                                                          |
| `dangerouslySetInnerHTML`        | `{response.raw(text)}`                                              |

**What `{ }` can hold**

- **Y1.** `{x}` puts a value into the page, always escaped: `<` becomes `&lt;`. So text from a user can never become HTML. Only a value of the type
  `Html` is put in as it is.
- **Y1a.** A page whose first element is `<html>` begins with `<!DOCTYPE html>` by itself.
- **Y2.** `response.raw(text)` makes `Html` from a text. That is the only way, so one can search for it. `page as string` gives the text of a page.
- **Y3.** Besides values, `{ }` takes `if`, `for`, `while` and `switch`, whose blocks contain elements. `{if (a) "one" else "two"}` is a value.
- **Y4.** A missing value (`undefined`) shows nothing. Numbers, `bool` and enums show their text.

**Elements**

- **Y5.** Every element is closed: `<br/>`, `<li>..</li>`. The closing tag has the same name.
- **Y6.** `<>..</>` holds several elements together without one around them.
- **Y7.** Line breaks and the spaces at the beginning of a line between elements are left out. Spaces within a line stay.
- **Y8.** Names with `-` and `:` are allowed for elements and attributes: `<my-chart>`, `data-on:click`, `aria-label`.

**Attributes**

```ozone-files
// input.kx
pub fn field(name: string, isOff: bool, link: string): Html {
    return <p>
        <input name={name} type="text" disabled={isOff} required/>
        <a href={link} class={`link ${name}`}>more</a>
    </p>;
}
```

- **Y9.** `name="text"` is fixed, `name={value}` is calculated and escaped, `name` alone stands for being there.
- **Y10.** A `bool` shows or leaves out the whole attribute: `disabled={isOff}`. `undefined` leaves it out as well. For `aria-..` and `data-..`, a `bool` is
  written as `true` or `false`, as browsers expect it there.
- **Y11.** In attributes that hold an address, such as `href` and `src`, one that would run code (`javascript:`) becomes `#`.

### 12.2 Components

```ozone-files
// card.kx
pub component Card(title: string, tone: string = "plain", icon: ?Html = undefined, ...rest) {
    <section class={tone} {rest}>
        <h3>{icon}{title}</h3>
        <slot/>
    </section>
}

// page.kx
import { Card } from card;

pub fn page(): Html {
    return <Card title="Tea" icon={<b>*</b>} id="tea">
        <p>12 left</p>
    </Card>;
}
```

`page()` gives:

```html
<section class="plain" id="tea">
  <h3><b>*</b>Tea</h3>
  <p>12 left</p>
</section>
```

- **Y12.** A `component` is a function that gives `Html`. It is used as an element. Its parameters are the attributes, in any order, and are checked by
  their type. Those with a default can be left out.
- **Y13.** `<slot/>` is the place for what stands between the tags. There is one in a component. Further places are parameters of the type `Html`, as
  `icon` here.
- **Y14.** An attribute that the component does not know is an error. With `...rest` as the last parameter it is accepted, and `{rest}` says where
  such attributes go.
- **Y15.** Before the element, a component can have lines of code, such as `let price = ..;`.
- **Y16.** The name of a component begins with a capital letter, that of an HTML element with a small one. With `import * as ui from ui;` it is
  `<ui.Button>`.

### 12.3 Routes

A struct with the trait `RouteHandler` answers requests. The attribute at `serve` says which:

```ozone-files
// order.ky
@serializable
pub struct Order {
    id: int,
    product: string,
}

// get_order.ky
import { Order } from order;
import { OrderRepository } from orders;
import { Response } from std.http.response;
import { Arc } from std.sync;
import { Context, RouteHandler } from std.web.routing;

pub struct GetOrderHandler impl RouteHandler {
    orders: Arc<OrderRepository>,                   // the same one for all requests
    init(orders: Arc<OrderRepository>) { self.orders = orders; }

    @get("/orders/{id:int}")
    pub async fn serve(self: GetOrderHandler, ctx: Context): Response {
        let id = ctx.intParam("id") ?? return Response.notFound("There is no such order");
        let order = self.orders.get().find(id) ?? return Response.notFound(`There is no order ${id}`);
        return Response.json(order);
    }
}

// main.ky
import { GetOrderHandler } from get_order;
import { OrderRepository } from orders;
import { Arc } from std.sync;
import { App } from std.web.app;

async fn main(): void {
    let app = App();
    app.add(new GetOrderHandler(Arc<OrderRepository>(OrderRepository())));
    await app.listen("127.0.0.1", 8080) catch (e) console.log(e.message());
}
```

- **Y17.** `@get`, `@post`, `@put`, `@patch` and `@delete` stand at `serve` and name the whole path. There is no attribute at the struct. For JSON there are also typed routes (15.2). A second
  argument is the status if all goes well: `@post("/orders", 201)`.
- **Y18.** `{id}` in a path takes any text, `{id:int}` only a whole number. For other addresses, the route does not count.
- **Y19.** One handler serves many requests at the same time. So its fields cannot be changed in `serve`, except the types of 10.4.
- **Y20.** Two routes with the same method and path are an error when the program starts.

### 12.4 Data

```text
let user = try await db.first<User>(sql`select id, name from users where id = ${id}`);
```

- **Y20a.** `` sql`..` `` makes a query. The values in `${ }` are sent separately and never become part of the command, whatever they contain. There is no other
  way to put a value into a query.
- **Y21.** `@serializable` at a struct makes `Order.fromJson(text)`, which gives a `DecodeException!Order`, and `order.toJson()`.
- **Y22.** A field of the type `?T` or with a default may be missing in the text. Every other one has to be there. `@skip` leaves a field out, for secrets.
- **Y23.** `ctx.bind<PlaceOrder>()` reads the data of a request, from JSON or a form.
- **Y24.** An enum is written as its number (8.3), or as its text (8.2) if it has none.

## 13. Systems programming

Web apps need none of this. It is for protocols, C libraries, devices and shared memory. Here the compiler can no longer check everything, so it stays in few
places: a struct with a `deinit` around it (4.6), and safe functions on the outside.

### 13.1 Bytes and addresses

|           | For                                                   | Checked |
| --------- | ----------------------------------------------------- | ------- |
| `byte[N]` | bytes whose number is known while writing the program | yes     |
| `Buffer`  | bytes whose number is known only later, or that grow  | yes     |
| `ptr`     | an address from C, a device or `mem.alloc`            | **no**  |

```ozone
import std.mem;
import { Endian } from std.mem;

fn main(): void {
    let packet: byte[16] = [0; 16];
    let p = packet as ptr;
    mem.store<ushort>(p, 0, 443, Endian.Big);       // as in network protocols
    console.log(packet[0]);                         // prints: 1
    console.log(packet[1]);                         // prints: 187
    console.log(mem.load<ushort>(p, 0, Endian.Big));    // prints: 443
    mem.fill(packet, 255, 2);
    console.log(packet[1]);                         // prints: 255
}
```

| Functions of `std.mem`                                                        |                                                   |
| ----------------------------------------------------------------------------- | ------------------------------------------------- |
| `load<T>(p, offset, order)`, `store<T>(p, offset, value, order)`              | one number at an address                          |
| `copy(to, from, count)`, `copyAt(..)`, `fill(to, value, count)`, `fillAt(..)` | many bytes; for `copy`, the places may overlap    |
| `compare(a, b, count)`, `equals(a, b, count)`, `find(place, value, count)`    |                                                   |
| `alloc(count)`, `resize(p, count)`, `free(p)`, `allocAligned`, `freeAligned`  | memory that nobody watches                        |
| `size<T>()`, `alignment<T>()`, `offset<S>("field")`                           | the layout of a type, known while compiling       |
| `loadVolatile<T>(p, offset)`, `storeVolatile<T>(p, offset, value)`            | exactly one access each, for registers of devices |
| `bswap`, `rotl`, `rotr`, `clz`, `ctz`, `popcount`, `xorBytes`                 | bits                                              |

- **Z1.** For an array, a `Buffer` or a text, `copy`, `fill` and the like check the range and stop the program before they change anything. For a `ptr`,
  nothing is checked.
- **Z2.** The order of the bytes is always written, as a forgotten one is a frequent fault in protocols.
- **Z3.** An address is valid only as long as the array or `Buffer` it came from. That of a `Buffer` changes when it grows.
- **Z4.** `volatile` does not protect against other threads. `Atomic<T>` does, and `AtomicAt<T>(p)` for memory at an address.

### 13.2 The layout of a struct

```ozone
import std.mem;

@packed
struct Header {
    kind: byte,
    size: uint,
}

struct Point { x: byte, y: uint }

fn main(): void {
    console.log(mem.size<Header>());        // prints: 5
    console.log(mem.size<Point>());         // prints: 8
}
```

- **Z5.** A struct with only numbers, `bool`, `ptr` and arrays of them has the layout of C. For all others, it can change with every version of the
  compiler.
- **Z6.** `@packed` leaves no gaps between the fields. They can only be numbers except `decimal`, `bool`, `ptr`, arrays of them, and other `@packed`
  structs. It has no `deinit`.
- **Z7.** `@packed` does not change the order of the bytes. For protocols, use `mem.load` with `Endian.Big`.

A **union** has all its fields in the same place, for C libraries and calls of the system:

**New:**

```ozone
union Number {
    whole: uint,
    parts: byte[4],
}

fn main(): void {
    let n = Number { whole: 258 };
    console.log(n.parts[0]);        // prints: 2
    console.log(n.parts[1]);        // prints: 1
}
```

- **Z8.** The fields of a union are plain values, as in a `@packed` struct. Every one can be read; the compiler does not know which one was written last.
- **Z9.** It has the layout of C. For one of several cases in normal code, use an `enum`.

### 13.3 C functions (FFI)

A program can call every function that is written in C, and C can call functions of the program.

```ozone
extern("c") fn abs(n: int): int;
extern("c") fn strlen(text: string): long;

fn main(): void {
    console.log(abs(-5));           // prints: 5
    console.log(strlen("Ozone"));    // prints: 4
}
```

**New:**

```ozone
extern("c") fn getenv(name: string): ?ptr;
extern("c") fn strerror(number: int): ptr;
extern("c") fn printf(format: string, ...): int;

fn main(): void {
    let home = getenv("NOT_THERE");
    console.log(if (home == undefined) "missing" else string.fromC(home));      // prints: missing
    console.log(string.fromC(strerror(2)));     // prints: No such file or directory
    printf("%d of %d\n", 3, 5);                 // prints: 3 of 5
}
```

A function of the program that C calls:

```ozone
import std.mem;

extern("c") fn qsort(first: ptr, count: long, size: long, compare: (ptr, ptr) -> int): void;

struct Price {
    cents: int,
    init(cents: int) { self.cents = cents; }
}

fn compare(a: ptr, b: ptr): int { return (a as Price).cents - (b as Price).cents; }

fn main(): void {
    let prices: Price[3] = [Price(300), Price(100), Price(200)];
    qsort(prices as ptr, 3, mem.size<Price>(), compare);
    console.log(prices[0].cents);               // prints: 100
}
```

**Wrong:**

```ozone
extern("c") fn atexit(job: () -> void): int;

async fn later(): void { }

fn main(): void {
    atexit(later);                              // error E0902: C cannot wait for an `async` function
    atexit(() => { console.log("bye"); });      // error E0902: a closure is more than an address
}
```

| In C                                   | In Ozone                                                          |
| -------------------------------------- | ----------------------------------------------------------------- |
| `char`, `signed char`, `unsigned char` | `byte` for bytes and text, `sbyte` for a small number with a sign |
| `short`, `int`, `long long`, `int64_t` | `short`, `int`, `long`, `long`                                    |
| the same with `unsigned`               | `ushort`, `uint`, `ulong`, `ulong`                                |
| `long`                                 | `long` on macOS and Linux, **`int` on Windows**                   |
| `size_t`, `ssize_t`                    | `ulong` or `long`, `long`                                         |
| `float`, `double`, `bool`              | the same names                                                    |
| `const char *` as a parameter          | `string`                                                          |
| every other address                    | `ptr`, or `?ptr` if it may be `NULL`                              |
| `struct x *`                           | the struct (Z12)                                                  |

- **Z10.** `extern("m")` names a library of the system, `extern("c")` the C library. For functions from a `link.conf` (FF3) it is `extern("c")` as well. The
  types have to be those of the C function, as nobody can check them.
- **Z11.** A text is given to C with a 0 at its end. C cannot keep the address.
- **Z12.** A struct is given as its address. `p: Point` means that C uses it, `p: *Point` that C is responsible from then on.
- **Z13.** A result that C allocated is a `ptr`. A struct with a `deinit` takes it over (4.6).
- **Z14.** For a parameter that is a function in C, give the name of a function of your own. A closure is not possible.
- **FF1.** The table above says which type stands for which. Where a type of C has another size on another system, as `long` has on Windows, the declaration stands
  in an `@os` block. `decimal`, enums, `?int` and containers have no counterpart in C.
- **FF2.** `...` stands last in the declaration of a C function that takes any number of arguments. For it you can give numbers except `decimal`, `bool`, a text
  and a `ptr`. As in C, a smaller number than an `int` arrives as an `int`, and a `float` as a `double`. Nobody checks whether they fit the format.
- **FF3.** C code, assembly and libraries that belong to a program or a package are named in the file `link.conf` (see below).
- **FF4.** A C function that may give `NULL` has the result `?ptr`, so that nobody forgets the check. `undefined` is given to C as `NULL`.
- **FF5.** `string.fromC(p)` copies the text at `p`, up to its 0, into a `string`. C keeps its own.
- **FF6.** `sys.lastError()` from `std.sys` gives the error number of the system: `errno`, on Windows that of `GetLastError`. Read it directly after the call, before
  anything else is called and before the next `await`.
- **FF7.** `user as ptr` gives the address of an object, and `p as User` uses the object at an address, for example one that C hands through to your function.
  Nothing is checked: the object has to be there, and has to be a `User`.
- **FF8.** Every function can call a C function, also an `async` one. A C function that waits, such as `sleep`, holds up its thread for that time. A function that
  is given **to** C cannot be `async` and cannot return an exception.

**`link.conf`** lies in the folder of the `.ky` files that need it, or in one above it:

```text
# SQLite 3.55.0 as it comes from sqlite.org, unchanged.
[native]
* = sqlite3.c

[asm]
aarch64 = aarch64/p256.S
x86_64 = x86_64/p256.S
linux+aarch64 = aarch64/cpu_id.S

[lib]
linux = dl
windows = ws2_32
darwin+aarch64 = lib/libfoo.a
```

| Section    | What stands behind the `=`                                                                |
| ---------- | ----------------------------------------------------------------------------------------- |
| `[native]` | a `.c` file. It is compiled.                                                              |
| `[asm]`    | a `.S` file with assembly. It is assembled.                                               |
| `[lib]`    | the name of a library of the system, or a finished one as a file: `.a`, on Windows `.lib` |

Before the `=` stands for which system or processor it is meant: `*` for all, or the names of `@os` and `@arch` (15.5). `+` means that both have to be true. A name can
stand on several lines, and every line that fits counts. Files are found from the folder of the `link.conf`. A line that begins with `#` is a comment.

Every `link.conf` from the folder of an imported module up to the main folder of its package counts, and the library has its own in the same way. What nobody
imports is not built. If C code needs settings, write a small `.c` file with the `#define` lines and an `#include`, and name that one.

### 13.4 `simd`

The same step for several numbers at once:

**New:**

```ozone
fn main(): void {
    let a = simd.make<int4>(1, 2, 3, 4);
    let b = simd.splat<int4>(10);
    let c = a * b + a;
    console.log(simd.lane(c, 3));       // prints: 44
    console.log(simd.sum(c));           // prints: 110
}
```

- **Z15.** The types have the name of the number and how many there are: `byte16`, `int4`, `uint4`, `ulong2`, `float4`, `double4`.
- **Z16.** They calculate with the normal operators, element by element. `simd.load` and `simd.store` move them from and to an address.
- **Z17.** A function with `@cpu("aes")`, `@cpu("sha256")` or `@cpu("sha512")` can use these instructions of the processor. Call it only after a check that
  the processor has them.

### 13.5 The system

- **Z18.** `@os(..)` (11.3) and `@arch(x86_64)`, `@arch(aarch64)` choose code for a system or processor.
- **Z19.** `std.sys.ipc` has shared memory, semaphores, file locks and Unix sockets, for processes on one computer. `std.io.udp` has UDP.
- **Z20.** Only plain data belongs into shared memory: numbers, `bool` and `@packed` structs without a `ptr`.

## 14. Tests

A test is a function with `@test`, in a file that ends with `.test.ky` or `.test.kx`:

```ozone-files
// tests/price.test.ky
import std.assert;
import { withTax } from shop.price;

@test
fn test_tax_is_added(): void {
    assert.equal(withTax(100), 118);
    assert.isTrue(withTax(0) == 0);
}

@test
async fn test_order_is_found(): ShopException!void {
    let order = try await load(1);          // an exception makes the test fail, and shows its trace
    assert.equal(order.product, "Tea");
}
```

```text
$ ozone test
tests/price.test.ky
  passed  test_tax_is_added
  FAILED  test_order_is_found: ShopException.NotFound: there is no such article
```

- **AA1.** A test has no parameters and gives `void`. It can be `async` and can fail. An exception that reaches its end makes it fail.
- **AA2.** `std.assert` has `equal`, `notEqual`, `isTrue`, `isFalse`, `less`, `atMost`, `greater`, `atLeast`, `near` for a `double`, `contains` and `fail`. The
  message shows the line and both values.
- **AA3.** `ozone test` runs all tests of the project, `ozone test tests/price.test.ky` those of a file, `--filter tax` those with this in their name.
- **AA4.** `--leaks` finds lost memory, `--asan` wrong use of memory, `--tsan` threads that use the same memory without protection, and `--coverage` code that no
  test runs. In normal code the compiler finds these itself; the options are for `ptr` and C.
- **AA5.** A normal build leaves tests out.

## 15. Attributes

An attribute begins with `@`, stands before what it belongs to, and tells the compiler something about it:

| Attribute                                    | Stands before        | In short                        | Section |
| -------------------------------------------- | -------------------- | ------------------------------- | ------- |
| `@test`                                      | function             | a test                          | 15.1    |
| `@get`, `@post`, `@put`, `@patch`, `@delete` | method               | a route                         | 15.2    |
| `@status`                                    | case of an exception | the HTTP status for it          | 15.2    |
| `@serializable`, `@name`, `@skip`            | struct, field        | JSON and other formats          | 15.3    |
| `@deprecated`                                | function, method     | a warning for those who call it | 15.4    |
| `@os`                                        | block `{ }`          | only for some operating systems | 15.5    |
| `@arch`                                      | block `{ }`          | only for some processors        | 15.5    |
| `@packed`                                    | struct               | no gaps between the fields      | 15.6    |
| `@inline`, `@cpu`                            | function             | speed                           | 15.7    |
| `@send`                                      | `async fn`           | reserved                        | 15.8    |

**Wrong:**

```ozone
@tets                               // error E0107: there is no such attribute
fn test_sum(): void { }

@packed                             // error E0108: `@packed` belongs to a struct
fn sum(a: int, b: int): int { return a + b; }

fn main(): void { }
```

- **AB1.** These are all attributes. An unknown one is an error, and so is one in the wrong place.
- **AB2.** Several can stand one after the other, in any order, before `pub`.
- **AB3.** What stands in the brackets is known while compiling: a text, a number or a name.
- **AB4.** You cannot define attributes of your own. An attribute never runs code of yours.

### 15.1 `@test`

```ozone
import std.assert;

@test
fn test_sum(): void { assert.equal(2 + 3, 5); }

fn main(): void { }
```

- **AB5.** The function has no parameters and gives `void`. `ozone test` runs it, and a normal build leaves it out (chapter 14).

### 15.2 `@get`, `@post`, `@put`, `@patch`, `@delete` and `@status`

There are two ways to write a route. With a **`RouteHandler`**, `serve` gets the whole request and makes the response itself. That is the way for
pages (12.3):

```text
@get("/orders/{id:int}")
pub async fn serve(self: GetOrderHandler, ctx: Context): Response { .. }
```

A **typed route** is for JSON. The compiler reads the parameters from the request and turns the result into the response:

```ozone-files
// user_api.ky
exception UserException impl Exception {
    @status(404) Missing(id: int),
    @status(409) Taken(name: string),

    pub fn message(self: UserException): string {
        switch (self) {
            case UserException.Missing(id): { return `There is no user ${id}`; }
            case UserException.Taken(name): { return `${name} is taken`; }
        }
    }
}

pub struct UserApi {
    users: Arc<UserRepository>,
    init(users: Arc<UserRepository>) { self.users = users; }

    @get("/users/{id:int}")
    pub async fn show(self: UserApi, id: int): UserException!User {
        return self.users.get().find(id) ?? return UserException.Missing(id);
    }

    @post("/users", 201)
    pub async fn add(self: UserApi, input: NewUser): UserException!User {
        return try self.users.get().add(input);
    }
}
```

| Parameter of a typed route        | Comes from                   |
| --------------------------------- | ---------------------------- |
| one whose name stands in the path | the path                     |
| a struct with `@serializable`     | the body, as JSON or a form  |
| a number, text, `bool` or enum    | the query, such as `?page=2` |
| `ctx: Context`                    | the request itself           |

| Result                                           | Response                                                         |
| ------------------------------------------------ | ---------------------------------------------------------------- |
| a struct with `@serializable`, or a list of them | JSON                                                             |
| `Html`, `string`                                 | as it is                                                         |
| `void`                                           | 204, without a body                                              |
| `undefined`                                      | 404                                                              |
| an exception                                     | its `@status` and its `message()`, as `application/problem+json` |

- **AB6.** The first argument is the whole path, the second the status if all goes well. Without it, it is 200.
- **AB7.** `{id}` takes any text, `{id:int}` a whole number.
- **AB8.** A parameter `?T` or with a default may be missing in the request. If any other is missing or cannot be read, the answer is 400, and the
  method does not run.
- **AB8a.** If the struct from the body has the trait `Checked` (`std.web.validation`), its `check` runs before the method. If something is not
  allowed, the answer is 422 with the reasons, and the method does not run.
- **AB9.** `@status` is from 400 to 599. A case without it gives 500. Its text goes to the log and not to the client, as it could give away
  something about the server.
- **AB10.** `app.add(new UserApi(..))` adds all routes of a struct, `app.openApi(..)` describes them for others.

### 15.3 `@serializable`, `@name` and `@skip`

**New:**

```ozone
@serializable
struct User {
    id: int,
    name: string,
    email: ?string,
    @name("image_url") image: string = "/none.png",
    @skip passwordHash: string = "",
}

fn main(): void {
    let u = User { id: 1, name: "Ada", passwordHash: "x1" };
    console.log(u.toJson());                        // prints: {"id":1,"name":"Ada","image_url":"/none.png"}

    let v = User.fromJson("{\"id\": 2, \"name\": \"Eve\"}") catch return;
    console.log(v.name);                            // prints: Eve
}
```

- **AB11.** The struct gets `toJson()` and `fromJson(text)`, and with `encode` and `decode` every other format of `std.serde`, such as YAML and BSON.
- **AB12.** `fromJson` gives a `DecodeException!User`. A field of the type `?T` or with a default may be missing. Every other one has to be there.
- **AB13.** The types of the fields are numbers, texts, `bool`, enums, `?T`, lists, and other structs with `@serializable`. Anything else is an error.
- **AB14a.** `@name("image_url")` before a field gives the name that it has outside of the program, for reading and writing.
- **AB14.** `@skip` leaves a field out when writing and reading. It needs a default or a `?T`.

### 15.4 `@deprecated`

```ozone
@deprecated("use total")
fn sum(a: int, b: int): int { return a + b; }

fn main(): void { console.log(sum(1, 2)); }         // prints: 3
```

```text
main.ky:4:31: warning W0201: `sum` is deprecated: use total
```

- **AB15.** Every call gives the warning, with the text. The program is still built.

### 15.5 `@os` and `@arch`

```ozone
@os(windows) { const SEPARATOR = "\\"; }
@os(posix) { const SEPARATOR = "/"; }

fn main(): void {
    console.log(SEPARATOR.length);                  // prints: 1
    @os(not windows) { console.log("not Windows"); }    // prints: not Windows
}
```

- **AB16.** They stand before a block, at the top of a file or in a function. For other systems, what is in the block does not exist: it is not even
  checked.
- **AB17.** `@os` knows `windows`, `linux`, `darwin` (macOS) and `posix` (both of the last two).

`@arch` does the same for the architecture of the processor. It can stand alone or in an `@os` block, and then both have to be true:

```ozone
@arch(aarch64) { const REGISTERS = 31; }
@arch(x86_64) { const REGISTERS = 16; }

fn main(): void {
    console.log(REGISTERS > 0);                     // prints: true
    @os(linux) {
        @arch(aarch64) { console.log("Linux on ARM"); }
    }
}
```

| `@arch`   | Processors                                                   |
| --------- | ------------------------------------------------------------ |
| `x86_64`  | Intel and AMD, 64 bits                                       |
| `aarch64` | ARM, 64 bits: Apple M1 and later, AWS Graviton, Raspberry Pi |

- **AB17c.** `@arch` can stand alone or inside an `@os` block. Code that has to be different on Intel and on ARM is written with it.
- **AB17a.** What counts is the system and processor that the program is built **for**, not the one it is built on.
- **AB17b.** If a program only wants to know it, `std.platform` has `platform.os` and `platform.arch` as texts.
- **AB18.** Several are separated by a comma, `@os(linux, darwin)`. `not` turns the choice around.

### 15.6 `@packed`

The fields of the struct follow each other without gaps, for protocols and files. See 13.2.

### 15.7 `@inline` and `@cpu`

- **AB19.** `@inline` puts a function into every caller, with `--release`. The compiler does that by itself for most small functions. So use it only if a
  measurement shows that it helps.
- **AB20.** `@cpu("aes")`, `@cpu("sha256")` and `@cpu("sha512")` allow a function to use these instructions. On a processor without them, the program
  would crash. So call it only after a check with `std.crypto.cpu`.

### 15.8 `@send`

- **AB21.** `@send` is reserved for tasks that may move to another thread while they wait. It has no effect yet.

## 16. The grammar

The grammar is in `ozone.ebnf`, and only there. `python3 tools/check-grammar.py` reads every sample of this document with it, so the two cannot drift
apart. It says what a program looks like. What it means, such as types, stands in the chapters before.

What binds tighter stands further down:

| Operators                                        |                                               |
| ------------------------------------------------ | --------------------------------------------- |
| `catch`                                          |                                               |
| `??`, `\|\|`                                     | not mixed without brackets: `(a ?? b) \|\| c` |
| `&&`                                             |                                               |
| `\|`, then `^`, then `&`                         | bits                                          |
| `==` `!=`                                        |                                               |
| `<` `>` `<=` `>=`                                |                                               |
| `<<` `>>`                                        |                                               |
| `+` `-`                                          |                                               |
| `*` `/` `%`                                      |                                               |
| `try` `await` `spawn` `-` `!` `~` before a value |                                               |
| `f(..)` `a[..]` `.name` `?.name` `as T`          |                                               |

- **GA1.** Operators of the same line go from left to right: `10 - 3 - 2` is 5.
- **GA2.** `as` binds tightly: `a + b as long` is `a + (b as long)`.
- **GA3.** Assigning is a statement and has no value. So `if (a = b)` is an error.
- **GA4.** Every statement without a block ends with `;`.

## 17. Errors and warnings

```text
shop.ky:12:9: error E0504: `user` no longer exists here
    close(user) in line 11 deleted it
```

The first line says where and what, the second why or what to do, with the names from the program. An error stops the build, a warning does not. A number
never changes its meaning.

### The text of the program

| Number | What is wrong                                                                                          | What to do                                                                                                                                           |
| ------ | ------------------------------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------- |
| E0101  | Something else is expected here.                                                                       | Look at what the message names. For a form from another language, such as `class`, `throw`, `null`, `i++` or `a ? b : c`, it names the one of Ozone. |
| E0102  | A `;` is missing.                                                                                      | Add it at the end of the statement.                                                                                                                  |
| E0103  | This word belongs to the language.                                                                     | Choose another name.                                                                                                                                 |
| E0105  | Nested too deeply.                                                                                     | Move a part into a function of its own.                                                                                                              |
| E0107  | There is no such attribute.                                                                            | Check the spelling.                                                                                                                                  |
| E0108  | The attribute stands in the wrong place, or its arguments are wrong.                                   | Put it before what it is made for. `@os` and `@arch` stand around declarations or statements.                                                        |
| E0109  | Unknown system or processor.                                                                           | Use one that the message lists.                                                                                                                      |
| E0110  | Markup in a `.ky` file.                                                                                | Rename the file to `.kx`.                                                                                                                            |
| E0111  | An element is not closed.                                                                              | Add the closing tag, or `/>`.                                                                                                                        |
| E0112  | The component does not know this attribute, or one is missing.                                         | Compare with its parameters.                                                                                                                         |
| E0113  | The component has no place for content.                                                                | Add `<slot/>` to it.                                                                                                                                 |
| E0114  | `break` or `continue` outside of a loop, `break` in a `case`, or one of them or `return` in a `defer`. | Remove it. A `case` ends by itself.                                                                                                                  |
| E0116  | This text does not end on its line.                                                                    | Add the `"`, or use `` ` `` for several lines.                                                                                                       |
| E0117  | More than one character between `'`.                                                                   | Use `"` for a text.                                                                                                                                  |

### Names and modules

| Number | What is wrong                                                          | What to do                                                                          |
| ------ | ---------------------------------------------------------------------- | ----------------------------------------------------------------------------------- |
| E0201  | Unknown name.                                                          | Check the spelling. The message shows a similar name, if there is one.              |
| E0202  | The name is not imported.                                              | Add the import that the message shows.                                              |
| E0203  | There is no such module.                                               | Check the path and `project.json`.                                                  |
| E0204  | The module does not have this name.                                    | Check the spelling.                                                                 |
| E0205  | The name is not public.                                                | Write `pub` in front of it in its file, if others may use it.                       |
| E0206  | The name is declared twice, or two cases have the same text or number. | Rename one, or import it with `as`.                                                 |
| E0208  | Unknown type.                                                          | Check the spelling, or import it.                                                   |
| E0209  | There is no such field or method.                                      | Check the spelling. For a type parameter, add `where T: ..`.                        |
| E0210  | The enum has no such case.                                             | Check the spelling.                                                                 |
| E0211  | Two packages have the same module.                                     | Remove one of them from `project.json`.                                             |
| E0212  | The program has no `main`.                                             | Add `fn main(): void { }`.                                                          |
| E0213  | Modules import each other in a circle.                                 | Move what both need into a third one.                                               |
| E0214  | The values beside the cases of an enum do not fit together.            | Give every case a whole number, or none. A text can stand beside any of the others. |
| E0215  | A case carries an object.                                              | Put the object into a struct, with an enum beside it.                               |
| W0201  | This is deprecated.                                                    | Use what the message names.                                                         |
| W0202  | The name of an exception does not end with `Exception`.                | Rename it.                                                                          |

### Types and numbers

| Number | What is wrong                                                     | What to do                                                                                                                             |
| ------ | ----------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| E0301  | The number does not fit into its type.                            | Use a larger type, such as `long`.                                                                                                     |
| E0302  | This conversion could lose something.                             | Write `as` if that is intended.                                                                                                        |
| E0303  | `as` cannot convert this.                                         | Use a function for it, such as `string.parseInt`.                                                                                      |
| E0304  | Another type is needed here.                                      | Compare both types in the message.                                                                                                     |
| E0305  | Wrong number of arguments.                                        | Compare with the parameters in the message.                                                                                            |
| E0306  | Wrong number of types between `<` and `>`.                        | Compare with the declaration.                                                                                                          |
| E0307  | The types do not follow from the arguments.                       | Write them: `f<int>(..)`.                                                                                                              |
| E0308  | The type does not have this trait.                                | Add `impl` to it, or use another type.                                                                                                 |
| E0309  | The operator does not work with these types.                      | Convert one, or use a method.                                                                                                          |
| E0310  | This comparison always gives the same.                            | Check what was meant.                                                                                                                  |
| E0311  | `==` does not work for this type.                                 | Compare the fields, or give the struct `impl Equal`.                                                                                   |
| E0312  | A condition has to be a `bool`.                                   | Write what is meant: `n != 0`, `name != undefined`.                                                                                    |
| E0313  | The two branches have different types.                            | Give both the same type.                                                                                                               |
| E0314  | The array has another length or another type of elements.         | Compare with the declaration.                                                                                                          |
| E0315  | The type of `[]` is not known.                                    | Write it: `let a: int[0] = [];`.                                                                                                       |
| E0316  | This value has no text.                                           | Put its fields into the text.                                                                                                          |
| E0317  | This is not a function.                                           | Remove the brackets.                                                                                                                   |
| E0318  | This cannot change.                                               | Use `let` in place of `const`. A `readonly` field is changed by a method of its struct. The variable of `for (x in xs)` never changes. |
| E0319  | `str` holds only text that is written in the program.             | Use `string`.                                                                                                                          |
| E0320  | A path through the function ends without a value.                 | Add a `return`.                                                                                                                        |
| E0321  | The `switch` does not handle every case.                          | Add the missing ones, or `default`.                                                                                                    |
| E0322  | This `case` can never run.                                        | Remove it: an earlier one has the same value.                                                                                          |
| E0323  | The value of a `case` has to be known while compiling.            | Use a number, a text, a `const` or a case of an enum.                                                                                  |
| E0324  | The type of this value is not known.                              | Write it after the name.                                                                                                               |
| E0325  | This parameter needs a default, since one in front of it has one. | Give it one, or put it in front of the others.                                                                                         |
| E0326  | The position lies outside of the array, or a length is not known. | Compare with the length. A length is a number or a `const`.                                                                            |
| E0327  | This type cannot stand for a type parameter.                      | Leave the `?` out, or use the type that the message names.                                                                             |
| E0328  | A generic function or struct would need types without end.        | Do not put the type parameter into a larger type in each round.                                                                        |
| W0301  | This code never runs.                                             | Remove it.                                                                                                                             |

### Missing values and exceptions

| Number | What is wrong                                                    | What to do                                                   |
| ------ | ---------------------------------------------------------------- | ------------------------------------------------------------ |
| E0401  | The value may be `undefined`.                                    | Use `??`, `?.`, or a check with `if`.                        |
| E0402  | The value may be an exception.                                   | Use `try` or `catch`.                                        |
| E0403  | An exception would get lost.                                     | Use `try` or `catch`, also if the result is not needed.      |
| E0404  | `try` passes on another type of exception than the function has. | Turn it into yours: `catch (e) return MyException.Case(..)`. |
| E0405  | `catch` or `??` gives another type.                              | Give the type of the value in front of it.                   |
| E0406  | This cannot fail, or nothing in a `try` block can.               | Remove `try` or `catch`.                                     |
| E0407  | The variable has no value.                                       | Give it one where it is declared.                            |
| E0408  | The exception has no `message`, or no `impl Exception`.          | Add it.                                                      |

### Objects and memory

| Number | What is wrong                                                             | What to do                                                                                           |
| ------ | ------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------- |
| E0501  | An object from `new` is never deleted on this path.                       | Write `defer delete x;` after `new`, or `errdefer delete x;` if it is handed on.                     |
| E0502  | An object from `new` is made here and nobody has it.                      | Put it into a variable, or make it without `new`.                                                    |
| E0503  | The object is deleted twice.                                              | Remove one `delete`.                                                                                 |
| E0504  | The object no longer exists here.                                         | Use it before the line that the message names.                                                       |
| E0506  | This object is not yours to delete or hand on.                            | Only what you have as a `*T` can be deleted or handed on. In `deinit`, the fields end by themselves. |
| E0507  | The object is still in use: by a loop, or because the call gets it twice. | Do it after the loop, or give a copy to the call.                                                    |
| E0508  | An object without `new` cannot be kept here.                              | Store `x.copy()`, or take a `*T`.                                                                    |
| E0510  | The object may no longer exist here: it ended on one path.                | Let it end on all paths or on none.                                                                  |
| E0511  | The object in this variable would get lost.                               | `delete` it first.                                                                                   |
| E0513  | The object ends with its block, but something would use it afterwards.    | Make it with `new`, or return the variable itself (M12c).                                            |
| E0515  | The result is new on one path and a part of an argument on another.       | Write `.copy()` for the part, or make two functions.                                                 |
| E0520  | `mem.take` or `mem.replace` needs a field or an element.                  | Use the variable itself.                                                                             |
| E0522  | The variable cannot change, as a closure that is kept uses it.            | Keep the value in an object.                                                                         |
| E0523  | This object cannot be copied.                                             | Hand it on, or give the struct a `copy` of its own.                                                  |
| E0524  | A `T` is kept on one path only.                                           | Keep it on every path or on none.                                                                    |

### Tasks and threads

| Number | What is wrong                                                                 | What to do                                                   |
| ------ | ----------------------------------------------------------------------------- | ------------------------------------------------------------ |
| E0601  | `await`, `spawn` or an `async` call in a function that is not `async`.        | Make the function `async`.                                   |
| E0602  | `await` or `spawn` is missing before an `async` call.                         | Add one of them.                                             |
| E0603  | Nobody waits for this task or thread.                                         | Write `await task;`, or `thread.join();`.                    |
| E0604  | The task could live longer than what it uses.                                 | Put it into a variable and await it, or hand it a `*T`.      |
| E0605  | A task that still runs uses this object.                                      | Await the task first.                                        |
| E0606  | Several tasks or threads could change this at the same time.                  | Use `Atomic`, `Locked` or a channel.                         |
| E0607  | This cannot be started with `spawn`.                                          | Call an `async` function that does it.                       |
| E0608  | A normal function is needed here, not an `async` one, or the other way round. | Compare with the type in the message.                        |
| E0609  | `await` while a lock is held.                                                 | Take what you need out of the lock first.                    |
| E0610  | A task without a variable cannot fail or give a value.                        | Handle the exception in it, or put the task into a variable. |

### Structs and traits

| Number | What is wrong                                                                                                                                        | What to do                                                                             |
| ------ | ---------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------- |
| E0701  | `init` or `deinit` is written with `fn`, `pub` or `self`.                                                                                            | Write `init(..) { }` and `deinit() { }`.                                               |
| E0702  | `init` or `deinit` is called.                                                                                                                        | Write `T(..)` or `new T(..)`; `deinit` runs by itself.                                 |
| E0703  | `init` does not set this field on every path.                                                                                                        | Set it, give it a default, or make it a `?T`.                                          |
| E0704  | The field is read before it has a value, or it has an object on some paths only where it is assigned again (S6b) or where the `init` can fail (S6c). | Set it first, or once on each path.                                                    |
| E0705  | Making this object can fail.                                                                                                                         | Write `try T(..)`.                                                                     |
| E0706  | A field is missing between `{` and `}`.                                                                                                              | Add it.                                                                                |
| E0707  | The struct contains itself.                                                                                                                          | Make the field a `?*T`.                                                                |
| E0708  | The struct has an `init`, or has none.                                                                                                               | With one, write `T(..)`, without one `T { .. }`.                                       |
| E0709  | A function of the trait is missing or different.                                                                                                     | Write it as in the trait.                                                              |
| E0712  | This type cannot be used here, such as in a `@packed` struct or a `union`.                                                                           | Use one of those that the message names.                                               |
| E0715  | This type cannot have this trait.                                                                                                                    | Put an enum into a struct that implements it. For `Copy`, write a `copy()` or nothing. |
| E0716  | This trait can only stand behind `where`.                                                                                                            | Write `fn f<T>(a: T): void where T: Same`.                                             |

### Web and data

| Number | What is wrong                                    | What to do                                                                 |
| ------ | ------------------------------------------------ | -------------------------------------------------------------------------- |
| E0801  | The path of the route is wrong.                  | Begin with `/`, and close every `{`.                                       |
| E0802  | The path and the parameters do not fit together. | Use the same names in both.                                                |
| E0803  | A route cannot read this parameter.              | Use a number, a text, a `bool`, an enum, or a struct with `@serializable`. |
| E0804  | A route cannot send this result.                 | Give the struct `@serializable`, or make a `Response`.                     |
| E0805  | Two routes have the same path.                   | Change one of them.                                                        |
| E0806  | A route has to be a method of a struct.          | Move it into one.                                                          |
| E0807  | This status does not fit here.                   | For a case of an exception, use 400 to 599.                                |
| E0808  | Nothing would call `check`.                      | Add `impl Checked` to the struct.                                          |
| E0809  | `@serializable` cannot convert this field.       | Use another type, or `@skip` with a default.                               |
| E0810  | The query does not select a field of the struct. | Add the column, or make the field a `?T`.                                  |
| E0811  | This value cannot stand in a query.              | Use a number, a text, a `bool`, or another query.                          |
| E0812  | Text where `Html` is needed.                     | Use an element.                                                            |

### System and C

| Number | What is wrong                                                  | What to do                                                              |
| ------ | -------------------------------------------------------------- | ----------------------------------------------------------------------- |
| E0901  | The function uses an instruction that not every processor has. | Add `@cpu(..)`, and check for it before the call.                       |
| E0902  | C cannot call or receive this.                                 | Give the name of a normal function, a number, a text or a `ptr`.        |
| E0903  | A fault in the compiler.                                       | Please report it, with the program.                                     |
| E0904  | A line in `link.conf` is wrong, or its file is missing.        | Correct the line that the message names.                                |
| E0905  | The library is not on this computer.                           | Install it, correct its name in `extern(..)`, or add it to `link.conf`. |

### When a program stops

These faults only show up while a program runs. They have no number, but the file and line, and the call stack:

| Message                                           | What to do                                                        |
| ------------------------------------------------- | ----------------------------------------------------------------- |
| `position 7 is outside of an array with 3 values` | Check the position, or go through the array with `for (x in xs)`. |
| `2147483647 + 1 does not fit into an int`         | Use a larger type.                                                |
| `division by zero`                                | Check the number before.                                          |
| `300 does not fit into a sbyte`                   | Check the number before `as`.                                     |
| `1 << 40` moves an int by more bits than it has   | Check the number behind `<<` or `>>`.                             |
| `no memory left`                                  | The program needs more memory than the computer gives it.         |

## Decided

On 29 December 2026. The library follows these rules without exceptions and is changed where it does not.

|                        | Decision                                                                                                                                                                                            |
| ---------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **A1**                 | With `new` you write `delete`, without `new` the compiler ends it. `delete` for something made without `new` is an error.                                                                           |
| **A2**                 | Everything in the library, such as `Buffer`, `Arc` and the containers, follows A1.                                                                                                                  |
| **A3**                 | There is no `@handle`.                                                                                                                                                                              |
| **A4**                 | Structs, arrays and containers are objects: `let b = a;` and a call never copy them. Numbers and text are values (4.2).                                                                             |
| **A5**                 | The type says who is responsible: `*User` has to be deleted or handed on, `User` is only used (4.3). It replaces what was decided before, that the compiler sees it in the body.                    |
| **A6**                 | One name for each type of number.                                                                                                                                                                   |
| **A8**                 | `deinit` cannot delete fields (M21).                                                                                                                                                                |
| **A9**                 | If there is no memory left, `new` stops the program (M4).                                                                                                                                           |
| **B2 to B9, B11, B12** | The refinements of 29 December are approved and in the chapters. `?? return`, `catch return`, `break` and `continue` (B4) are in chapter 7.                                                         |
| **B8**                 | One way to write it: `undefined`, not `null`; `if (c) a else b`, not `c ? a : b`; `(int) -> int` as a type, not `=>`.                                                                               |
| **D1**                 | A closure uses the variables around it themselves. If it is kept, they can no longer change (6.4).                                                                                                  |
| **D2**                 | Parameters can have defaults (F4).                                                                                                                                                                  |
| **D3**                 | A closure ends by itself (F20).                                                                                                                                                                     |
| **D4**                 | Whether a function keeps a closure, the compiler sees in its body (F21).                                                                                                                            |
| **I1**                 | Three forms of `import`: `import std.mem;`, `import { X } from ..;`, `import * as x from ..;`. The full path in the code, `std.mem.take(x)`, goes; two modules with the same last name need `* as`. |
| **Goal**               | Ozone is a better TypeScript, not a copy: familiar where TypeScript is good, different where it lets faults through.                                                                                |
| **E1**                 | `exception`, with a name that ends with `Exception`. It is returned, never thrown.                                                                                                                  |
| **E2**                 | Every exception implements the trait `Exception`, written out as `impl Exception` (7.2). It writes `message()` itself and gets `trace()` from the trait.                                            |
| **E3**                 | `catch` behind a single call, and a `try { } catch (e) { }` block for several (7.3).                                                                                                                |
| **H1**                 | One form for what a case carries, with names: `Circle(radius: int)`.                                                                                                                                |
| **H2**                 | Every enum has a text for people, `toString()` and `from(..)` (8.2), and its cases can have numbers (8.3).                                                                                          |
| **H3**                 | A warning if the name of an exception does not end with `Exception`.                                                                                                                                |
| **H4**                 | The trait `Exception` is in `src/lib/std/exception.ky` and known in every file without an import.                                                                                                   |
| **J1**                 | A generic function is checked once, where it is written (N2).                                                                                                                                       |
| **J2**                 | The traits `Equal`, `Order`, `Hash` and `Copy` (9.3).                                                                                                                                               |
| **J3**                 | `s as Square` gives a `?Square` (T5).                                                                                                                                                               |
| **J4**                 | A fault that stops the program also prints the call stack (P5).                                                                                                                                     |
| **J5**                 | `const` protects the object too, also one made with `new` (V11).                                                                                                                                    |
| **K1**                 | A normal function cannot call an `async` one (W2).                                                                                                                                                  |
| **K2**                 | If a block ends early, its tasks are cancelled (W5). A task without a variable cannot fail (W8).                                                                                                    |
| **K3**                 | `concurrency.map(list, f, limit)` (W9).                                                                                                                                                             |
| **K4**                 | A channel has one `receive()`, which gives a `?T` (W10).                                                                                                                                            |
| **K5**                 | `await t.done()` for a thread in an `async` function (W16).                                                                                                                                         |
| **L1**                 | `console`, `Exception`, `string` and `simd` are known without an import, nothing else (X8).                                                                                                         |
| **L2**                 | Only `pub`, no `export`.                                                                                                                                                                            |
| **Q1**                 | The functions of a text are called on it: `name.trim()` (V7b).                                                                                                                                      |
| **Q2**                 | `length` for everything that has one (V7b).                                                                                                                                                         |
| **Q5**                 | There is no module `bytes`.                                                                                                                                                                         |
| **Q3, Q4**             | Refused: `self` keeps its type, and `List`, `Map` and `Set` are imported.                                                                                                                           |
| **U1**                 | `serve(self: X, ctx: Context): Response` (12.3).                                                                                                                                                    |
| **U2**                 | `self: *T` for the last call on an object (6.2).                                                                                                                                                    |
| **KX**                 | `.ky` is for code, `.kx` for code with markup.                                                                                                                                                      |
| **KX1**                | Component names begin with a capital letter (Y16).                                                                                                                                                  |
| **KX2**                | A page that begins with `<html>` gets `<!DOCTYPE html>` by itself (Y1a).                                                                                                                            |
| **KX3**                | An attribute that a component does not know is an error, unless it has `...rest` (Y14).                                                                                                             |
| **KX4**                | `disabled={false}` leaves the attribute out (Y10).                                                                                                                                                  |
| **SY1**                | `union` works, for plain values only (13.2).                                                                                                                                                        |
| **SY2**                | `simd` types with the names of our numbers and normal operators (13.4).                                                                                                                             |
| **TE1**                | A test can fail with an exception (AA1).                                                                                                                                                            |
| **AT1**                | Two ways for routes: `RouteHandler` for pages, typed routes for JSON (15.2).                                                                                                                        |
| **AT2**                | One name for each system and processor (AB17). `@arch` can stand alone or in an `@os` block (AB17c).                                                                                                |
| **AT3**                | `@name("image_url")` for a field whose name outside is a different one (AB14a).                                                                                                                     |
| **AT4**                | These went: `@handle`, `@native`, `@wasm`, `@route`, and `@from` and `@derive` with `...from(x)`.                                                                                                   |
| **GR1**                | Behind a dot and as the name of a method, every word is allowed (F8a).                                                                                                                              |
| **GR2**                | `'a'` is the number of one character (V7d).                                                                                                                                                         |
| **GR3**                | `` sql`..` `` for queries (12.4).                                                                                                                                                                   |
| **GR4**                | A text over several lines stands between `` ` `` (V7c).                                                                                                                                             |
| **GR5**                | There is no `lends`. An object as the result of a function without a body is made for you (M12a). It replaces the first version, which said the opposite.                                           |
| **DQ**                 | From the design: no mixed results (M12b), the same object twice (M13a), and what `T` means for a `*User` (N4a). All of it is decided while compiling and costs nothing in the program.              |
| **FF**                 | C functions (13.3): `...`, `?ptr`, `string.fromC`, `sys.lastError`, and `link.conf` with the sections `[native]`, `[asm]` and `[lib]`.                                                              |
| **F1a**                | A value has the type that is written for it, in a call, after `return` and everywhere else, with a short list of what fits as well (6.1).                                                           |
| **GR6**                | There is no `&x`, `owned`, `mut`, `let` without a value, assigning after `catch`, or `for` in `${ }`.                                                                                               |
| **A10**                | A field starts empty only if "empty" is a normal value of its type. An enum, and an object whose `init` needs arguments, have to be set (3.2). There is no `string.empty`, since `""` is the same.  |

## To approve

Nothing at the moment.

### Thought about and left out

- **Fields that point to an object of somebody else** (M20 stays). It would need lifetimes in the types, as in Rust.
- **Going on after a stop**, as `recover` in Go does. What was half done would stay behind, and memory would be lost.
- **`==` for whole structs by itself, overloading, exceptions that are thrown.** They hide what a line does.
