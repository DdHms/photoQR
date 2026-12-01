import CoreImage
import Quirc
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

public struct ExportSettings: Sendable {
    public var size = 8.0
    public var margin = 1.0
    public var quality = 95.0
    public var recursive = true
    public var workers = 1
    public init() {}
}

@discardableResult
public func publish(in directory: URL, named name: String, alternate: Bool = true,
                    write: (URL) throws -> Void) throws -> URL {
    let fm = FileManager.default
    let staging = directory.appendingPathComponent(".photoqr-" + UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: staging, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: staging) }
    let file = staging.appendingPathComponent(name)
    try Data().write(to: file)
    try write(file)
    try Task.checkCancellation()
    let stem = (name as NSString).deletingPathExtension
    let ext = (name as NSString).pathExtension
    for index in 1...10_000 {
        let candidate = index == 1 ? name : stem + "-\(index)" + (ext.isEmpty ? "" : "." + ext)
        let path = directory.appendingPathComponent(candidate)
        if renamex_np(file.path, path.path, UInt32(RENAME_EXCL)) == 0 { return path }
        let code = POSIXErrorCode(rawValue: errno) ?? .EIO
        guard code == .EEXIST else { throw POSIXError(code) }
        if !alternate { throw PhotoError.message("A file already exists at the destination.") }
    }
    throw PhotoError.message("No available output filename.")
}

public enum PhotoQRCodec {
    private static let context = CIContext(options: [.cacheIntermediates: false])
    public static func decode(_ url: URL) throws -> [String] {
        let bitmap = try thumbnail(url, limit: 4096)
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        let handler = VNImageRequestHandler(cgImage: bitmap)
        let visionPayloads: [String]
        do {
            try handler.perform([request])
            visionPayloads = (request.results ?? []).compactMap(\.payloadStringValue)
        } catch {
            visionPayloads = []
        }
        let payloads = visionPayloads.isEmpty ? fallbackPayloads(bitmap) : visionPayloads
        let matches = payloads.compactMap { payload -> String? in
            guard payload.wholeMatch(of: #/PQR1:[0-9a-f]{12}4[0-9a-f]{3}[89ab][0-9a-f]{15}/#) != nil else { return nil }
            return String(payload.dropFirst(5))
        }
        guard !matches.isEmpty else {
            throw PhotoError.message(payloads.isEmpty ? "No readable QR code." : "No valid PhotoQR code.")
        }
        return Array(Set(matches)).sorted()
    }

    private static func fallbackPayloads(_ bitmap: CGImage) -> [String] {
        guard let scanner = quirc_new() else { return [] }
        defer { quirc_destroy(scanner) }
        guard quirc_resize(scanner, Int32(bitmap.width), Int32(bitmap.height)) == 0,
              let pixels = quirc_begin(scanner, nil, nil),
              let grayscale = CGContext(data: pixels, width: bitmap.width, height: bitmap.height,
                                        bitsPerComponent: 8, bytesPerRow: bitmap.width,
                                        space: CGColorSpaceCreateDeviceGray(),
                                        bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return [] }
        let frame = CGRect(x: 0, y: 0, width: bitmap.width, height: bitmap.height)
        grayscale.setFillColor(gray: 1, alpha: 1)
        grayscale.fill(frame)
        grayscale.draw(bitmap, in: frame)
        quirc_end(scanner)
        return (0..<quirc_count(scanner)).compactMap { index -> String? in
            var code = quirc_code()
            var data = quirc_data()
            quirc_extract(scanner, index, &code)
            if quirc_decode(&code, &data) != QUIRC_SUCCESS {
                quirc_flip(&code)
                guard quirc_decode(&code, &data) == QUIRC_SUCCESS else { return nil }
            }
            let count = Int(data.payload_len)
            return withUnsafePointer(to: &data) { pointer in
                let payload = UnsafeBufferPointer(start: photoqr_quirc_payload(pointer), count: count)
                return String(decoding: payload, as: UTF8.self)
            }
        }
    }

    public static func thumbnail(_ url: URL, limit: Int) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: limit
              ] as CFDictionary) else { throw PhotoError.message("Cannot decode the image.") }
        return image
    }

    public static func render(_ input: URL, to output: URL, id: String, settings: ExportSettings) throws {
        guard let source = CGImageSourceCreateWithURL(input as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int else {
            throw PhotoError.message("Cannot decode the image.")
        }
        let image = try thumbnail(input, limit: max(width, height))
        guard let filter = CIFilter(name: "CIQRCodeGenerator", parameters: [
            "inputMessage": Data(("PQR1:" + id).utf8), "inputCorrectionLevel": "H"
        ]), let code = filter.outputImage,
              let bitmap = context.createCGImage(code, from: code.extent) else {
            throw PhotoError.message("Could not generate the QR code.")
        }
        let margin = Int(Double(image.width) * settings.margin / 100)
        let budget = min(Int(Double(image.width) * settings.size / 100),
                         min(image.width, image.height) - 2 * margin)
        let scale = budget / (bitmap.width + 8)
        guard scale >= 2 else { throw PhotoError.message("QR code is too small for this image. Increase the QR size or use a larger image.") }

        guard let canvas = CGContext(data: nil, width: image.width, height: image.height,
                                     bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw PhotoError.message("Could not allocate image buffer.")
        }
        canvas.setFillColor(gray: 1, alpha: 1)
        let frame = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        canvas.fill(frame)
        canvas.draw(image, in: frame)
        let side = (bitmap.width + 8) * scale
        canvas.fill(CGRect(x: margin, y: margin, width: side, height: side))
        canvas.interpolationQuality = .none
        canvas.draw(bitmap, in: CGRect(x: margin + 4 * scale, y: margin + 4 * scale,
                                       width: bitmap.width * scale, height: bitmap.height * scale))
        guard let result = canvas.makeImage(),
              let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw PhotoError.message("Could not create JPEG.")
        }
        CGImageDestinationAddImage(destination, result, [
            kCGImageDestinationLossyCompressionQuality: settings.quality / 100
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw PhotoError.message("Could not finish writing the JPEG.")
        }
        guard try decode(output).contains(id) else {
            throw PhotoError.message("The exported QR code could not be verified.")
        }
    }
}

