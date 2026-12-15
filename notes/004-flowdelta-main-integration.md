# FlowDelta main (0.4 development) GitX integration

Date: 2026-12-15

GitX moves from FlowDelta revision `9bde3f6e` to `main` at [`2f68c666`](https://github.com/hbmartin/FlowDelta/tree/2f68c666871a7311ba0c2f95d95a6888972aac6b) and then to [`91e74e6c`](https://github.com/hbmartin/FlowDelta/tree/91e74e6cb4ecc7872c66a4720932ba81067a2b57), which adds a Thread Sanitizer fix and two rounds of Rust fixes. `9bde3f6e` was 19 commits past 0.3.2, and `2f68c666` is about 850 commits past it. That span includes FlowDelta's M4 work, which is to ship as 0.4.0, and Rust support. No release is tagged yet, so the project still requires a full revision, which `scripts/check_flowdelta_boundary.py` accepts as an exact pin. FlowDelta's own validation of this work is in its [M4 implementation record](https://github.com/hbmartin/FlowDelta/blob/2f68c666871a7311ba0c2f95d95a6888972aac6b/notes/018-m4-implementation.md), its [M4 validation record](https://github.com/hbmartin/FlowDelta/blob/2f68c666871a7311ba0c2f95d95a6888972aac6b/notes/019-m4-validation.md) and its [Rust and Go design record](https://github.com/hbmartin/FlowDelta/blob/2f68c666871a7311ba0c2f95d95a6888972aac6b/notes/020-rust-go-design.md).

## What changed in GitX

- **A FlowDelta fix.** At `2f68c666`, FlowDeltaGit sends a mutable array into four `async let`s. A thread-sanitized build rejects that, so GitX's Thread Sanitizer plan stopped at compile time. [hbmartin/FlowDelta#83](https://github.com/hbmartin/FlowDelta/pull/83) sends immutable copies instead. GitX pinned that branch's head, `61e6a7dc`, until the PR merged. It now pins `main` at `91e74e6c`, which also has the Rust dispatch and Cargo fixes of #82 and their review fixes in #84. Those change only how FlowDelta analyzes Rust.

- **Pins.** `Package.resolved` moves tree-sitter-go from 0.23.4 to 0.25.0 and adds tree-sitter-rust 0.24.2. GitX still links only Core, Analysis, Git, UI and Export.
- **Languages.** The Flow tab now analyzes Rust. The "no files Flow can analyze" message lists FlowDelta's languages, so it names Rust without a GitX change.
- **Saved review choices.** FlowDelta reports two more explicit choices: Collapse Unchanged and the coverage marks. GitX saves them like the others, as `PBHistoryFlowCollapsesUnchanged` and `PBHistoryFlowShowsCoverage`, both off by default. It restores them as host changes when it shows the next report, so restoring them never saves them again.
- **Go packages.** FlowDelta resolves calls between Go packages by each file's import path. GitX's revision provider now gives each Go file the import path that FlowDelta's own provider gives it. It takes the module declared by the nearest `go.mod` at the same revision and adds the file's folder below that `go.mod`. It reads only the `go.mod` files that could own a changed Go file. A `go.mod` larger than the blob limit gives its files no import path. The path logic is `GitXCore.HistoryFlowGoModules`.
- **Not filled.** FlowDelta's own provider also gives snapshots two kinds of context from unchanged files: re-exports between JavaScript and TypeScript modules, and Rust's module tree. Both are `package` API in FlowDelta, so GitX's provider cannot attach them. Without them, a call through an unchanged re-export or an unchanged Rust module resolves less precisely. Filling them would need FlowDelta to make that context public.

## Follow-ups after #199

A review of #198 and #199 found gaps in the Go metadata, and GitX then adopted more of FlowDelta `main`.

- **Go metadata.** A `go.mod` Git lists but cannot read, as in a partial clone whose remote is unavailable, now gives its files no import path; it no longer fails the comparison. The `go.mod` lookups run in batches of at most 128 KiB of arguments, since 500 deeply nested files could pass macOS's 1 MiB limit. `HistoryFlowGoModules.moduleName(in:)` reads the `module` directive with a lexer that follows the Go command's own `modfile` package, checked against `go mod edit -json`. It handles block form, `//` comments with or without a space before them, and escaped quoted paths. FlowDelta's own `goModuleName` still reads by words.
- **Source gutter.** Each file now carries its `git diff -U0`, run with FlowDelta's own options. The gutter marks changed lines outside functions, such as imports, and where lines were deleted. A failed or oversized diff, or one of Git LFS pointers that a stored object stands in for, leaves the gutter to the function deltas.
- **Uncommitted changes.** Selecting the Uncommitted Changes row reviews it in the Flow tab, using FlowDelta's `RevisionIdentity.index` and `.workingTree`. View ▸ Flow Review ▸ Uncommitted Changes chooses what is compared, saved as `PBHistoryFlowUncommittedScope`:
  - All Changes, the default, compares HEAD with the working tree. Untracked files that are not ignored count as added.
  - Staged Changes compares HEAD with the index.
  - Unstaged Changes compares the index with the working tree.

  Working tree files are read as FlowDelta's `WorkingTreeReader` reads them:
  - a symbolic link is read as its target path;
  - any other file that is not a regular file is left out with a warning;
  - the size is checked before and after the read.

  Other cases:
  - Files with unresolved conflicts are left out with a warning.
  - Before the first commit, HEAD is the empty tree.
  - The review reloads after each index refresh. The old review stays on screen until the new one is ready, and stays as it is, walkthrough and all, when nothing changed.
- **Coverage.** View ▸ Flow Review ▸ Load Coverage… reads an LCOV tracefile or a Go cover profile, up to 64 MiB, off the main actor. Coverage is kept for the History window until Clear Coverage.
  - It applies only when the target under review is the working tree, the index or HEAD, the code the tests ran against. Elsewhere Show Coverage stays disabled.
  - LCOV paths are rooted in the working directory; Go profiles in the module that the root `go.mod` declares.
  - `HistoryFlowCoveragePolicy` holds both rules.
  - FlowDelta builds the report and enables its own Coverage toggle once the coverage matches the report on screen.
- **Paths and analysis.** After each report and noise change, GitX gives FlowDelta the report's changed paths, built off the main actor. FlowDelta shows them in its Paths pop-up. Analysis uses `analyzeConcurrently`, which encodes the same report and stops when the selection moves.
- **Menu.** View ▸ Flow Review gains:
  - Collapse Unchanged and Show Coverage;
  - End Walkthrough;
  - Zoom In, Zoom Out, Actual Size and Zoom to Fit;
  - Load Coverage… and Clear Coverage;
  - the Uncommitted Changes submenu;
  - Copy As ▸ Pull Request Comment, rendered by `PullRequestCommentExporter`.

  The menu state comes from `HistoryFlowCommandPolicy` in GitXCore.
- **Still unused.** GitX does not yet offer:
  - interdiff;
  - stack planning;
  - conflict preview;
  - SCIP import;
  - the SARIF and review-comment exports.
- **For FlowDelta.** [hbmartin/FlowDelta#85](https://github.com/hbmartin/FlowDelta/pull/85) records what this work found for FlowDelta to follow up: the Go grammar, coverage staleness and revision stamps, a public unified-diff producer, and the `package`-only snapshot context.

## Validation

Before this note was written:

- Xcode resolved the workspace to FlowDelta `61e6a7dc` (now `91e74e6c`), tree-sitter-go 0.25.0 and tree-sitter-rust 0.24.2.
- FlowDelta's Git, Analysis, Export and UI products compiled with `-sanitize=thread`.
- `scripts/check_flowdelta_boundary.py` passed.
- These passed: the GitXCore tests (260), with a coverage floor added for `HistoryFlowGoModules.swift`; `HistoryFlowReviewTests`; `HistoryFlowRevisionProviderTests`.

The complete verification profile runs on the committed candidate, which includes the UI plan's Flow review workflow.
