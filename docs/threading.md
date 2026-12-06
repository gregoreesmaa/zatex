---
layout: page
title: Threading contract
---

# Threading contract (issue #261)

**`layoutFull` / `layoutDiag` (and the C entries built on them) are
reentrant and safe for concurrent layout on multiple threads, each
call with its own buffers. The metrics callbacks must tolerate
concurrent invocation. Nothing else needs external
synchronization — there are no engine locks because there is no
shared mutable state.**

## What is safe concurrently

- Any number of simultaneous `layoutFull` / `layoutDiag` /
  `layoutInner` calls, and simultaneous `zatex_layout_utf8` /
  `zatex_layout_utf8_ex` calls, on any threads — provided every
  call owns its buffers: `runs`, `rules`, `glyphs`, and (natively)
  `Diag`. Two calls sharing one buffer is a host race, not an
  engine bug: outputs borrow the caller's memory.
- `LayoutOptions` and the `macros` preset slice are read-only
  during the call **only when `strict_log == null`**. Reusing the
  same `LayoutOptions` value across threads is safe when
  `strict_log == null`; when `strict_log != null`, the engine
  appends warnings into the caller-owned `StrictLog`, so `StrictLog`
  (and any `LayoutOptions` pointing to it) must be per-call or
  per-thread — never shared across concurrent calls. Mutating
  options or presets mid-call is never safe.
- Calling layout from inside a metrics callback is safe under the
  same rule (separate buffers and separate `StrictLog`, if any) —
  the engine keeps no call-global state to recurse into.

Basis (verified against the sources, not assumed): a search of
`layout.zig`, `parse.zig`, `zatex.zig`, and `cabi.zig` finds no
file-scope mutable state. `ParseCtx` (`zatex.zig` `layoutInner`)
and `LayCtx` — including its fixed box/kid pools — are call-stack
locals; the C bridge's `runs_tmp` / `rules_tmp` overlays are stack
locals too. `err_msg` points at static string literals (immutable).
Zero heap allocations on the layout path means there is no
allocator to serialize on either.

## Per-call stack requirement

Because `ParseCtx`, `LayCtx` (with its fixed box/kid pools), and
the C ABI overlays live on the call stack, each layout call uses
roughly **154 KiB** of stack space as a base (before recursion or
provider callbacks). Hosts spawning worker threads should provision
at least a **256 KiB** stack per thread (critical on platforms
whose secondary-thread default stack is smaller, such as musl or
custom pthread attributes).

## Companion surfaces: `FileProvider` and `zatex-mathml`

- **`FileProvider`** (`packages/zatex/src/fileprovider.zig`):
  immutable after `FileProvider.init(bytes)`. All hook callbacks
  read the borrowed font bytes through `*const FileProvider` and run
  CFF outline walks into a stack-local 512-segment scratch buffer,
  with no shared mutable state. Sharing one `FileProvider` (and its
  `provider()`) across concurrent layout threads is safe as long as
  the backing font bytes outlive it and remain unmodified.
- **`zatex-mathml`** (`zatex_mathml.render` and
  `zatex_mathml_utf8` in `packages/zatex-mathml`): reentrant,
  zero-allocation, takes no `MetricsProvider`, and holds no
  file-scope mutable state. Concurrent calls across threads are safe
  provided every call owns its output buffer `out` (and, for
  `render`, its own `StrictLog` when `options.strict_log != null`).

## What the callbacks must tolerate

The engine may invoke the `MetricsProvider` hooks from any thread,
and from several threads at once. Every hook must therefore be
reentrant: no unsynchronized shared mutable state, no
thread-unsafe caching. The `ctx` pointer is shared across threads
by design — synchronizing whatever it points at is the host's job.
Pure-function providers (lookup tables, file-backed readers over
immutable bytes) satisfy this by construction; run the metrics
conformance check (`zatex_conform_metrics`, issue #194) per thread
once if you need proof a provider behaves under your threading
setup.

## The one exception: legacy `layout()`

The deprecated `layout()` wrapper is **not reentrant and not
thread-safe**. Its glyph slices borrow a shared process-wide
8K-glyph ring, so every `layout()` call from any caller may
overwrite every live `layout()` result (see the `layout`
doc comment in `zatex.zig`). Concurrent `layout()` calls race;
a previous result is valid only until the next `layout()` call
returns, and two live results can never coexist. New hosts pass
their own glyph buffer to `layoutFull` and never touch this path.
(`layoutFull` calls are unaffected by concurrent `layout()` calls
— the ring belongs to the wrapper alone.)

## What needs external synchronization

Only host-owned sharing: shared buffers, a mutable provider `ctx`,
or a host glyph cache filled from layout output. The engine itself
contributes nothing to synchronize — if your threads share nothing
but an immutable provider and per-call buffers, no lock is needed.

