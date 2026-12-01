import ImageIO
import UniformTypeIdentifiers
import Foundation
import PhotoQRCore

@main
struct PhotoQRTests {
    static func main() async {
        let checks = Self()
        do {
            try await checks.testConcurrentRegistrationRenameAndBackup()
            print("Registry and exact-byte identity checks passed.")
            try await checks.testFormatsOrientationAndPrivacy()
            print("Image format, orientation, privacy, and QR resize checks passed.")
            try await checks.testBatchHandlesCollisionsAndCorruption()
            print("Batch collision, corruption, and cancellation checks passed.")
            if CommandLine.arguments.contains("--benchmark") { try await checks.benchmark() }
        } catch {
            checks.fail(error.localizedDescription)
        }
    }

    private func require(_ condition: @autoclosure () throws -> Bool, _ message: String = "Check failed",
                         file: StaticString = #filePath, line: UInt = #line) rethrows {
        let passed = try condition()
        if !passed { fail(message, file: file, line: line) }
    }

    private func fail(_ message: String, file: StaticString = #filePath, line: UInt = #line) -> Never {
        FileHandle.standardError.write(Data("\(file):\(line): \(message)\n".utf8))
        exit(1)
    }

    private func unwrap<T>(_ optional: T?) throws -> T {
        guard let optional else { throw PhotoError.message("Expected a value.") }
        return optional
    }

    private func fixture(_ body: (URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await body(root)
    }

    func testConcurrentRegistrationRenameAndBackup() async throws {
        try await fixture { root in
            let original = root.appendingPathComponent("test.jpg")
            try Data("original bytes".utf8).write(to: original)
            let database = root.appendingPathComponent("registry.sqlite")
            let registry = try Registry(url: database)
            let secondConnection = try Registry(url: database)
            let fingerprint = try Fingerprint.read(original)
            async let first = registry.register(original, fingerprint: fingerprint)
            async let second = secondConnection.register(original, fingerprint: fingerprint)
            let ids = try await [first, second]
            let id = try unwrap(ids.first ?? nil)
            require(ids == [id, id])

            let moved = root.appendingPathComponent("renamed.jpg")
            try FileManager.default.moveItem(at: original, to: moved)
            let unavailable = try await registry.entry(id)
            do {
                _ = try await LocalStorageProvider().resolve(unavailable)
                fail("Missing original should fail")
            } catch { require(error.localizedDescription.contains("missing")) }
            let reindexed = try await registry.register(moved, fingerprint: Fingerprint.read(moved), knownOnly: true)
            require(reindexed == id)

            let backup = root.appendingPathComponent("backup.sqlite")
            try await registry.backup(to: backup)
            let restored = try Registry(url: root.appendingPathComponent("restored.sqlite"))
            try await restored.restore(from: backup)
            let entry = try await restored.entry(id)
            let resolved = try await LocalStorageProvider().resolve(entry)
            require(resolved == moved)
            try Data("replacement".utf8).write(to: moved)
            do {
                _ = try await LocalStorageProvider().resolve(entry)
                fail("Replacement must not resolve to the registered ID")
            } catch { require(error.localizedDescription.contains("changed")) }
            let differentID = try await restored.register(moved, fingerprint: Fingerprint.read(moved))
            require(differentID != id)
        }
    }

    func testFormatsOrientationAndPrivacy() async throws {
        try await fixture { root in
            let registry = try Registry(url: root.appendingPathComponent("db.sqlite"))
            let formats: [(UTType, String, Int)] = [
                (.jpeg, "jpg", 6), (.png, "png", 1), (.tiff, "tiff", 1), (.heic, "heic", 1)
            ]
            for (type, ext, orientation) in formats {
                let source = root.appendingPathComponent("original.\(ext)")
                guard try image(to: source, type: type, orientation: orientation) else {
                    require(type == .heic, "Cannot write fixture in \(type.identifier)")
                    print("HEIC check skipped because the system could not encode the synthetic fixture.")
                    continue
                }
                let original = try Fingerprint.read(source)
                let registered = try await registry.register(source, fingerprint: original)
                let id = try unwrap(registered)
                let output = root.appendingPathComponent("shared-\(ext).jpg")
                var settings = ExportSettings()
                settings.size = 15
                try PhotoQRCodec.render(source, to: output, id: id, settings: settings)
                try require(try PhotoQRCodec.decode(output) == [id])
                try require(try Fingerprint.read(source) == original)
                let image = try PhotoQRCodec.thumbnail(output, limit: 4000)
                require(image.width == (orientation == 6 ? 1200 : 1800))
                require(image.height == (orientation == 6 ? 1800 : 1200))
                let imageSource = try unwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
                let props = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any]
                require(props?[kCGImagePropertyGPSDictionary] == nil)
                if type == .jpeg {
                    for width in [1080, 720] {
                        try checkSharedCopy(of: output, sourceImage: image, width: width, id: id)
                    }
                }
                let entry = try await registry.entry(id)
                let copyDirectory = root.appendingPathComponent("copy")
                try FileManager.default.createDirectory(at: copyDirectory, withIntermediateDirectories: true)
                try await LocalStorageProvider().copy(entry, to: copyDirectory)
                try require(try Fingerprint.read(copyDirectory.appendingPathComponent(source.lastPathComponent)) == original)
            }
        }
    }

