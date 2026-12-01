# PhotoQR — Project scope and glossary

## 1. Purpose
Build a native macOS application for photographers that batch-exports photographs with an anonymous, persistent QR identifier in the bottom-left corner. Given a shared photograph or screenshot containing that QR code, the application resolves the identifier and retrieves the original photograph. Version 1 works entirely offline with local files; Lightroom Cloud integration is deferred to version 2.

## 2. User workflow
### Encode
1. Select or drag a source folder into the app; optionally include subfolders.
2. Select a separate output folder and configure QR size, margin and JPEG quality.
3. Scan supported files, hash their original bytes, and register or reuse their persistent identifiers.
4. Render correctly oriented exported copies with a QR code in the bottom-left corner.
5. Show progress, throughput, successes, skipped files and per-file errors; allow cancellation.
6. Leave originals untouched. Preserve relative directory structure and prevent accidental overwrites.

### Retrieve
1. Drop one or more QR-bearing images into the app.
2. Decode and validate PhotoQR identifiers using Apple Vision.
3. Resolve each identifier through the local registry and storage provider.
4. Preview the original, reveal it in Finder or copy the original bytes to a selected destination.
5. Report unreadable QR codes, unknown IDs, missing files and unavailable drives separately.

### Library and maintenance
Browse indexed photos, search by ID or filename, reindex moved folders, support external disks, and back up/restore the registry. Reindexing must reuse existing IDs when exact file hashes match. Never silently replace an original with a different file at the same path.

## 3. Scope boundaries
**V1:** local folders and external drives; JPEG, PNG, HEIC and TIFF input where ImageIO supports decoding; JPEG output; native macOS UI; batch encoding/retrieval; SQLite registry; offline operation.

**Deferred:** Lightroom Cloud authentication, catalog browsing, cloud asset linking and retrieval; Lightroom Classic plugins; RAW rendering (original RAW retrieval can be supported once registered); remote servers, public download links, mobile apps and perceptual matching of photos without QR codes.

## 4. Identity and privacy contract
- Generate a random UUID v4 for each distinct original file, using SHA-256 of the original bytes for exact duplicate detection. Persist the UUID before publishing any encoded copy.
- Proposed versioned payload: `PQR1:<32 lowercase hexadecimal UUID characters>` (hyphens omitted). The QR contains no path, filename, account identifier, cloud URL or hash.
- Repeated exports and exact byte-identical copies reuse the same UUID. Renaming/moving a file does not change its hash. Edited or re-encoded originals have different hashes unless explicitly linked by the user in a future workflow.
- UUID is a lookup key, not an authentication credential. There is no public lookup service in V1.
- Store paths and hashes locally; never embed them in output metadata. Strip metadata by default for privacy (including GPS); optional safe metadata preservation may be added. Visible image content itself can still reveal private information.
- Registry backups are essential: random UUID mappings cannot be reconstructed from original files alone if the registry is lost. Treat backups as private data.

## 5. Architecture
Use Swift, SwiftUI, Core Image (QR generation), Vision (QR decoding), ImageIO/Core Graphics (image processing), CryptoKit (streaming SHA-256), SQLite and Swift Concurrency. Prefer Apple frameworks and minimal dependencies. Proposed minimum macOS version: 14, subject to confirmation.

Separate UI from a reusable core and storage abstraction. Suggested layout:

```text
PhotoQR/
  App/Views/
  App/ViewModels/
  Core/Identity/
  Core/QR/
  Core/ImageProcessing/
  Core/Batch/
  Storage/Registry/
  Storage/Providers/
  Tests/
  docs/
  README.md
```

The storage provider interface should support resolving a reference, checking availability, obtaining original bytes or a local URL, and copying/exporting an original. LocalStorageProvider is the only V1 implementation. A future LightroomCloudProvider must not require changes to existing QR payloads. Use asynchronous interfaces where remote access may later be required.

### Registry model (proposed)
- `images`: UUID primary key, SHA-256 unique, byte size, creation timestamp.
- `locations`: location ID, image UUID foreign key, provider type, provider-specific reference, last verified timestamp; multiple locations per image.
- `exports`: image UUID, export path (local only), settings, timestamp; optional history.
- Schema version and migrations; transactional writes; uniqueness constraints; foreign keys enabled. Keep database in Application Support, not in the Git repository. Use SQLite backup API or a consistent database snapshot for backup.
- For local locations, store file URL/path and optionally security-scoped bookmark data if sandboxed. Handle stale bookmarks and permission failures. Verify original identity before retrieval when a location may have changed.

## 6. QR and export defaults
| Setting | Proposed default |
|---|---|
| Position | Bottom left, after EXIF orientation normalization |
| QR size | 8% of displayed image width, adjustable |
| Edge margin | 1% of width, adjustable |
| Error correction | H (high) |
| Quiet zone | At least four modules, opaque white |
| Rendering | Integer module scaling, crisp edges, no interpolation |
| JPEG quality | 95% |
| Output resolution | Original displayed dimensions |
| Metadata | Strip by default |
| Recursive scanning | Enabled |
| Originals | Never modify |

