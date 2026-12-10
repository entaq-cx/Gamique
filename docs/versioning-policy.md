# Versioning & Zig Pre-1.0 Policy

## 1. The Zig `1.0.0` Gate

Gamique is written in **Zig**, a systems language that is still actively evolving toward `1.0.0`. Recent Zig releases illustrate why committing to premature engine API stability would be dishonest:

- **Zig `0.16.0`** introduced explicit `std.Io` interfaces and non-global process initialization (`std.process.Init`).
- **Zig `0.17.0`** removed `@cImport`, renamed standard library namespaces (e.g., `std.builtin` → `std.lang`), and split the build system into configurer and maker processes.

Accordingly, **Gamique enforces a strict policy**:

> **Gamique will NOT tag `1.0.0` until Zig `1.0.0` is officially released and stabilized.**

---

## 2. Pre-1.0 Version Format

While Zig is `< 1.0.0`, Gamique uses `0.<milestone>.<patch>` (plus `-dev` on active development branches):

- **`0.X.0`** — Milestone release (may introduce breaking API improvements and/or bump `.minimum_zig_version`).
- **`0.X.Y`** — Bug fixes, performance improvements, and compatibility patches within the same milestone and Zig minor version.

### Zig Compatibility Matrix

| Gamique Version | Minimum Zig Version | Minimum SDL3 Version | Notes |
| :--- | :--- | :--- | :--- |
| `0.1.0-dev` | `0.17.1` | `3.4.0` (`3.4.22` tested) | Initial modular foundation, `std.Io`, zero `@cImport` |

---

## 3. How Modularity Protects Gamique Across Zig Upgrades

Modularity is not just an ergonomic feature—it is our primary defense against language churn:

1. **Single Compatibility Quarantine (`modules/core/src/compat.zig`)**:
   - All Zig standard library APIs prone to churn (`std.Io`, monotonic timers, stream writers, compiler/target metadata, `std.process.Init`) are wrapped once in `gamique_core.compat`.
   - Higher engine modules and game code avoid calling unstable `std` interfaces directly.
2. **Hand-Curated C-ABI Boundaries (`modules/sdl3/src/c_api.zig`)**:
   - External C libraries expose stable C ABIs. By declaring concise, explicit `extern "c"` bindings instead of depending on `@cImport` or lagging third-party Zig wrappers, Gamique compiles cleanly the day a new Zig version releases.
3. **Bottom-Up DAG Upgrades**:
   - When migrating to a new Zig minor release (e.g., `0.17` → `0.18`), each module in the DAG is upgraded and verified in isolation:
     `core` → `math` → `ecs` → `sdl3` → `platform` → `rhi` → `render_graph` → `render2d` / `render3d` → `app`.
   - Every breaking migration is documented with concise before/after diffs in release notes.

---

## 4. Path to `1.0.0`

Once Zig `1.0.0` ships:

1. Gamique updates `compat.zig` and `build.zig` to Zig `1.0.0`.
2. Public APIs across all Tier-1 modules undergo a formal stabilization freeze and audit.
3. Gamique `1.0.0` is tagged with strict SemVer (`MAJOR.MINOR.PATCH`) guarantees going forward.
