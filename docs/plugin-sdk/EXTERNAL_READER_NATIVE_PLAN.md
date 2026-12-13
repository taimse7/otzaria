# Native external reader: first implementation slice

## Verified integration points at Build 815

- `OpenedTab.fromJson` is the central decoder used by saved tabs and split panes.
- `ReadingScreen._buildPaneContent` dispatches by actual tab type. `ToolTab`
  is the tool surface; a title override does not make it a book reader.
- `TabsBloc` owns adding, closing, cloning and replacing tabs. Recently closed
  tabs are cloned, so a live document must not be copied with tab metadata.
- `PluginBookIdentity.externalOf` and `uidOf` carry catalog identity.
- `OtzarBookDialog` currently dispatches the registered SDK context-menu action.
  The installed demo remains an event-routing demo, not a direct reader.

## This slice

A host-only provider contract and per-view session, an independent
`ExternalReaderTab` decoded by `OpenedTab`, a native reader surface selected
by `ReadingScreen`, and a book icon. No PDF conversion, fake PDF, or ToolTab
wrapper. The test adapter supplies original synthetic page images. The view
renders one requested page, limits the requested raster edge to 2048, and
owns/disposes the returned image. Session close waits for the in-flight render.
Restored tabs hold metadata, not file paths, handles or authorization.

The trusted adapter must authorize each open and resolve the real source itself.
This contract is deliberately not exposed to JavaScript, and no production
provider is registered in this slice. The existing SDK action remains unchanged.
Do not claim installed-plugin integration or native end-to-end acceptance yet.

## Next integration gates

1. Define the installed plugin-to-host adapter handshake and enforce grants,
   ownership, catalog/provider identity and revocation, including restored tabs.
   A persisted request is never authorization. Do not accept arbitrary file paths.
2. Route the dialog action to a real reading tab through the existing
   window-specific book-opening/navigation coordinator; keep the legacy actions.
3. Extend the ReadingScreen routing smoke test to real TabsBloc lifecycle, tab strip, split/clone/restore,
   history and focus semantics. The first screen is a single-page prototype;
   continuous scroll, fit modes, viewport-driven raster size, cancellation and
   bounded shared cache are subsequent work. Do not silently change PDF/text.
4. Validate a permitted native adapter with an original unprotected fixture,
   then integrate the separate authorized reader outside the public repository.
   Windows x64 only for CI until further approval.

## Visual parity slice 1 (prepared after validation #6)

Use the exact `AppTopBarLayout`, `AppTopBar`, `ReaderNavCenter`,
`ResponsiveActionBar`, shared navigation action builders, `PdfZoomBar`,
reader background tokens and PDF tab icon. Extract the editable page-number
presentation into `ReaderPageNumberField`; the PDF controller/notifier remains
in its original adapter. Existing PDF page-field tests are in the focused suite.
The direct reader's original raster session is unchanged. Do not claim full
parity: continuous/spread layouts, page sizing and raster-quality policy,
scrollbars, supported side panels, fit modes, shortcuts, history and paired
screenshots still require work. PDF-only features are not simulated.

## Visual parity slice 2

Introduce original page metrics (no rasterization needed for layout), continuous
indexed scrolling, cover/no-cover spreads using the existing PDF spread helpers,
and per-tab persisted display mode. Only the most recent viewport window may
publish images. Three retained rasters at up to 2048 pixels per edge plus one
in-flight raster is a per-view logical bound (up to 64 MiB RGBA), not a process-wide GPU memory guarantee.
Hidden tabs defer opening and release viewport rasters. The continuous view uses
page-fit slots with a minimum half-viewport height, separate horizontal panning,
and native scrollbars. Prefix metrics and binary search locate the visible range;
only those page widgets are built inside the exact scroll extent. Exact PDF scroll
physics, width fit, adaptive high-resolution raster tiles, hidden-tab/global
budgets and full screenshot parity remain work. No production adapter is
registered; the test source supplies only original synthetic page metrics/images.

## Visual parity slice 3: fit and raster quality

Shared original fit toolbar action; explicit width/page fit persisted per tab.
Continuous layout fits each page's width without changing proportions. A spread
uses common scale and a taller pannable canvas when width fit exceeds the view.
Raster demand follows logical page dimensions, zoom and display pixel ratio,
quantized to 512/1024/1536/2048. Reuse higher buckets and retain lower images
while upgrading; at most three retained and one in-flight image. This is
bounded adaptive whole-page rasterization, not unlimited zoom or tiled rendering.
Exact PDF gesture/scroll physics and screenshots still require verification.
