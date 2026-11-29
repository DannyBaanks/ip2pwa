# ip2pwa — agent contract

Nested contract for this repository. It inherits `/home/danny/Development/ISyCo/AGENTS.md`
only where it does not contradict what follows.

## 1. What this repo is

Experimental runtime-compatibility research: take a compiled iOS artifact and
move its behaviour to WebAssembly, reusing the artifact as the execution source.

## 2. Non-negotiable rules

1. **No fabricated results.** Every number in a doc or a README comes from a
   command that was run. If it was not demonstrated, label `NOT_DEMONSTRATED`.
2. **Unsupported instructions fail loudly.** Never lower an unknown ARM64 word
   to a NOP, never substitute a plausible constant. `error.Unsupported` plus the
   offending address and raw word.
3. **No DRM work.** `cryptid != 0` → `ENCRYPTED_UNSUPPORTED`. No decryption, no
   jailbreak support, no device modification.
4. **A visual lookalike is not evidence.** JavaScript may host, may not
   reimplement the logic being claimed.
5. **Evidence labels:** `DEMONSTRATED`, `INFERRED`, `NOT_DEMONSTRATED`,
   `DIVERGENT`, `UNSUPPORTED`. No global compatibility percentages.
6. **WINS is read-only from here.** Do not modify `~/Development/ISyCo Git/WINS`
   branches. Vendoring is one-way and byte-identical.

## 3. Build

```bash
zig build                 # zig 0.16.0
./tools/gate.sh           # differential gate (exit non-zero on divergence)
./tools/make_pwa.sh       # dist/
```

Linking an `arm64-apple-ios` executable needs xtool's patched linker:

```
~/.swiftpm/swift-sdks/darwin.artifactbundle/toolset/bin/ld64.lld
```

The generic `lld` shipped with swiftly **refuses** `-platform_version ios`.

## 4. Zig 0.16 traps (measured here, not guessed)

- `std.fs.cwd()` does not exist. Use `std.Io.Dir.cwd()` and pass `io`.
- `main` takes `std.process.Init` (`.io`, `.gpa`, `.arena`, `.minimal.args`).
- File read: `dir.readFileAlloc(io, path, gpa, .limited(n))`.
- File write: `dir.writeFile(io, .{ .sub_path = p, .data = d })`.
- Stdout: `std.Io.File.stdout().writeStreamingAll(io, bytes)`.
- `std.mem.trimRight` is gone; it is `trimEnd`.
- An array of `i64` literals concatenated with a `u64` field must be typed
  explicitly (`const x: u64 = if (...) ... else ...`).
- Non-exhaustive enums cannot be built with `Enum{ .field = v }`; use
  `@enumFromInt` in a helper.

## 5. Evidence discipline

`evidence/` is generated, not authored. If a run produced it, the run and its
hashes belong beside it. Negatives are kept: a `DIVERGENT` row stays in the
record after the fix, annotated.

## 6. Definition of done for a phase

A phase is done when a command reproduces its claim, the claim carries a label,
and the failure mode of the phase is visible (what it rejects and why).
