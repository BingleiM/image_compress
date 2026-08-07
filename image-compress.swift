#!/usr/bin/env swift

import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

private let usage = """
Usage:
  image-compress.swift --size WIDTHxHEIGHT --format png|tiff --output DIR [options] INPUT

Options:
  --size WIDTHxHEIGHT  Exact output canvas size (required)
  --format FORMAT      Lossless output format: png or tiff (required)
  --output DIR         Output directory (required)
  --overwrite          Replace existing output files
  --no-upscale         Do not enlarge images smaller than the target canvas
  -h, --help           Show this help

INPUT may be one regular image file or one directory. Directories are scanned
one level deep; hidden files, subdirectories, and symbolic links are skipped.
"""

private enum OutputFormat: String {
    case png
    case tiff

    var fileExtension: String { rawValue }

    var type: CFString {
        switch self {
        case .png: return UTType.png.identifier as CFString
        case .tiff: return UTType.tiff.identifier as CFString
        }
    }
}

private struct CanvasSize {
    let width: Int
    let height: Int
}

private struct Options {
    let size: CanvasSize
    let format: OutputFormat
    let outputDirectory: URL
    let overwrite: Bool
    let noUpscale: Bool
    let input: URL
}

private struct WorkItem {
    let source: URL
    let destination: URL
    let imageSource: CGImageSource
}

private struct FileFailure {
    let source: URL
    let reason: String
}

private enum ToolError: Error, CustomStringConvertible {
    case message(String)

    var description: String {
        switch self {
        case let .message(message): return message
        }
    }
}

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("Error: \(message)\n".utf8))
    exit(2)
}

private func warn(_ message: String) {
    FileHandle.standardError.write(Data("Warning: \(message)\n".utf8))
}

private func parseSize(_ value: String) throws -> CanvasSize {
    let parts = value.lowercased().split(separator: "x", omittingEmptySubsequences: false)
    guard parts.count == 2,
          let width = Int(parts[0]),
          let height = Int(parts[1]),
          width > 0,
          height > 0 else {
        throw ToolError.message("invalid size '\(value)'; expected WIDTHxHEIGHT with positive integers")
    }

    guard width <= 16_384, height <= 16_384 else {
        throw ToolError.message("target width and height must not exceed 16384 pixels")
    }
    guard width.multipliedReportingOverflow(by: height).overflow == false,
          width * height <= 100_000_000 else {
        throw ToolError.message("target canvas must not exceed 100,000,000 pixels")
    }
    return CanvasSize(width: width, height: height)
}

private func parseArguments(_ arguments: [String]) throws -> Options {
    var size: CanvasSize?
    var format: OutputFormat?
    var outputDirectory: URL?
    var overwrite = false
    var noUpscale = false
    var positional: [String] = []
    var index = 0

    func value(after option: String) throws -> String {
        guard index + 1 < arguments.count else {
            throw ToolError.message("missing value for \(option)")
        }
        index += 1
        return arguments[index]
    }

    while index < arguments.count {
        let argument = arguments[index]
        switch argument {
        case "-h", "--help":
            print(usage)
            exit(0)
        case "--size":
            size = try parseSize(value(after: argument))
        case "--format":
            let rawValue = try value(after: argument).lowercased()
            guard let parsed = OutputFormat(rawValue: rawValue) else {
                throw ToolError.message("unsupported output format '\(rawValue)'; expected png or tiff")
            }
            format = parsed
        case "--output":
            outputDirectory = URL(fileURLWithPath: try value(after: argument), isDirectory: true)
        case "--overwrite":
            overwrite = true
        case "--no-upscale":
            noUpscale = true
        default:
            if argument.hasPrefix("-") {
                throw ToolError.message("unknown option '\(argument)'")
            }
            positional.append(argument)
        }
        index += 1
    }

    guard let size else { throw ToolError.message("--size is required") }
    guard let format else { throw ToolError.message("--format is required") }
    guard let outputDirectory else { throw ToolError.message("--output is required") }
    guard positional.count == 1 else {
        throw ToolError.message("exactly one INPUT file or directory is required")
    }

    return Options(
        size: size,
        format: format,
        outputDirectory: outputDirectory.standardizedFileURL,
        overwrite: overwrite,
        noUpscale: noUpscale,
        input: URL(fileURLWithPath: positional[0]).standardizedFileURL
    )
}

