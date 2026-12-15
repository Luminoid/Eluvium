# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.0] - 2026-12-15

### Added

- **Pasted links and offline previews.** `ELVPastedInput` recognizes links in shared text, Markdown and supported app URLs. `preview` returns a record immediately and identifies pending work. A user-supplied label takes precedence over the source’s suggested names.
- **Progressive results.** `ELVPipeline` and `ELVIngestSession` can report an expanded link through `expanded` and intermediate records through `onUpdate`. The example app shows these details while fetching. Check `needsRetry` for incomplete runs or use `.completeOnly` to keep them out of the session cache.
- **Place names and photos.** Apple Maps and Google Maps records can include a localized name, a distinct `originalPlaceName`, a separate address and a place photo. `ELVPlaceNames.distinct(_:from:)` helps avoid duplicate names after editing.
- **Travel sources.** The starter pack recognizes map directions, native Maps links, Booking and Expedia share links, Flighty app links, restaurant reservations, Tabelog listings and Dianping shares. Trail records can include a street address and locality. Lodging records can include stay dates.
- **Host controls.** Apps can supply an `ELVGeocoding` service for address-based place lookups, cap request time with `ELVHTTPFetcher(timeoutCap:)` and release idle web views with `ELVWebViewRenderer(idleTeardownSeconds:)`.
- **Pack schema 1.5.** Pack authors can match URL schemes, read pasted text and rendered regions, rank labels, hint at redirect destinations and control retries by field quality or HTTP status. Examples can flag unexpected fields and check optional text values.

### Changed

- Requests use the app’s preferred language. Place lookups can use the street address to distinguish nearby matches.
- Sources with optional fetch steps remain available when the host lacks those capabilities. Generic fallback sources can use an injected renderer when the initial request yields insufficient data.
- Reddit community URLs now resolve offline as `link` records. They retain the community identity and URL and no longer include feed posts.
- Release builds omit private details from log messages and handler callbacks at every log level.
- `eluvium curate` generates Swift files that opt out of SwiftLint and SwiftFormat.
- **Migration.** Exhaustive switches over `ELVSelector` need a `.paste` case. Rebuild curated packs to use the new source definitions.

### Fixed

- Conditional requests preserve ETags and HTTP 304 responses when callers omit the fetch budget.
- A MapKit search with no matches returns an empty result without marking the run as failed.
- Place records no longer repeat address components or use a generic Google Maps page title as the place name. Blocked pages no longer supply challenge text as a record title.
- AllTrails recognizes ratings on trail pages listed as businesses, and lens titles omit the site suffix.

## [0.1.0] - 2026-10-12

Initial release.

### Added

