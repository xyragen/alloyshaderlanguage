# Alloy Shader Language

Alloy is a Metal Shading Language compatible shader language that compiles to
Metal Shading Language source. It is written in Zig and is small enough to run
as a command line compiler or be embedded as a library.

## Status

Implemented pipeline:

- Preprocessor: object and function macros, stringizing, token pasting,
  includes, conditional directives and integer expressions.
- Lexer and parser for structs, enums, aliases, globals, functions, attributes,
  textures, samplers, atomics and C style statements and expressions.
- Semantic analysis: type checking, swizzles, overloads, builtin math functions,
  texture methods, constant folding, address spaces and entry point validation.
- Code generator that lowers the checked unit to Metal Shading Language source.

The grammar follows MSL closely. Existing MSL shaders compile after renaming the
file extension, and `#include <metal_stdlib>` and `using namespace metal;` are
added automatically to the output when missing.

## Build and usage

```sh
zig build
./zig-out/bin/alloy shader.asl -o shader.metal
./zig-out/bin/alloy shader.asl            # write MSL to stdout
./zig-out/bin/alloy --check shader.asl    # diagnose only
```

Run the tests with `zig build test`.

## Language notes

- Supported qualifiers: `constant`, `device`, `threadgroup`, `thread`, `const`,
  `constexpr`, `static`, `inline` and `volatile`.
- Entry points use `vertex`, `fragment` and `kernel` prefixes.
- Type spelling follows MSL: `float3`, `half4`, `float3x3`, `texture2d<float>`,
  `vec<T, N>`, `mat<T, C, R>`, `array<T, N>` and `atomic_uint`.
- Attributes include buffer, texture, sampler, attribute, user, stage_in,
  position, color, depth, point_size, flat and the thread builtins.

## Notes

- `as_type<T>(value)` reinterprets bits between equal sized scalar and vector
  types.
- Pointers support indexing, arithmetic, `++`, `--`, `+=`, `-=` and `->`.
- `constant` address space buffers are read only.
- Included files can use `#pragma once` as an include guard.
- Enums can declare an integer underlying type, for example `enum Flags : uint`.
- `sizeof(Type)` works in constant expressions. `static_assert(cond, "message")`
  is checked at compile time at file scope and inside functions.
- Reference parameters bind lvalues. Overloaded calls report ambiguity.
- Local `auto` variables deduce their type from the initializer.
- Macros support stringizing (`#`) and token pasting (`##`).
- Entry point builtin attributes and texture method argument counts are
  checked per shader stage.

## Compiler library API

`src/compiler.zig` exposes `compile(alloc, filename, source, loader, reporter)`.
It returns a newly allocated MSL source buffer or an error. Diagnostics go
through `src/diag.zig` `Reporter` and carry file, line and column numbers from
the source map. `loader` is optional and resolves quoted `#include` files.