private func candidateFiles(at input: URL) throws -> ([URL], Bool) {
    let manager = FileManager.default
    var isDirectory: ObjCBool = false
    guard manager.fileExists(atPath: input.path, isDirectory: &isDirectory) else {
        throw ToolError.message("input does not exist: \(input.path)")
    }

    let inputValues = try input.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    if inputValues.isSymbolicLink == true {
        throw ToolError.message("INPUT must not be a symbolic link: \(input.path)")
    }
    if !isDirectory.boolValue {
        guard inputValues.isRegularFile == true else {
            throw ToolError.message("INPUT must be a regular file or directory: \(input.path)")
        }
        return ([input], false)
    }

    let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .isHiddenKey]
    let entries = try manager.contentsOfDirectory(
        at: input,
        includingPropertiesForKeys: Array(keys),
        options: []
    )
    let files = try entries.filter { url in
        let values = try url.resourceValues(forKeys: keys)
        return values.isRegularFile == true
            && values.isSymbolicLink != true
            && values.isHidden != true
            && !url.lastPathComponent.hasPrefix(".")
    }
    return (files.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }, true)
}

private func looksLikeImage(_ url: URL) -> Bool {
    let knownExtensions: Set<String> = [
        "avif", "bmp", "dng", "exr", "gif", "heic", "heif", "icns", "ico",
        "j2k", "jp2", "jpeg", "jpg", "png", "psd", "tga", "tif", "tiff", "webp",
    ]
    if knownExtensions.contains(url.pathExtension.lowercased()) {
        return true
    }
    guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
    return type.conforms(to: .image)
}

private func prepareOutputDirectory(_ output: URL) throws {
    let manager = FileManager.default
    var isDirectory: ObjCBool = false
    if manager.fileExists(atPath: output.path, isDirectory: &isDirectory) {
        guard isDirectory.boolValue else {
            throw ToolError.message("output path is not a directory: \(output.path)")
        }
    } else {
        try manager.createDirectory(at: output, withIntermediateDirectories: true)
    }
    guard manager.isWritableFile(atPath: output.path) else {
        throw ToolError.message("output directory is not writable: \(output.path)")
    }
}

private func inspectCandidates(
    _ candidates: [URL],
    fromDirectory: Bool,
    options: Options
) throws -> (items: [WorkItem], failures: [FileFailure], skipped: Int) {
    var items: [WorkItem] = []
    var failures: [FileFailure] = []
    var skipped = 0

    for sourceURL in candidates {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else {
            if fromDirectory && !looksLikeImage(sourceURL) {
                warn("skipping non-image file: \(sourceURL.lastPathComponent)")
                skipped += 1
            } else {
                failures.append(FileFailure(source: sourceURL, reason: "not a decodable image"))
            }
            continue
        }

        let frameCount = CGImageSourceGetCount(source)
        if frameCount == 0 {
            if fromDirectory && !looksLikeImage(sourceURL) {
                warn("skipping non-image file: \(sourceURL.lastPathComponent)")
                skipped += 1
            } else {
                failures.append(FileFailure(source: sourceURL, reason: "not a decodable image"))
            }
            continue
        }
        guard frameCount == 1 else {
            failures.append(FileFailure(
                source: sourceURL,
                reason: "animated or multi-page image (\(frameCount) frames/pages) is not supported"
            ))
            continue
        }

        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        let destination = options.outputDirectory
            .appendingPathComponent(baseName)
            .appendingPathExtension(options.format.fileExtension)
            .standardizedFileURL
        items.append(WorkItem(source: sourceURL, destination: destination, imageSource: source))
    }
    return (items, failures, skipped)
}

