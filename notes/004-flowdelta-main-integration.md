# FlowDelta main (0.4 development) GitX integration

Date: 2026-12-15

GitX moves from FlowDelta revision `9bde3f6e` to `main` at [`2f68c666`](https://github.com/hbmartin/FlowDelta/tree/2f68c666871a7311ba0c2f95d95a6888972aac6b) plus one fix, pinned as [`61e6a7dc`](https://github.com/hbmartin/FlowDelta/tree/61e6a7dc1e82921a9b4a8ed5b9ad4960f55202bf). `9bde3f6e` was 19 commits past 0.3.2, and `2f68c666` is about 850 commits past it. That span includes FlowDelta's M4 work, which is to ship as 0.4.0, and Rust support. No release is tagged yet, so the project still requires a full revision, which `scripts/check_flowdelta_boundary.py` accepts as an exact pin. FlowDelta's own validation of this work is in its [M4 implementation record](https://github.com/hbmartin/FlowDelta/blob/2f68c666871a7311ba0c2f95d95a6888972aac6b/notes/018-m4-implementation.md), its [M4 validation record](https://github.com/hbmartin/FlowDelta/blob/2f68c666871a7311ba0c2f95d95a6888972aac6b/notes/019-m4-validation.md) and its [Rust and Go design record](https://github.com/hbmartin/FlowDelta/blob/2f68c666871a7311ba0c2f95d95a6888972aac6b/notes/020-rust-go-design.md).

## What changed in GitX

- **A FlowDelta fix.** At `2f68c666`, FlowDeltaGit sends a mutable array into four `async let`s. A thread-sanitized build rejects that, so GitX's Thread Sanitizer plan stopped at compile time. [hbmartin/FlowDelta#83](https://github.com/hbmartin/FlowDelta/pull/83) sends immutable copies instead, and GitX pins that branch's head until the PR merges.

- **Pins.** `Package.resolved` moves tree-sitter-go from 0.23.4 to 0.25.0 and adds tree-sitter-rust 0.24.2. GitX still links only Core, Analysis, Git, UI and Export.
- **Languages.** The Flow tab now analyzes Rust. The "no files Flow can analyze" message lists FlowDelta's languages, so it names Rust without a GitX change.
- **Saved review choices.** FlowDelta reports two more explicit choices: Collapse Unchanged and the coverage marks. GitX saves them like the others, as `PBHistoryFlowCollapsesUnchanged` and `PBHistoryFlowShowsCoverage`, both off by default. It restores them as host changes when it shows the next report, so restoring them never saves them again.
- **Go packages.** FlowDelta resolves calls between Go packages by each file's import path. GitX's revision provider now gives each Go file the import path that FlowDelta's own provider gives it. It takes the module declared by the nearest `go.mod` at the same revision and adds the file's folder below that `go.mod`. It reads only the `go.mod` files that could own a changed Go file. A `go.mod` larger than the blob limit gives its files no import path. The path logic is `GitXCore.HistoryFlowGoModules`.
- **Not filled.** FlowDelta's own provider also gives snapshots two kinds of context from unchanged files: re-exports between JavaScript and TypeScript modules, and Rust's module tree. Both are `package` API in FlowDelta, so GitX's provider cannot attach them. Without them, a call through an unchanged re-export or an unchanged Rust module resolves less precisely. Filling them would need FlowDelta to make that context public.

## Validation

Before this note was written:

- Xcode resolved the workspace to FlowDelta `61e6a7dc`, tree-sitter-go 0.25.0 and tree-sitter-rust 0.24.2.
- FlowDelta's Git, Analysis, Export and UI products compiled with `-sanitize=thread`.
- `scripts/check_flowdelta_boundary.py` passed.
- These passed: the GitXCore tests (260), with a coverage floor added for `HistoryFlowGoModules.swift`; `HistoryFlowReviewTests`; `HistoryFlowRevisionProviderTests`.

The complete verification profile runs on the committed candidate, which includes the UI plan's Flow review workflow.