public protocol StorageProvider: Sendable {
    func resolve(_ entry: Entry) async throws -> URL
    func copy(_ entry: Entry, to destination: URL) async throws
}

public struct LocalStorageProvider: StorageProvider {
    public init() {}

    public func resolve(_ entry: Entry) async throws -> URL {
        let fm = FileManager.default
        var changed = false
        var offline = false
        var failure: Error?
        for url in entry.locations {
            try Task.checkCancellation()
            let parts = url.pathComponents
            if parts.count > 2, parts[1] == "Volumes",
               !fm.fileExists(atPath: "/Volumes/" + parts[2]) {
                offline = true
                continue
            }
            do {
                let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true else {
                    changed = true
                    continue
                }
                if try Fingerprint.read(url).hash == entry.hash { return url }
                changed = true
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
                [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
                continue
            } catch {
                failure = error
            }
        }
        if changed { throw PhotoError.message("The file at a registered location has changed.") }
        if offline { throw PhotoError.message("An original is on an unavailable drive.") }
        if let failure { throw failure }
        throw PhotoError.message("Original file is missing. Reindex its new folder if it was moved.")
    }

    public func copy(_ entry: Entry, to destination: URL) async throws {
        let source = try await resolve(entry)
        try publish(in: destination, named: source.lastPathComponent) { staged in
            guard try Fingerprint.read(source, copyingTo: staged).hash == entry.hash else {
                throw PhotoError.message("The original changed during copying.")
            }
        }
    }
}

public enum BatchResult: Sendable {
    case success(URL?), skipped, failure(String)
}

public enum Batch {
    public static func run(source: URL, output: URL?, settings: ExportSettings, registry: Registry,
                           report: @escaping @Sendable (URL, BatchResult) async -> Void) async throws {
        let source = source.resolvingSymlinksInPath().standardizedFileURL
        let output = output?.resolvingSymlinksInPath().standardizedFileURL
        guard try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw PhotoError.message("Select a source folder.")
        }
        if let output {
            let a = source.pathComponents
            let b = output.pathComponents
            guard !a.starts(with: b, by: { $0.caseInsensitiveCompare($1) == .orderedSame }),
                  !b.starts(with: a, by: { $0.caseInsensitiveCompare($1) == .orderedSame }) else {
                throw PhotoError.message("Choose separate source and output folders.")
            }
        }
        let fm = FileManager.default
        var scanErrors: [(URL, String)] = []
        guard let files = fm.enumerator(at: source, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                                       options: settings.recursive ? [.skipsHiddenFiles, .skipsPackageDescendants] :
                                           [.skipsHiddenFiles, .skipsPackageDescendants, .skipsSubdirectoryDescendants],
                                       errorHandler: { scanErrors.append(($0, $1.localizedDescription)); return true }) else {
            throw PhotoError.message("Could not enumerate the source folder.")
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            let capacity = min(max(settings.workers, 1), 4)
            var pending = 0
            for case let file as URL in files {
                try Task.checkCancellation()
                do {
                    let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard info.isRegularFile == true, info.isSymbolicLink != true else { continue }
                } catch {
                    await report(file, .failure(error.localizedDescription))
                    continue
                }
                guard ["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff"].contains(file.pathExtension.lowercased()) else {
                    await report(file, .skipped)
                    continue
                }
                if pending == capacity { _ = try await group.next(); pending -= 1 }
                let normalized = file.resolvingSymlinksInPath().standardizedFileURL
                let components = normalized.pathComponents
                guard components.starts(with: source.pathComponents) else {
                    await report(file, .failure("File resolves outside the source folder."))
                    continue
                }
                let relative = Array(components.dropFirst(source.pathComponents.count).dropLast())
                group.addTask {
                    do {
                        if let output {
                            var folder = output
                            for component in relative {
                                folder.appendPathComponent(component, isDirectory: true)
                                if (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                                    throw PhotoError.message("An output subfolder is a symbolic link.")
                                }
                            }
                            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                            let snapshot = folder.appendingPathComponent(".photoqr-input-" + UUID().uuidString + "." + file.pathExtension)
                            try Data().write(to: snapshot, options: .withoutOverwriting)
                            defer { try? fm.removeItem(at: snapshot) }
                            let fingerprint = try Fingerprint.read(file, copyingTo: snapshot)
                            _ = try PhotoQRCodec.thumbnail(snapshot, limit: 32)
                            guard let id = try await registry.register(file, fingerprint: fingerprint) else { return }
                            let name = file.deletingPathExtension().lastPathComponent + "-qr.jpg"
                            let exported = try publish(in: folder, named: name) {
                                let staged = $0
                                try autoreleasepool {
                                    try PhotoQRCodec.render(snapshot, to: staged, id: id, settings: settings)
                                }
                            }
                            await report(file, .success(exported))
                        } else {
                            let fingerprint = try Fingerprint.read(file)
                            guard try await registry.register(file, fingerprint: fingerprint, knownOnly: true) != nil else {
                                await report(file, .skipped)
                                return
                            }
                            await report(file, .success(nil))
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        await report(file, .failure(error.localizedDescription))
                    }
                }
                pending += 1
            }
            try await group.waitForAll()
        }
        for (file, error) in scanErrors { await report(file, .failure(error)) }
    }
}