private func preflight(_ items: [WorkItem], options: Options) throws {
    let manager = FileManager.default
    var destinations: [String: WorkItem] = [:]

    for item in items {
        let collisionKey = item.destination.path.precomposedStringWithCanonicalMapping.lowercased()
        if let previous = destinations[collisionKey] {
            throw ToolError.message(
                "output name collision at \(item.destination.path): "
                    + "\(previous.source.path) and \(item.source.path)"
            )
        }
        destinations[collisionKey] = item

        if item.source.standardizedFileURL.path == item.destination.standardizedFileURL.path {
            throw ToolError.message("output would overwrite its source file: \(item.source.path)")
        }
        if manager.fileExists(atPath: item.destination.path), !options.overwrite {
            throw ToolError.message(
                "output already exists: \(item.destination.path) (pass --overwrite to replace it)"
            )
        }
    }
}

private func outputColorSpace(for sourceImage: CGImage) -> CGColorSpace {
    if let sourceSpace = sourceImage.colorSpace, sourceSpace.model == .rgb {
        return sourceSpace
    }
    return CGColorSpace(name: CGColorSpace.sRGB)!
}

private func render(_ item: WorkItem, options: Options) throws -> CGImage {
    guard let sourceCGImage = CGImageSourceCreateImageAtIndex(item.imageSource, 0, nil) else {
        throw ToolError.message("image data could not be decoded")
    }
    let properties = CGImageSourceCopyPropertiesAtIndex(item.imageSource, 0, nil) as? [CFString: Any]
    let orientation = properties?[kCGImagePropertyOrientation] as? Int ?? 1
    let swapsAxes = [5, 6, 7, 8].contains(orientation)
    let sourceWidth = CGFloat(swapsAxes ? sourceCGImage.height : sourceCGImage.width)
    let sourceHeight = CGFloat(swapsAxes ? sourceCGImage.width : sourceCGImage.height)
    guard sourceWidth > 0, sourceHeight > 0 else {
        throw ToolError.message("image has invalid dimensions")
    }

    let canvasWidth = CGFloat(options.size.width)
    let canvasHeight = CGFloat(options.size.height)
    var scale = min(canvasWidth / sourceWidth, canvasHeight / sourceHeight)
    if options.noUpscale {
        scale = min(scale, 1)
    }

    let scaledWidth = sourceWidth * scale
    let scaledHeight = sourceHeight * scale
    let thumbnailOptions: CFDictionary = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: Int(ceil(max(scaledWidth, scaledHeight))),
        kCGImageSourceShouldCacheImmediately: true,
    ] as CFDictionary
    guard let orientedImage = CGImageSourceCreateThumbnailAtIndex(
        item.imageSource,
        0,
        thumbnailOptions
    ) else {
        throw ToolError.message("failed to apply image orientation")
    }

    let bitsPerComponent = sourceCGImage.bitsPerComponent > 8 ? 16 : 8
    let colorSpace = outputColorSpace(for: sourceCGImage)
    let byteOrder: CGBitmapInfo = bitsPerComponent == 16 ? .byteOrder16Big : .byteOrder32Big
    let bitmapInfo = CGBitmapInfo(rawValue:
        byteOrder.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
    )
    guard let canvas = CGContext(
        data: nil,
        width: options.size.width,
        height: options.size.height,
        bitsPerComponent: bitsPerComponent,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo.rawValue
    ) else {
        throw ToolError.message("failed to allocate \(bitsPerComponent)-bit RGBA canvas")
    }

    canvas.clear(CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight))
    canvas.interpolationQuality = .high
    canvas.setBlendMode(.copy)
    canvas.draw(orientedImage, in: CGRect(
        x: (canvasWidth - scaledWidth) / 2,
        y: (canvasHeight - scaledHeight) / 2,
        width: scaledWidth,
        height: scaledHeight
    ))
    guard let rendered = canvas.makeImage() else {
        throw ToolError.message("failed to finalize resized image")
    }
    return rendered
}

