# Local reader integration: next slice (draft)

Baseline: 3f6886d4990f5000399c6682927b8cc112fc999c, CI #15. Keep the existing catalog and external opening paths. The selected drive may be internal or external; books/Books in its root is the default, with explicit directory selection as fallback. Resolve numeric catalog IDs by exact filename; never enumerate book files. No new catalog or network lookup.

## Host capability
The optional ExternalLocalPageReader capability reports availability for one catalog identity. The registry only exposes matching registered providers and rejects late results after unregister/re-register. Existing readers are unaffected. Availability must not open a document, authorize a future read, or reveal paths. The private adapter must revalidate grants, selected storage and original source at open, including restored tabs.

## Settings and UX
Reuse the existing host-owned folder picker and PluginUserFolderGrants / PluginRegistryRepository internal storage infrastructure where the permission semantics match. Store one selected directory reference and its selection mode, not a list of books. Do not expose raw paths via settings or JS. Recheck grant, registration and generation after async picker/probe; revoke and disable invalidate outstanding checks. An absent or unavailable directory must not block catalog search. No claim that a recognized folder is an authorized book collection. Stable volume identity and reattachment policy still need platform verification; avoid silently selecting a different volume at a reused drive letter.

OtzarBookDialog currently waits on checks for the original application. New local availability must be independent of that executable or protocol handler. Preserve the existing website/official application/demo actions; only offer the native action for an available authorized registered reader. Do not overload the existing official-app action. Capture the current window coordinator before dismissing the dialog; open ExternalReaderTab via BookOpenCoordinator.openTab. No ToolTab or fake PDF.

## Required tests before integration
- Grant denied/revoked, plugin disabled, safe mode, stale selection, malformed IDs, wrong provider.
- Internal and external storage paths, reconnect, missing book, exact ID lookup, bounded concurrency, no book scan.
- UI results only for the active request, independent of legacy executable availability, no path leakage, action removed on unregister; revalidate on click.
- Correct native tab, focus, history, restored tab authorization, and unchanged official application/website routes.
- Existing shared viewer proof of concept with authorized synthetic images, on-demand metadata and bounded rendering; compare against current native external view before replacement.
- Windows x64 CI only, four source reviews with actual analyzer/test outcomes reported separately. Do not publish the draft or advance to integration before preceding CI succeeds.