- **Pipeline.** `ELVPipeline` turns a URL into a typed `ELVRecord`: recognize (host, brand, and path rules; file rules for archives), fetch (`http`, `json`, `feed`, `dom`, `none`, `archive`, and `composite` plans that escalate step by step), extract, assemble. Every run returns an `ELVPipelineRun`: the result plus an `ELVRunTrace` (each step's host, status, bytes, truncation, settle state, duration, and outcome, the fields that missed with the candidates tried, and native-op failures). A recognized source that fetched and extracted nothing fails as `formatDrift` instead of returning an empty record. `ELVIngestSession` adds a bounded result cache; `runSeed(sourceId:)` runs a pack-authored seed.
- **Transport.** `ELVHTTPFetcher`: HTTPS only, one egress policy (`ELVEgressPolicy`) on the request, every redirect hop (`ELVRedirectGuard`, public for hosts fetching page-derived URLs), and the landing; a streaming byte cap and a wall-clock deadline; typed `ELVFetchFailure`s. A 2xx that is really a refusal (flagged by the server's challenge header) reads as `blocked`, so a source's fallback steps run.
- **Pack format** (schema 1, minor 4). Signed JSON packs (`ELVPackEnvelope`, Ed25519, `ELVPackVerifier` with binary-pinned keys); `ELVPackLoader` accepts compiled-in bytes or verified bytes only. The grammar: match rules, `canonicalize`, named `fragments` and `triggers`, fetch plans with URL templates (`{param.x}`, `{host}`, `{query.x}`, `{native:op(param.x)}`) and step-scoped fields and collections, selectors (`meta`, `jsonld`, `json`, `css`, `textRegex` and `regexRows` each with an optional `after` anchor, `urlParam`, `urlQuery`, `urlRegex`, `column`, `field`, `native`), pipes, coercions (text, numbers, ISO 4217 money in minor units, dates, durations, URLs, phones, geo from pairs, strings, or coordinate objects, image/video/audio media refs, ratings on a declared scale, tags), collections, identities, pack-level `strongNamespaces`, and per-source examples (`nonEmpty`, `nonEmptyCollections`). Unknown keys and values degrade with a diagnostic instead of failing; a pack declaring a newer minor still loads. Pack regexes read at most 256 K characters and run under a two-second budget, so a backtracking pattern over a hostile page is a miss, not a hang. The validator reports dead candidates, uncompilable patterns, dangling references, redundant `requires`, and off-vocabulary kinds.
- **Records and identity.** `ELVRecord` / `ELVValue` with merge policies (`fillEmptyOnly`, `preferIncoming`), values a newer binary wrote are preserved through a round trip. `ELVEntityIndex` links records that share a value in a strong namespace (built-in set plus a pack's `strongNamespaces`, append-only), surfaces heuristic suggestions (`entity.placeMatch`) for confirmation, and records vetoes.
- **Feeds and reading.** RSS, Atom, and JSON Feed with Podcasting 2.0 fields (transcripts, chapters, funding, `podcast:guid`), feed autodiscovery, OPML import, and a reader pass (`article.bodyFromPage@1`) for full-text extraction.
- **Archive import.** `ELVArchiveImporter` and `ELVFileRecognizer` over CSV, JSON and `jsJson` (with an optional `list.items` path), OPML, and the 微信读书 notes export (`wereadNotes`, `ELVWeReadNotesReader`), with byte, probe, and item ceilings (`ELVArchiveLimits`).
- **Enumeration.** `ELVEnumerator` walks list sources (next-URL, cursor-token, and offset cursors), resumable from persisted state; a walk that reaches its page cap completes with a note saying so.
- **DOM rendering.** `ELVWebViewRenderer` (EluviumDOM): headless WebKit with settle signals, canonical-URL capture, and the egress policy on every navigation; a page's hand-off to an app URL scheme is cancelled without failing the render.
- **Places.** EluviumPlaces registers the MapKit lookup and anchor-ladder ops.
- **UI.** EluviumUI's `ELVRecordCardView` renders any record (localized, one VoiceOver element per field, key beside value in regular width).
- **Remote packs.** `ELVRemotePackService` downloads, verifies, and loads a signed pack over a conditional GET; `ELVRemotePackStore` persists it and re-verifies on load; `ELVLoadedPack.merging` layers it over the built-in pack (overlay wins per source id, unless it is older). A replayed or stale pack older than the last one accepted is refused.
- **Catalog.** `EluviumCatalog` ships the starter pack (`ELVStarterPack`, `2026.10.12-starter.1`) across travel (maps, trails, flights, lodging, tours, reviews, car rental), media (X, IMDb, Spotify, Apple Music and Podcasts, 小宇宙, YouTube, Douban, Goodreads, IGDB, IGN, Threads, Fragrantica, Reddit, Mastodon, Xiaohongshu, 微信读书), reference (PokéAPI, ThemeParks.wiki, Wikipedia, Six Flags attractions), nature (iNaturalist, Merlin Bird ID, All About Birds, and the iNaturalist and eBird export files), commerce (camera lenses), seeded lists, and the generic feed and OpenGraph floors; `ELVOptInPacks.commerce` holds the retailer sources whose terms restrict automated access (see LEGAL.md). `ELVCatalogFamilies` and `ELVPackSubset` slice it.
- **CLI.** `eluvium curate --ids/--families` emits a compiled-in subset with its exact fragment and trigger closure; `eluvium keygen` (keys under `~/.config/eluvium/keys` at mode 0600, never inside a git work tree) and `eluvium sign` (loads and checks the pack before signing it) produce signed remote packs.
- **Logging.** `ELVLog` writes to the unified log under `dev.luminoid.eluvium` at six levels, rendered from the run trace; hosts, ids, codes, and counts are public, URLs and values private. `ELVLog.minimumLevel` and `ELVLog.handler` are the host controls.
- **Example app.** `Examples/EluviumExample` (iPhone, iPad, and Mac Catalyst) dogfoods the package: paste a link, browse sources and their example corpus, walk catalogs, import archive files (picked or dropped; the demo formats plus the catalog's iNaturalist, eBird, and 微信读书 exports), and review the identity graph.

[Unreleased]: https://github.com/Luminoid/Eluvium/compare/0.2.0...HEAD
[0.2.0]: https://github.com/Luminoid/Eluvium/compare/0.1.0...0.2.0
[0.1.0]: https://github.com/Luminoid/Eluvium/releases/tag/0.1.0
