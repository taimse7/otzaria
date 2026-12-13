# External reader development quality gate

The branch's Windows-only validation treats analyzer informational diagnostics as failures. CI run 49164937067 failed before testing because a LinkedHashMap constructor violated prefer_collection_literals (inherited Flutter lint configuration).

Before publishing a change:
1. Inspect the exact dependency API, analysis_options.yaml and inherited lint rules (versions from pubspec.lock). Review collection literals, imports, nullability, futures, and language features.
2. Review all resource ownership, bounds, error and asynchronous lifecycle paths. Avoid unnecessary filesystem probes and changes to the original book files.
3. Verify focused tests exercise changed behavior and boundary cases. Execute the exact analyzer and tests when an authorized Windows toolchain is available; explicitly record unexecuted checks.
4. Review the final diff and existing regression coverage. Do not suppress lint rules or relax acceptance criteria to obtain green CI.

A source review is not an analyzer run or runtime test. Run the smallest independent checks before expensive generation/build steps, in one Windows x64 workflow. Preserve macOS compatibility; do not schedule macOS or Linux CI. Do not move to the next integration milestone until the preceding validation is green.

Local storage lookup is a presence hint only, not a permission or document validity check. Existing catalog metadata remains the sole catalog; no full-library scan, no new catalog, and no private reader implementation in this repository.