private func encode(_ image: CGImage, to url: URL, format: OutputFormat) throws {
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, format.type, 1, nil) else {
        throw ToolError.message("could not create output encoder")
    }

    let properties: CFDictionary
    switch format {
    case .png:
        properties = [
            kCGImagePropertyPNGDictionary: [
                kCGImagePropertyPNGInterlaceType: 0,
            ],
        ] as CFDictionary
    case .tiff:
        properties = [
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFCompression: 5, // TIFF compression value 5 is LZW.
            ],
        ] as CFDictionary
    }

    CGImageDestinationAddImage(destination, image, properties)
    guard CGImageDestinationFinalize(destination) else {
        throw ToolError.message("encoder failed to finalize output")
    }
}

private func verify(_ url: URL, options: Options) throws {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          CGImageSourceGetCount(source) == 1,
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int else {
        throw ToolError.message("written file could not be decoded for verification")
    }
    guard width == options.size.width, height == options.size.height else {
        throw ToolError.message("written file has unexpected dimensions \(width)x\(height)")
    }
    guard let type = CGImageSourceGetType(source), type == options.format.type else {
        throw ToolError.message("written file has an unexpected format")
    }
}

private func installTemporaryFile(_ temporary: URL, at destination: URL, overwrite: Bool) throws {
    let manager = FileManager.default
    if manager.fileExists(atPath: destination.path) {
        guard overwrite else {
            throw ToolError.message("output appeared during processing and overwrite is disabled")
        }
        _ = try manager.replaceItemAt(destination, withItemAt: temporary)
    } else {
        try manager.moveItem(at: temporary, to: destination)
    }
}

private func process(_ item: WorkItem, options: Options) throws {
    let temporary = options.outputDirectory.appendingPathComponent(
        ".\(item.destination.lastPathComponent).\(UUID().uuidString).tmp"
    )
    defer { try? FileManager.default.removeItem(at: temporary) }

    let rendered = try render(item, options: options)
    try encode(rendered, to: temporary, format: options.format)
    try verify(temporary, options: options)
    try installTemporaryFile(temporary, at: item.destination, overwrite: options.overwrite)
}

private func run() throws -> Int32 {
    let options = try parseArguments(Array(CommandLine.arguments.dropFirst()))
    try prepareOutputDirectory(options.outputDirectory)
    let (candidates, fromDirectory) = try candidateFiles(at: options.input)
    let inspection = try inspectCandidates(candidates, fromDirectory: fromDirectory, options: options)

    guard !inspection.items.isEmpty else {
        if inspection.failures.isEmpty {
            throw ToolError.message("no processable images found in INPUT")
        }
        print("Summary: 0 succeeded, \(inspection.failures.count) failed, \(inspection.skipped) skipped")
        FileHandle.standardError.write(Data("Failed files:\n".utf8))
        for failure in inspection.failures {
            FileHandle.standardError.write(Data("  \(failure.source.path): \(failure.reason)\n".utf8))
        }
        return 1
    }

    try preflight(inspection.items, options: options)

    var failures = inspection.failures
    var succeeded = 0

    for item in inspection.items {
        do {
            try process(item, options: options)
            print("Wrote \(item.destination.path)")
            succeeded += 1
        } catch {
            failures.append(FileFailure(source: item.source, reason: String(describing: error)))
        }
    }

    print("\nSummary: \(succeeded) succeeded, \(failures.count) failed, \(inspection.skipped) skipped")
    if !failures.isEmpty {
        FileHandle.standardError.write(Data("Failed files:\n".utf8))
        for failure in failures {
            FileHandle.standardError.write(Data("  \(failure.source.path): \(failure.reason)\n".utf8))
        }
        return 1
    }
    return 0
}

do {
    exit(try run())
} catch {
    fail(String(describing: error))
}
