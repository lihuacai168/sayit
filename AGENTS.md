# SayIt

## Local Build, Signing, and TCC Permissions

To keep macOS TCC grants (Microphone, Accessibility, Input Monitoring) valid across rebuilds after a single authorization:

1. Build and launch local changes via `./scripts/build-app.sh --install`.
2. Keep these three invariants stable across local builds:
   - **Install path**: `/Applications/SayIt.app` (updated in-place via `rsync` rather than launching from `dist/SayIt.app`).
   - **Bundle identifier**: `io.github.lihuacai168.sayit` in `Resources/Info.plist`.
   - **Code-signing identity**: trusted local certificate (`SayIt Dev` or `SayType Dev`, auto-selected by `scripts/build-app.sh`; binds TCC to `identifier + certificate root` instead of per-build binary CDHash).
3. Run `swift test --filter SayItCoreTests` before installing.

## Domain & Architecture References

- **Terminology**: Read `GLOSSARY.md` when naming types, events, UI copy, or changing the dictation/refinement flow.
- **Architectural trade-offs**: Read `docs/adr/` before changing inference backends, packaging, or cross-cutting constraints.
