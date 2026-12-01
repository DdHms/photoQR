# PhotoQR

PhotoQR is an offline macOS 14+ app for exporting photos with a bottom-left QR code and using that code to find the original file.

- **Encode.** Pick separate source and output folders. The app creates metadata-stripped JPEGs in the output folder, preserves subfolders, and adds a numeric suffix if a name already exists. The app verifies the QR before publishing each copy.
- **Retrieve.** Drop photos or screenshots with a PhotoQR code and reveal or export the matching original. Export verifies the copied bytes before publishing.
- **Library.** Search by ID or filename. After moving originals, reindex their new folder to recover registered locations by exact SHA-256.
- **Settings.** Save a registry backup on another drive. Restoring it replaces the current index. Keep backups private because they include local paths. Existing QR codes rely on the original registry IDs.

## Open PhotoQR

In Finder, open `PhotoQR.app` to launch the native macOS interface. You can drag the app to Applications and open it from there.

## Build and verify

Install the Apple Command Line Tools, then run:

```sh
./build-app.sh
open .build/PhotoQR.app
swift run PhotoQRCoreChecks
```

The script builds a universal app for Apple silicon and Intel and applies a local ad-hoc signature by default. If `Assets/PhotoQR.icns` is present, the script bundles it as the Finder and Dock icon. PhotoQR uses a Swift package, Apple Vision, and a bundled [quirc 1.2](https://github.com/dlbeer/quirc/tree/v1.2) fallback under the ISC license. The local SQLite registry lives in `~/Library/Application Support/PhotoQR`. The app is unsandboxed for direct access to user-selected folders and removable drives. Lightroom Cloud is a separate future provider.

QR width includes the white border. Small photos may require a higher width setting to fit a readable symbol. JPEG exports preserve display orientation and dimensions. An export is published with an exclusive rename so an existing file cannot be replaced.

## Public distribution

For a direct download, set `PHOTOQR_SIGN_IDENTITY` to your Developer ID Application signing identity before running the build script. The script enables the hardened runtime and requests a secure timestamp. Submit the signed app to Apple's notary service, staple the accepted ticket, then test the quarantined download on a clean Mac before release. [Apple notarization instructions](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

Mac App Store distribution requires App Sandbox. PhotoQR would need to retain access to original files across launches through user-granted security-scoped bookmarks and account for the sandbox container when migrating the existing registry. [Apple App Sandbox requirements](https://developer.apple.com/help/glossary/app-sandbox/)
