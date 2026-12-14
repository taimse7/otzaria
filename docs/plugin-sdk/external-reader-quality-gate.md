# External reader development quality gate

The branch's Windows-only validation treats analyzer informational diagnostics as failures. CI run 49164937067 failed before testing because a LinkedHashMap constructor violated prefer_collection_literals (inherited Flutter lint configuration).

Before publishing a change:
1. Inspect the exact dependency API, analysis_options.yaml and inherited lint rules (versions from pubspec.lock). Review collection literals, imports, nullability, futures, and language features.
2. Review all resource ownership, bounds, error and asynchronous lifecycle paths. Avoid unnecessary filesystem probes and changes to the original book files.
3. Verify focused tests exercise changed behavior and boundary cases. Execute the exact analyzer and tests when an authorized Windows toolchain is available; explicitly record unexecuted checks.
4. Review the final diff and existing regression coverage. Do not suppress lint rules or relax acceptance criteria to obtain green CI.

A source review is not an analyzer run or runtime test. Run the smallest independent checks before expensive generation/build steps, in one Windows x64 workflow. Preserve macOS compatibility; do not schedule macOS or Linux CI. Do not move to the next integration milestone until the preceding validation is green.

Local storage lookup is a presence hint only, not a permission or document validity check. Existing catalog metadata remains the sole catalog; no full-library scan, no new catalog, and no private reader implementation in this repository.

## Mandatory pre-push lint review (CI #17 follow-up)

CI run 49176276046 failed on curly_braces_in_flow_control_structures in external_storage_preferences.dart, after the independent locator tests had already run. The issue was a multiline if condition with an unbraced return. The previous gate was too generic; a source review alone did not catch it.

- Review every changed Dart file, including new test files, against the pinned inherited Flutter lint configuration. Use braces for all newly written statement-level control-flow bodies (including one-line guards); do not confuse collection if/for elements with statements. Prefer collection literals when the concrete collection type is not required. Review imports, asynchronous BuildContext use, nullability and unused declarations explicitly.
- If the pinned Flutter SDK is available before push, run the exact targeted analyzer on the final changed files and inspect any formatter/fix suggestions without blindly applying them to unrelated code. Record the command and outcome. If unavailable, explicitly record that analysis remains unverified; do not describe manual review or string assertions as a passed analyzer.
- Review the final candidate diff after the last modification, not an earlier draft. Verify all changed source/test files are covered by the workflow's analyzer and test steps. Check the two previously failed lint rules directly, not just the existence of analysis_options.yaml.
- In Windows CI, finish all analysis before any runtime tests or expensive native build. Keep the early independent locator analyzer and the full analyzer after generated prerequisites; run locator tests only once both analyses have succeeded. Keep all test coverage, fatal lint policy and Windows x64-only execution unchanged.

References: https://dart.dev/tools/linter-rules/curly_braces_in_flow_control_structures and https://dart.dev/tools/linter-rules/prefer_collection_literals.

CI #19 (49387161121) follow-up: `prefer_initializing_formals` flagged six redundant assignments in SelectedLocalBookReader's constructor. Review constructors and initializer lists explicitly, including private fields behind a public named-parameter API. Prefer initializing formals, or a named factory forwarding to a private positional initializing constructor where necessary to preserve the public API. Do not alter lint severity. Check each previously observed diagnostic against the final candidate; record the actual analyzer outcome separately from source review.

CI #21 (49394454997) passed analysis but failed the actual Windows mount restore at local_volume_binding_test.dart:145. Identification and capture succeeded. The normalized persisted GUID contains VOLUME; the native API expects Volume (see Microsoft volume path documentation and Windows SDK mountmgr.h MOUNTMGR_IS_VOLUME_NAME). Restore native spelling before lookup; retain normalized identity comparisons, serial verification and strict rejection of ambiguous volumes. This is the leading source-supported diagnosis, not a verified runtime fix until CI passes. Assert native mount lookup separately and run the unchanged volume test file after analysis, before the broad regression suite. No test is skipped or weakened.
