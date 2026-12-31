# Alloy Shader Language

Alloy is a Metal Shading Language (MSL) compatible shader language for Linux.
It compiles MSL style source to Vulkan GLSL 450 by default, ready for Vulkan
and OpenGL on Linux. It can also emit Metal Shading Language source for Apple
platforms. It is written in Zig and is small enough to run as a command line
compiler or be embedded as a library.

## Status

Implemented pipeline:

- Preprocessor: object and function macros, stringizing, token pasting,
  includes, conditional directives and integer expressions.
- Lexer and parser for structs, enums, aliases, globals, functions, attributes,
  textures, samplers, atomics and C style statements and expressions.
- Semantic analysis: type checking, swizzles, overloads, builtin math functions,
  texture methods, constant folding, address spaces and entry point validation.
- GLSL backend that lowers the checked unit to Vulkan GLSL 450 for Linux.
- MSL backend that lowers the checked unit to Metal Shading Language source.

The grammar follows MSL closely. Existing MSL shaders compile after renaming the
file extension. Metal stdlib includes and `using namespace metal;` are
recognized and removed for GLSL output.

## Build and usage

```sh
zig build
./zig-out/bin/alloy shader.asl -o shader.frag          # write Vulkan GLSL to stdout file
./zig-out/bin/alloy shader.asl --entry vertexMain -o shader.vert
./zig-out/bin/alloy shader.asl --local-size 8,8,1 -o shader.comp
./zig-out/bin/alloy shader.asl --target msl -o shader.metal
./zig-out/bin/alloy --check shader.asl                 # diagnose only

# Build a SPIR-V binary for Vulkan with glslc or glslangValidator
glslc -fshader-stage=frag shader.frag -o shader.spv
glslangValidator -V -S frag shader.frag -o shader.spv
```

Run the tests with `zig build test`.

## Linux GLSL target

- Output starts with `#version 450` and targets Vulkan GLSL. It also works with
desktop OpenGL 4.5 after removing the `set` layout qualifiers.
- One file can contain several entry points. Select one with `--entry <name>`;
  if the file has only one entry point it is selected automatically.
- Compute kernels default to `local_size_x = 64`. Change it with
  `--local-size x[,y,z]` or `[[max_total_threads_per_threadgroup(n)]]`.
- Resource bindings use three descriptor sets:
  - set 0: buffers, binding = `[[buffer(n)]]`
  - set 1: textures and images, binding = `[[texture(n)]]`
  - set 2: samplers, binding = `[[sampler(n)]]`
- `constexpr sampler` declarations become external `uniform sampler` objects in
  set 2. Their state (filter, address mode) must come from the Vulkan sampler
  object. Bindings start after the highest explicit `[[sampler(n)]]` index.
- Vertex attributes and inter stage variables use `location = n` from
  `[[attribute(n)]]` and from field order for plain stage_in fields.
- Subgroup builtins use the `GL_KHR_shader_subgroup_*` extensions and need
  Vulkan 1.1 or newer (SPIR-V 1.3). Validate with
  `glslangValidator --target-env vulkan1.1 -V ...`.
- `half` values map to `float` because GLSL 450 has no half scalar type.
- Helper functions must not take pointer parameters. Entry point buffer
  pointers are lowered to SSBO members instead. Pointer locals, pointer
  arithmetic and static local variables are reported as GLSL target errors.
- Buffer blocks use `std430` for storage and `std140` for uniform references.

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

`src/compiler.zig` exposes `compileWithOptions(alloc, filename, source, loader, reporter, options)`.
Options select the target (`glsl` by default or `msl`), the entry point name and
the compute local size. `compile(alloc, filename, source, loader, reporter)` is
kept for MSL output and calls `compileWithOptions` with target `msl`.
The functions return a newly allocated source buffer or an error. Diagnostics go
through `src/diag.zig` `Reporter` and carry file, line and column numbers from
the source map. `loader` is optional and resolves quoted `#include` files.
