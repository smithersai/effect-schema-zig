# Changelog

## 0.1.0 candidate

- Align the runtime with effect-zig 4630856 and test scoped decoding on success and rejection.

- Expose the pinned `effect` module and compare direct decoding with request-scoped decoding.
- Decode unions of tagged structs and report the first failing path inside a selected member.
- Support safe integers, inclusive bounds, nonempty strings and UTF-16 length checks.
- Compile nonempty structs, records, arrays, nullable values and scalar fields.
- Return owned JSON or the first issue path.
- Support lazy decoding through effect-zig and compare the JSON results with Effect 4.1.1.
