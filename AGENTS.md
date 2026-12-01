# Project Agent Rules: Kamen Rider Memory of Heroes (Android ARM64)

Always apply both skills below in this repository:

1. **Ponytail (`ponytail`, default level: `full`)**
   - Make the smallest complete change that fully solves the task.
   - Reuse existing helpers, stdlib, and codebase patterns before adding anything new.
   - Never cut validation, error handling that prevents data loss, or real-hardware calibration.
   - Keep replies concise and end with 1-2 lines stating what was skipped or any risk to watch.

2. **Graphify (`graphify`)**
   - When `graphify-out/graph.json` exists, query it first (`graphify query`, `graphify explain`, `graphify path`, or `graphify-out/GRAPH_REPORT.md`) before broad file exploration on architecture or cross-file questions.
   - Refresh the code graph after structural changes (`graphify update` or re-run AST extraction).

3. **Repo Invariants**
   - Keep `port.json` base version `1.0.0` (pre-releases use git tags `v1.0.0-alpha.X`).
   - Use LF (`\n`) line endings on shell/YAML scripts and avoid em/en dashes in code, UI strings, and docs.