    func testBatchHandlesCollisionsAndCorruption() async throws {
        try await fixture { root in
            let source = root.appendingPathComponent("source")
            let output = root.appendingPathComponent("output")
            let fm = FileManager.default
            for folder in [source, output] {
                try fm.createDirectory(at: folder.appendingPathComponent("nested"), withIntermediateDirectories: true)
            }
            let valid = source.appendingPathComponent("nested/sample.jpg")
            try require(try image(to: valid, type: .jpeg))
            try Data("broken".utf8).write(to: source.appendingPathComponent("broken.jpg"))
            try Data().write(to: source.appendingPathComponent("skip.txt"))
            let collision = output.appendingPathComponent("nested/sample-qr.jpg")
            let old = Data("existing".utf8)
            try old.write(to: collision)
            let registry = try Registry(url: root.appendingPathComponent("db.sqlite"))
            let results = Reports()
            var settings = ExportSettings()
            settings.workers = 2
            try await Batch.run(source: source, output: output, settings: settings, registry: registry) { _, result in
                await results.add(result)
            }
            let counts = await results.counts
            require(counts == [1, 1, 1], "Batch counts: \(counts)")
            try require(try Data(contentsOf: collision) == old)
            let files = fm.enumerator(atPath: output.path)?.allObjects ?? []
            let alternate = output.appendingPathComponent("nested/sample-qr-2.jpg")
            require(fm.fileExists(atPath: alternate.path), "Unexpected output layout: \(files)")
            try require(try PhotoQRCodec.decode(alternate).count == 1)
            do {
                try await Batch.run(source: source, output: source.appendingPathComponent("nested"),
                                    settings: settings, registry: registry) { _, _ in }
                fail("Overlapping output should be rejected")
            } catch { require(error.localizedDescription.contains("separate")) }
            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await Batch.run(source: source, output: output, settings: settings, registry: registry) { _, _ in }
            }
            do {
                try await cancelled.value
                fail("Cancelled batch should throw")
            } catch is CancellationError {}
            require(!fm.fileExists(atPath: output.appendingPathComponent("nested/sample-qr-3.jpg").path))
        }
    }

    private func checkSharedCopy(of original: URL, sourceImage: CGImage, width: Int, id: String) throws {
        let height = width * sourceImage.height / sourceImage.width
        let canvas = try unwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.interpolationQuality = .high
        canvas.draw(sourceImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        let url = original.deletingLastPathComponent().appendingPathComponent("resized-\(width).jpg")
        let output = try unwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, try unwrap(canvas.makeImage()),
                                   [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
        require(CGImageDestinationFinalize(output))
        try require(try PhotoQRCodec.decode(url) == [id])
    }

    private func benchmark() async throws {
        try await fixture { root in
            let source = root.appendingPathComponent("source")
            let destination = root.appendingPathComponent("output")
            let fm = FileManager.default
            for folder in [source, destination] {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            let template = source.appendingPathComponent("0.jpg")
            try require(try image(to: template, type: .jpeg))
            let input = try Data(contentsOf: template)
            for number in 1..<1000 {
                var bytes = input
                bytes.append(contentsOf: String(number).utf8)
                try bytes.write(to: source.appendingPathComponent("\(number).jpg"))
            }
            let clock = ContinuousClock()
            let started = clock.now
            let registry = try Registry(url: root.appendingPathComponent("db.sqlite"))
            let reports = Reports()
            try await Batch.run(source: source, output: destination, settings: ExportSettings(), registry: registry) { _, result in
                await reports.add(result)
            }
            let duration = started.duration(to: clock.now).components
            let seconds = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
            let counts = await reports.counts
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            print(String(format: "Synthetic 1,000-photo batch · %.2f s · %.2f photos/s · %d failures · %.1f MiB peak RSS",
                         seconds, Double(counts[0]) / seconds, counts[2], Double(usage.ru_maxrss) / 1_048_576))
            require(counts == [1000, 0, 0])
        }
    }

    private func image(to url: URL, type: UTType, orientation: Int = 1) throws -> Bool {
        let canvas = try unwrap(CGContext(data: nil, width: 1800, height: 1200, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(red: 0.16, green: 0.32, blue: 0.62, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 1800, height: 1200))
        let destination = try unwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try unwrap(canvas.makeImage()), [
            kCGImagePropertyOrientation: orientation,
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 31.0, kCGImagePropertyGPSLatitudeRef: "N"]
        ] as CFDictionary)
        return CGImageDestinationFinalize(destination)
    }
}

private actor Reports {
    var counts = [0, 0, 0]
    func add(_ result: BatchResult) {
        switch result {
        case .success: counts[0] += 1
        case .skipped: counts[1] += 1
        case .failure: counts[2] += 1
        }
    }
}