Ensure the QR fits both image dimensions; warn or fail if a usable module size cannot be achieved. Validate the generated export by decoding it before marking success. Write to temporary files and publish atomically without overwriting originals or unrelated outputs. Reject overlapping source/output folders or explicitly exclude output trees. Avoid following symlinks by default. Keep processing memory-bounded and concurrency configurable; do not load an entire event into memory.

## 7. UI
Native SwiftUI sidebar with Encode, Retrieve, Library and Settings. Support system light/dark mode, folder/file pickers and drag-and-drop. Encode shows input/output paths, settings, preview and batch progress. Retrieve shows results and original availability, with Reveal in Finder and Export Original actions. Library shows thumbnails and registered locations; Settings exposes defaults and registry backup/restore. Long-running operations must not block the UI.

## 8. Implementation milestones
1. Initialize private GitHub repository `PhotoQR`, README, scope, Swift project and test targets; ignore build products, local databases, credentials and private photographs.
2. Implement registry, UUID allocation, streaming hashing and local provider; test duplicate registration and moved files.
3. Implement QR payload codec, image rendering and decoding; test orientation, formats and round trips.
4. Implement batch processing, cancellation, safe output naming and original retrieval.
5. Build SwiftUI UI and wire core operations.
6. Run robustness and performance tests on macOS; package a standalone app.
7. Investigate Lightroom Cloud access and implement a separate provider only after V1 is stable.

## 9. Acceptance criteria and tests
- Originals remain byte-for-byte identical before and after encoding (verify hashes).
- Every successful export decodes to its registered UUID and retrieves the correct original bytes.
- Repeated and concurrent registration of identical files yields one UUID; distinct files receive distinct UUIDs.
- QR payload contains only the version marker and UUID; exported metadata contains no original path or GPS by default.
- Rename/move and reindex restores lookup; disconnected drives and replaced files produce explicit errors rather than wrong originals.
- Duplicate filenames, corrupt images, permission errors, output collisions and cancellation do not corrupt registry or overwrite originals.
- Registry backup/restore preserves IDs and locations.
- Test portrait/landscape and EXIF-rotated images; test JPEG/PNG/HEIC/TIFF where supported.
- Measure QR decode success after resizing to 1080 and 720 pixels wide, JPEG recompression, screenshots and actual messaging-app sharing. Initial proposed target: at least 95% across a representative 100-image test set at 1080px; record settings and failure cases. Cropping out the QR is not recoverable in V1.
- Benchmark a 1,000-image batch on the target Mac; record images/sec, peak memory and failures. Establish performance targets from measured baseline rather than inventing throughput guarantees.
- Core tests and end-to-end tests run on macOS; verify offline operation.

## 10. Lightroom Cloud (future)
The user believes their Lightroom installation is the cloud-based edition, not Classic. Investigate official Adobe Lightroom Services API entitlement, OAuth, persistent asset identifiers and permitted original/rendition download capabilities. Do not assume original RAW downloads or direct asset URLs are supported. Link cloud references to existing PhotoQR UUIDs without changing previously exported QR codes. If API access is unavailable, evaluate supported local-original synchronization/export workflows. Keep credentials in Keychain, never in QR payloads or Git. No Adobe account connection is needed for V1.

## 11. Glossary
| Term | Meaning in PhotoQR |
|---|---|
| Original | Source file whose exact bytes are registered and retrieved. |
| Encoded copy / export | Derived image with a visible PhotoQR code; never the original. |
| PhotoQR ID | Random persistent UUID identifying a registered original. |
| UUID v4 | Random 128-bit-format identifier with version/variant bits; not a path or secret. |
| QR payload | Versioned text containing the PhotoQR ID only. |
| SHA-256 / content hash | Digest of original file bytes used for exact duplicate detection and verification. |
| Registry | Private SQLite mapping between IDs, hashes and storage references. |
| Storage provider | Interface for locating and obtaining original files from a storage backend. |
| Storage reference | Provider-specific locator, such as a local path or future cloud asset ID. |
| Reindex | Rescan source folders and update locations by matching known hashes. |
| Retrieval | Decode QR, resolve ID, and obtain the registered original. |
| QR module | Individual black or white square in a QR symbol. |
| Quiet zone | Blank border required around the QR symbol for reliable decoding. |
| Error correction | QR redundancy that helps recover from limited damage or compression. |
| EXIF orientation | Metadata describing how image pixels should be rotated or mirrored for display. |
| Security-scoped bookmark | macOS mechanism for persistent authorized file access in sandboxed apps. |
| Lightroom Cloud asset | Photo record in Adobe's cloud library, identified independently of a local path. |
| Rendition | Derived image served or exported from Lightroom; not necessarily original bytes. |
| Lightroom Classic | Separate desktop Lightroom edition with a traditional Lua plugin SDK. |
| MVP / V1 | First usable offline local-files-only release. |

## 12. Desktop coding agent handoff
Use this document as the initial scope. Create or open the private repository on the user's Mac, inspect the actual workspace, and commit the scope before implementation. Start with the core and automated tests; implement in small reviewable changes. Do not claim builds/tests pass without running them. Do not modify source photographs or upload any private data. Keep Lightroom integration deferred. Record architectural decisions and unresolved questions in docs. Proposed defaults, macOS minimum, metadata policy, output naming, packaging/signing and benchmark targets are implementation assumptions to verify; the user has not separately approved each. Repository creation and implementation were not completed in the originating chat.
