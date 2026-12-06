# Vendored PCRE2

- Upstream: https://github.com/PCRE2Project/pcre2, tag `pcre2-10.49` (commit `6f9d7c1373262c541324a16a358785b33ef116cf`).
- sljit (JIT backend, upstream submodule): https://github.com/zherczeg/sljit at `de0259c7aaf36aa40cba8014f3fad3edde9307f9`.
- Licenses: `LICENCE.md` (PCRE2), `deps/sljit/LICENSE` (sljit).

Changes from upstream:
- Only the 8-bit library sources are kept (no pcre2test, pcre2grep, POSIX wrapper, fuzz/test/demo sources).
- `include/pcre2.h` is upstream `src/pcre2.h.generic`; `src/pcre2_chartables.c` is upstream `pcre2_chartables.c.dist`.
- `src/config.h` is written for this project (8-bit, Unicode, JIT, static).
- sljit native backends other than ARM64 and x86-64 are removed.
- `include/cpcre2.h` + `module.modulemap` and `Package.swift` added so SwiftPM can build it as the `CPCRE2` module.
