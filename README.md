# effect-schema-zig

Decode JSON using a native Zig description of an
[Effect Schema](https://www.npmjs.com/package/effect/v/4.1.1). A successful
decode produces a projected JSON value. A rejection identifies the first
failing field or array element. The optional lazy adapter runs with
[effect-zig](https://github.com/smithersai/effect-zig).

This library targets the JSON subset below. Translate the schema once
in Zig. The application needs no JavaScript runtime.

## Read a task list

Use Zig 0.17.1 and Git on Linux x86-64. The initial build needs a writable
cache and access to GitHub for the two pinned dependency archives.

```sh
git clone https://github.com/smithersai/effect-schema-zig.git
cd effect-schema-zig
zig build example
zig build test --summary all
```

The [example](examples/demo.zig) decodes a list of tasks. It discards an
extra property and treats a missing completion flag as pending. Expect
these two lines on standard error.

```text
todo build
done check
```

## Find a bad array element

Run `zig init` in a new sibling directory beside `effect-schema-zig`.
In the new application's `build.zig.zon`, add the following entry inside
`.dependencies`.

```zig
.effect_schema = .{ .path = "../effect-schema-zig" },
```

In the application's `build.zig`, after creating `exe`, add the import.

```zig
const schema = b.dependency("effect_schema", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("effect_schema", schema.module("effect_schema"));
```

Replace `src/main.zig` with this program.

```zig
const std = @import("std");
const s = @import("effect_schema");

pub fn main(init: std.process.Init) !void {
    var decoder = try s.Decoder.init(init.gpa, &.{ .structure = &.{
        .{ .key = "names", .schema = &.{ .array = &.string } },
    } });
    defer decoder.deinit();
    var result = try decoder.decodeJson(init.gpa,
        \\{"names":["one",false]}
    , .{});
    defer result.deinit();

    switch (result.outcome) {
        .success => return error.ExpectedRejection,
        .failure => |path| std.debug.print("{s}[{d}]\n", .{ path[0].key, path[1].index }),
    }
}
```

Run `zig build run`. Expect `names[1]` on standard error. The key and the
zero-based index are separate path segments. The example knows the shape
of this particular failure. For arbitrary input, handle each segment
with a switch and allow an empty path for a root issue.

If the module cannot be found, verify the relative path to the library's
`build.zig.zon` and the underscore in `effect_schema`. For a network error
during the first build, check access to the GitHub archive URLs in the
[manifest](build.zig.zon). Keep the package hashes intact.

## Translate a schema

| Effect 4.1.1 | Zig declaration |
|---|---|
| String, Number, Boolean, Null, Unknown | `.string`, `.number`, `.boolean`, `.nil`, `.unknown` |
| NonEmptyString | `.non_empty_string` |
| String.check(isMinLength(1), isMaxLength(8)) | `.{ .string_length = .{ .min = 1, .max = 8 } }` |
| Int | `.int` |
| Int.check(isGreaterThanOrEqualTo(0)) | `.{ .bounded_int = .{ .min = 0 } }` |
| Literal of a JSON scalar | `.{ .literal = .{ .boolean = false } }` |
| Literals of strings | `.{ .literals = &.{ "open", "done" } }` |
| Array of strings | `.{ .array = &.string }` |
| Record with string keys and numeric values | `.{ .record = &.number }` |
| NullOr of a number | `.{ .nullable = &.number }` |
| Struct with fields | `.{ .structure = &fields }` |
| Union of tagged structs | `.{ .tagged_union = .{ .members = &.{ opened, closed } } }` |
| optional | Set `.presence = .optional` on the field |
| optionalKey | Set `.presence = .optional_key` on the field |

String lengths count UTF-16 units, as in Effect. For example, `"🚀"` takes
two units and `"é"` takes one. NonEmptyString accepts a single space.
Integer checks accept whole numbers from −9,007,199,254,740,991 through
9,007,199,254,740,991. Supply either or both inclusive bounds to narrow
that range. For example, `.{ .bounded_int = .{ .min = 0, .max = 100 } }`
allows whole percentages. `Decoder.init` returns `error.InvalidBounds`
when a minimum exceeds its maximum or an integer bound is unsafe.

Supply a nonempty list of fields with unique keys in JavaScript enumeration
order. Structs drop undeclared keys. A required field must be present even
when its schema is Unknown. Only omission is optional. Use a nullable
schema to accept an explicit null. `Struct({})` has distinct behavior in
Effect and yields `error.EmptyStruct` here.

Choose the matching presence rule when reporting errors. Suppose an
optional property named `row` holds a struct with `ok: Literal(true)`.
For `{"row":{"ok":false}}`, Effect's `optional` rejects the candidate at
`row`. Its `optionalKey` checks the field and reports `row.ok`. Both
accept an absent row. For `NullOr` and `optional` structs with required
single literal fields, at least one such field must match and no other
present tag may disagree before the decoder reports a deeper path.

`Decoder.init` compiles a private copy of the definition. Reuse the decoder
and call `deinit` once. The [Zod Zig parser](https://github.com/smithersai/zod-zig)
handles JSON, projection, record ordering and typed paths. Each
`decodeJson` result owns its data and remains valid after the input and
decoder are released. Always deinitialize both accepted and rejected
results. Malformed input returns `error.InvalidJson`. Allocation failure
and the parser's depth and visit limits use separate errors. For schemas
with tagged unions, a nested rejection reparses the input in a temporary
arena to locate the union boundary. Successes need one parse.

## Choose a record by tag

Use a tagged union for records such as Smithers' [Outcome](tests/schemas.json).
Here an open event needs a name and a close event needs an integer code.
Place these declarations after the imports in the array example.

```zig
const opened: s.Schema = .{ .structure = &.{
    .{ .key = "_tag", .schema = &.{ .literal = .{ .string = "open" } } },
    .{ .key = "name", .schema = &.non_empty_string },
} };
const closed: s.Schema = .{ .structure = &.{
    .{ .key = "_tag", .schema = &.{ .literal = .{ .string = "close" } } },
    .{ .key = "code", .schema = &.int },
} };
const event: s.Schema = .{ .tagged_union = .{ .members = &.{ opened, closed } } };
```

Change `.array = &.string` to `.array = &event` and use this input.

```json
{"names":[{"_tag":"open","name":"ok"},{"_tag":"missing"}]}
```

The unknown tag fails at `names[1]`. A missing tag fails there too.
For `{"_tag":"close","code":false}` as the second element, the decoder
selects the close schema and reports `names[1].code`.

Supply at least two structs. Each needs a distinct required string literal
at `_tag`. To use a different field, set `.key` in `.tagged_union` and
use that field in every member. Duplicate, missing or optional tags and
additional required literal fields cause `error.InvalidTaggedUnion`.

## Run lazily

The adapter borrows a request and reads its input on every run. Keep
the request, decoder, input and arena alive through evaluation.

```zig
var arena = std.heap.ArenaAllocator.init(init.gpa);
defer arena.deinit();
const request: s.Request = .{ .decoder = &decoder, .source = input, .arena = &arena };
const plan = request.decodeUnknownEffect();
const exit = plan.run();
```

Success carries a JSON value. A typed failure carries `.issue` with its
path or `.decode` with the Zig error. All runs allocate in the caller's
arena, including input parsing and intermediate data. Reset or destroy
the arena when all consumers have finished. To release each result
independently, use `decodeJson`.

## Reuse a plan with different requests

A queue worker can select a different borrowed request for each job.
The `s.effect` export provides the same Effect types that the lazy
adapter uses. The example requires only the `effect_schema` import
from the application above.

Replace the application's `src/main.zig` with this code and run
`zig build run`.

```zig
const std = @import("std");
const s = @import("effect_schema");

const Input = struct {
    pub const Service = *const s.Request;
};

fn decode(_: void, input: *const s.Request) s.effect.Effect(std.json.Value, s.Failure) {
    return input.decodeUnknownEffect();
}

pub fn main(init: std.process.Init) !void {
    var decoder = try s.Decoder.init(init.gpa, &.int);
    defer decoder.deinit();
    const read = s.effect.service(Input, s.Failure).flatMap({}, decode);
    for ([_][]const u8{ "10", "false", "42" }) |source| {
        var arena = std.heap.ArenaAllocator.init(init.gpa);
        defer arena.deinit();
        const input: s.Request = .{ .decoder = &decoder, .source = source, .arena = &arena };
        switch (read.provideService(Input, &input).run()) {
            .success => |data| std.debug.print("accepted {d}\n", .{data.integer}),
            .failure => |reason| switch (reason) {
                .issue => std.debug.print("rejected\n", .{}),
                .decode => |err| return err,
            },
            .defect, .interrupted => return error.UnexpectedExit,
        }
    }
}
```

Expect these lines on standard error.

```text
accepted 10
rejected
accepted 42
```

The service supplies an entire request to an ordinary plan. Each input
has its own arena. Consume values and issue paths before that iteration
ends. An absent required service produces a defect. A supplied request
with invalid data takes the typed failure path. Use the direct adapter
above when the request is already available at construction time.

## Share the Effect runtime

An application using only this module can take its Effect types from
`s.effect`. For example, the following check belongs in the sibling
application's `src/main.zig` at file scope.

```zig
comptime {
    if (!@hasDecl(s.effect, "scoped")) @compileError("Update the Effect pin");
}
```

For a separate direct import, copy the entire `.effect` dependency
from [build.zig.zon](build.zig.zon) into the application's manifest.
In the same place as the other executable imports, add these lines.

```zig
const fx = b.dependency("effect", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("effect", fx.module("effect"));
```

Add this second check to `src/main.zig` and run `zig build run`.
Expect the same output as before.

```zig
comptime {
    if (@import("effect") != s.effect) @compileError("Different Effect modules");
}
```

Zig types from different package revisions are distinct even if the
compiler prints identical names. This candidate uses
[effect-zig 4630856](https://github.com/smithersai/effect-zig/commit/4630856e0dfc0ff25b2031f256d5fd6bbe782086).
Match the archive, package hash, target and optimization mode across
all imports. Using an independent checkout through `.path` can create
a second module. Keep the package manager's hash check enabled.

### Upgrade and rollback

From the [previous candidate](https://github.com/smithersai/effect-schema-zig/commit/b6844c0f2bfa5019b2d46fc563da08adc8b7bf12),
save the original dependency entries and the sibling application's
source and output. Update the library, run the unchanged application
and compare its output, then try the two runtime checks above.
The issue path stays `names[1]`. A request's arena still belongs to
the caller, including after a synchronous scope closes.

There is no stored state to migrate. To roll back, restore the previous
library and consumer files together and rerun the starter. Remove the
scratch clone and application when finished.

## Compatibility and limits

- Compare JSON with Unicode scalar strings and finite numeric values
  within the JavaScript safe range. Signed zero compares as zero on
  serialization. Unknown values keep the input's object order in Zig.
  Compare these as JavaScript values after JSON parsing. Supply plain data without prototype-dependent keys.
- The first issue path is the comparison boundary. Full messages,
  collecting all issues, object identity, arbitrary unions,
  schema transforms, services inside schemas and encoding are outside
  this interface.
- Compilation limits depth to 128 and counts up to 100,000 schema nodes
  and literal choices. A recursive definition exceeds the depth limit.
  Decoding defaults to depth 128 and 100,000 schema visits. These budgets
  apply to schema traversal. Bound input bytes separately before parsing.

## Verify or upgrade

Run `zig build test -Doptimize=ReleaseSafe` in the library. For the
optional [comparison suite](tests/parity.mjs) use Node 24.22.2, npm
11.19.1 and public registry access.

```sh
npm ci --prefix tests --ignore-scripts --no-audit --no-fund
zig build parity
```

The suite compares projected values, object key order and first error
paths for [36 schemas](tests/schemas.json), including nine shapes drawn
from Smithers. Each input runs twice in Zig, once directly and once
through a request service. The suite compares both with Effect, checks
its synchronous and service-based decoders agree and rejects missing
or extra responses.

[Changelog](CHANGELOG.md) · [MIT license](LICENSE)
