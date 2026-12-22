import Darwin
import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(ImageIO)
import ImageIO
#endif

// Standalone offline verification harness for iOS `/v1/image/transform` source dimension
// decompression-bomb pre-check, EXIF orientation handling, query validation, and output
// resolution/pixel clamping (R49-A4 / #696).
// Compiles directly against production `IosImageTransformBounds` in `IosRuntimeController.swift`.
// Compile & run on macOS with:
//   xcrun swiftc -parse-as-library \
//     app/ios/LocalPackages/GrassBagIosContainer/Sources/IosRuntimeController.swift \
//     app/ios/LocalPackages/GrassBagIosContainer/Tests/IosImageTransformBoundsR49Test.swift \
//     -o /tmp/ios_image_transform_bounds_r49_test && /tmp/ios_image_transform_bounds_r49_test

@main
struct IosImageTransformBoundsR49Tests {
  static var passed = 0

  static func check(_ condition: Bool, _ message: String) {
    if !condition {
      fputs("FAIL: \(message)\n", stderr)
      exit(1)
    }
  }

  static func run(_ name: String, _ block: () throws -> Void) {
    do {
      try block()
      passed += 1
      print("PASS: \(name)")
    } catch {
      fputs("FAIL: \(name) -> \(error)\n", stderr)
      exit(1)
    }
  }

  static func crc32(_ bytes: [UInt8]) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for b in bytes {
      crc ^= UInt32(b)
      for _ in 0..<8 {
        if (crc & 1) != 0 {
          crc = (crc >> 1) ^ 0xEDB8_8320
        } else {
          crc >>= 1
        }
      }
    }
    return crc ^ 0xFFFF_FFFF
  }

  static func appendUInt32BE(_ value: UInt32, to buf: inout [UInt8]) {
    buf.append(UInt8((value >> 24) & 0xFF))
    buf.append(UInt8((value >> 16) & 0xFF))
    buf.append(UInt8((value >> 8) & 0xFF))
    buf.append(UInt8(value & 0xFF))
  }

  static func makePngChunk(type: String, payload: [UInt8]) -> [UInt8] {
    let typeBytes = Array(type.utf8)
    var chunk: [UInt8] = []
    appendUInt32BE(UInt32(payload.count), to: &chunk)
    chunk.append(contentsOf: typeBytes)
    chunk.append(contentsOf: payload)
    let crc = crc32(typeBytes + payload)
    appendUInt32BE(crc, to: &chunk)
    return chunk
  }

  /// Creates a minimal valid PNG header claiming arbitrary IHDR pixel dimensions (e.g. 30000x30000)
  /// without allocating any actual pixel data.
  static func makeSyntheticPngHeaderBomb(width: UInt32, height: UInt32) -> Data {
    var bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    var ihdr: [UInt8] = []
    appendUInt32BE(width, to: &ihdr)
    appendUInt32BE(height, to: &ihdr)
    ihdr.append(contentsOf: [8, 2, 0, 0, 0]) // 8-bit RGB, deflate, standard filter, non-interlaced
    bytes.append(contentsOf: makePngChunk(type: "IHDR", payload: ihdr))
    // Minimal valid empty zlib stream in IDAT so ImageIO recognizes the PNG frame header
    // without allocating any pixel buffer for the declared 30000x30000 dimensions.
    let minimalZlib: [UInt8] = [0x78, 0x01, 0x01, 0x00, 0x00, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x01]
    bytes.append(contentsOf: makePngChunk(type: "IDAT", payload: minimalZlib))
    bytes.append(contentsOf: makePngChunk(type: "IEND", payload: []))
    return Data(bytes)
  }

  #if canImport(ImageIO) && canImport(CoreGraphics)
  static func makeInMemoryImageData(
    width: Int,
    height: Int,
    typeIdentifier: CFString,
    exifOrientation: Int? = nil
  ) -> Data? {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
    guard let ctx = CGContext(
      data: nil,
      width: width,
      height: height,
      bitsPerComponent: 8,
      bytesPerRow: width * 4,
      space: colorSpace,
      bitmapInfo: bitmapInfo
    ) else {
      return nil
    }
    ctx.setFillColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let cgImage = ctx.makeImage() else { return nil }

    let outData = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(outData, typeIdentifier, 1, nil) else {
      return nil
    }
    var props: [CFString: Any] = [:]
    if let orientation = exifOrientation {
      props[kCGImagePropertyOrientation] = orientation
    }
    CGImageDestinationAddImage(dest, cgImage, props.isEmpty ? nil : (props as CFDictionary))
    guard CGImageDestinationFinalize(dest) else { return nil }
    return outData as Data
  }
  #endif

  static func main() {
    run("source decompression bombs and invalid dimensions are rejected before decode") {
      check(IosImageTransformBounds.maxSourceDimension == 16_384, "maxSourceDimension must be 16384")
      check(IosImageTransformBounds.maxSourcePixels == 64_000_000, "maxSourcePixels must be 64 MP")
      check(IosImageTransformBounds.maxOutputDimension == 4_096, "maxOutputDimension must be 4096")
      check(IosImageTransformBounds.maxOutputPixels == 16_000_000, "maxOutputPixels must be 16 MP")

      let tooLargeCases: [(Double, Double, String)] = [
        (30_000, 30_000, "30000x30000 bomb"),
        (20_000, 100, "20000x100 exceeds max single side"),
        (100, 20_000, "100x20000 exceeds max single side"),
        (16_385, 1, "16385x1 exceeds max single side by 1"),
        (1, 16_385, "1x16385 exceeds max single side by 1"),
        (9_000, 9_000, "9000x9000 = 81 MP exceeds 64 MP"),
        (8_001, 8_000, "8001x8000 = 64.008 MP exceeds 64 MP"),
        (16_384, 3_907, "16384x3907 = 64.012 MP exceeds 64 MP"),
        (1e300, 1e300, "huge finite double overflow guard"),
      ]
      for (w, h, label) in tooLargeCases {
        let res = IosImageTransformBounds.computeSafeImageTransformSize(
          sourceWidth: w,
          sourceHeight: h
        )
        guard case .failure(let err) = res else {
          check(false, "expected \(label) to be rejected, got \(res)")
          return
        }
        check(err == .sourceDimensionsTooLarge, "expected .sourceDimensionsTooLarge for \(label), got \(err)")
        check(err.httpStatus == 413, "expected HTTP 413 for \(label), got \(err.httpStatus)")
        check(err.errorCode == "image_dimensions_too_large", "expected image_dimensions_too_large for \(label)")
      }

      let invalidCases: [(Double, Double, String)] = [
        (0, 100, "zero width"),
        (100, 0, "zero height"),
        (0, 0, "zero both"),
        (-100, 100, "negative width"),
        (100, -1, "negative height"),
        (.nan, 100, "NaN width"),
        (100, .nan, "NaN height"),
        (.infinity, 100, "+Infinity width"),
        (100, .infinity, "+Infinity height"),
        (-.infinity, 100, "-Infinity width"),
      ]
      for (w, h, label) in invalidCases {
        let res = IosImageTransformBounds.computeSafeImageTransformSize(
          sourceWidth: w,
          sourceHeight: h
        )
        guard case .failure(let err) = res else {
          check(false, "expected \(label) to be rejected, got \(res)")
          return
        }
        check(err == .invalidSourceDimensions, "expected .invalidSourceDimensions for \(label), got \(err)")
        check(err.httpStatus == 400, "expected HTTP 400 for \(label)")
      }
    }

    run("oversized target query dimensions are proportionally clamped within 4096 and 16 MP") {
      // Square 1000x1000 enlarged with ?width=50000&height=50000&withoutEnlargement=0 -> 4000x4000 (16 MP)
      let sqRes = IosImageTransformBounds.computeSafeImageTransformSize(
        sourceWidth: 1000,
        sourceHeight: 1000,
        requestedWidth: 50_000,
        requestedHeight: 50_000,
        withoutEnlargement: false
      )
      check(
        sqRes == .success(IosImageTransformBounds.TargetSize(width: 4000, height: 4000)),
        "square 50000x50000 must clamp to 4000x4000 (16 MP), got \(sqRes)"
      )

      // 16:9 1600x900 enlarged with ?width=50000&height=50000&withoutEnlargement=0 -> 4096x2304
      let wideRes = IosImageTransformBounds.computeSafeImageTransformSize(
        sourceWidth: 1600,
        sourceHeight: 900,
        requestedWidth: 50_000,
        requestedHeight: 50_000,
        withoutEnlargement: false
      )
      guard case .success(let wideSize) = wideRes else {
        check(false, "expected wide oversized target to succeed with clamp, got \(wideRes)")
        return
      }
      check(wideSize.width == 4096 && wideSize.height == 2304, "expected 4096x2304, got \(wideSize)")
      check(wideSize.pixelCount <= 16_000_000, "pixelCount must be <= 16 MP")

      // 1:2 portrait 500x1000 enlarged with single oversized width -> 2048x4096
      let tallRes = IosImageTransformBounds.computeSafeImageTransformSize(
        sourceWidth: 500,
        sourceHeight: 1000,
        requestedWidth: 99_999,
        requestedHeight: nil,
        withoutEnlargement: false
      )
      guard case .success(let tallSize) = tallRes else {
        check(false, "expected tall oversized target to succeed with clamp, got \(tallRes)")
        return
      }
      check(tallSize.width == 2048 && tallSize.height == 4096, "expected 2048x4096, got \(tallSize)")
      check(tallSize.pixelCount <= 16_000_000, "pixelCount must be <= 16 MP")

      // Near-square 4096x4096 source exceeds 16 MP (16.77 MP) -> must clamp to 4000x4000
      let exact4kSquare = IosImageTransformBounds.computeSafeImageTransformSize(
        sourceWidth: 4096,
        sourceHeight: 4096
      )
      check(
        exact4kSquare == .success(IosImageTransformBounds.TargetSize(width: 4000, height: 4000)),
        "4096x4096 must clamp to 4000x4000 (<= 16 MP), got \(exact4kSquare)"
      )

      // Extreme skinny legal source 16384x1 -> clamped to 4096x1 (never drops below 1px)
      let skinnyRes = IosImageTransformBounds.computeSafeImageTransformSize(
        sourceWidth: 16_384,
        sourceHeight: 1
      )
      check(
        skinnyRes == .success(IosImageTransformBounds.TargetSize(width: 4096, height: 1)),
        "16384x1 must clamp to 4096x1, got \(skinnyRes)"
      )
    }

    run("high-resolution legal source images without resize params are allowed and clamped on output") {
      // 8000x6000 = 48 MP (allowed source <= 64 MP), output proportionally clamped to 4096x3072 (12.58 MP)
      let res48mp = IosImageTransformBounds.computeSafeImageTransformSize(
        sourceWidth: 8000,
        sourceHeight: 6000
      )
      guard case .success(let size48) = res48mp else {
        check(false, "expected 8000x6000 to be accepted and clamped, got \(res48mp)")
        return
      }
      check(size48.width == 4096 && size48.height == 3072, "expected 4096x3072, got \(size48)")
      check(size48.pixelCount <= 16_000_000, "output pixels must be <= 16 MP")

      // Exact source pixel cap boundary: 8000x8000 = 64 MP -> allowed, clamped to 4000x4000
      let res64mp = IosImageTransformBounds.computeSafeImageTransformSize(
        sourceWidth: 8000,
        sourceHeight: 8000
      )
      check(
        res64mp == .success(IosImageTransformBounds.TargetSize(width: 4000, height: 4000)),
        "8000x8000 exact 64 MP boundary must clamp to 4000x4000, got \(res64mp)"
      )

      // Exact source side cap boundary: 16384x3906 = 63,995,904 <= 64 MP -> allowed, clamped to 4096x977
      let resEdge = IosImageTransformBounds.computeSafeImageTransformSize(
        sourceWidth: 16_384,
        sourceHeight: 3_906
      )
      guard case .success(let edgeSize) = resEdge else {
        check(false, "expected 16384x3906 to be allowed, got \(resEdge)")
        return
      }
      check(edgeSize.width == 4096 && edgeSize.height == 977, "expected 4096x977, got \(edgeSize)")
      check(edgeSize.pixelCount <= 16_000_000, "output pixels must be <= 16 MP")
    }

    run("EXIF orientations 5-8 swap source width and height before scaling and clamping") {
      for orient in 1...4 {
        let res = IosImageTransformBounds.computeSafeImageTransformSize(
          sourceWidth: 4000,
          sourceHeight: 2000,
          exifOrientation: orient,
          requestedWidth: 1000,
          requestedHeight: nil,
          withoutEnlargement: true
        )
        check(
          res == .success(IosImageTransformBounds.TargetSize(width: 1000, height: 500)),
          "orientation \(orient) must preserve landscape 1000x500, got \(res)"
        )
      }

      for orient in 5...8 {
        let res = IosImageTransformBounds.computeSafeImageTransformSize(
          sourceWidth: 4000,
          sourceHeight: 2000,
          exifOrientation: orient,
          requestedWidth: 1000,
          requestedHeight: nil,
          withoutEnlargement: true
        )
        check(
          res == .success(IosImageTransformBounds.TargetSize(width: 1000, height: 2000)),
          "orientation \(orient) must swap to portrait 1000x2000, got \(res)"
        )

        let clamped = IosImageTransformBounds.computeSafeImageTransformSize(
          sourceWidth: 8000,
          sourceHeight: 6000,
          exifOrientation: orient
        )
        check(
          clamped == .success(IosImageTransformBounds.TargetSize(width: 3072, height: 4096)),
          "orientation \(orient) on 8000x6000 must clamp to portrait 3072x4096, got \(clamped)"
        )
      }
    }

    run("withoutEnlargement semantics handle downscaling, no-enlargement, and explicit enlargement") {
      // Normal downscale with withoutEnlargement=true
      let down = IosImageTransformBounds.computeSafeImageTransformSize(
        sourceWidth: 1600,
        sourceHeight: 1200,
        requestedWidth: 800,
        requestedHeight: nil,
        withoutEnlargement: true
      )
      check(down == .success(IosImageTransformBounds.TargetSize(width: 800, height: 600)), "expected 800x600, got \(down)")

      // Fit inside asymmetric bounding box
      let fitBox = IosImageTransformBounds.computeSafeImageTransformSize(
        sourceWidth: 1000,
        sourceHeight: 500,
        requestedWidth: 400,
        requestedHeight: 400,
        withoutEnlargement: true
      )
      check(fitBox == .success(IosImageTransformBounds.TargetSize(width: 400, height: 200)), "expected 400x200, got \(fitBox)")

      // Small image with larger requested target and withoutEnlargement=true -> keep original
      let noGrow = IosImageTransformBounds.computeSafeImageTransformSize(
        sourceWidth: 640,
        sourceHeight: 480,
        requestedWidth: 1920,
        requestedHeight: 1080,
        withoutEnlargement: true
      )
      check(noGrow == .success(IosImageTransformBounds.TargetSize(width: 640, height: 480)), "must not enlarge: \(noGrow)")

      // Small image with larger requested target and withoutEnlargement=false -> enlarge within box
      let grow = IosImageTransformBounds.computeSafeImageTransformSize(
        sourceWidth: 640,
        sourceHeight: 480,
        requestedWidth: 1920,
        requestedHeight: 1080,
        withoutEnlargement: false
      )
      check(grow == .success(IosImageTransformBounds.TargetSize(width: 1440, height: 1080)), "expected 1440x1080, got \(grow)")

      // Huge source with larger requested target and withoutEnlargement=true -> still clamped to output bounds
      let hugeNoGrow = IosImageTransformBounds.computeSafeImageTransformSize(
        sourceWidth: 8000,
        sourceHeight: 6000,
        requestedWidth: 10_000,
        requestedHeight: 10_000,
        withoutEnlargement: true
      )
      check(hugeNoGrow == .success(IosImageTransformBounds.TargetSize(width: 4096, height: 3072)), "expected 4096x3072, got \(hugeNoGrow)")
    }

    run("query parameter validation enforces format whitelist and rejects malformed width/height") {
      // Defaults when query is empty
      let emptyRes = IosImageTransformBounds.parseQueryOptions([:])
      check(
        emptyRes == .success(IosImageTransformBounds.QueryOptions(
          format: .jpeg,
          quality: 84,
          requestedWidth: nil,
          requestedHeight: nil,
          withoutEnlargement: true
        )),
        "empty query must use safe defaults, got \(emptyRes)"
      )

      // Case-insensitive valid formats
      for (rawFmt, expected) in [
        ("jpeg", IosImageTransformBounds.OutputFormat.jpeg),
        ("jpg", .jpeg),
        ("JPEG", .jpeg),
        ("JPG", .jpeg),
        ("png", .png),
        ("PNG", .png),
        ("Png", .png),
      ] {
        let r = IosImageTransformBounds.parseQueryOptions(["format": rawFmt])
        guard case .success(let opts) = r else {
          check(false, "expected format '\(rawFmt)' to succeed, got \(r)")
          return
        }
        check(opts.format == expected, "expected \(expected) for '\(rawFmt)', got \(opts.format)")
      }

      // Invalid formats
      for badFmt in ["", "webp", "gif", "heic", "svg", "tiff", "bmp", "jpeg ", " png"] {
        let r = IosImageTransformBounds.parseQueryOptions(["format": badFmt])
        guard case .failure(let err) = r else {
          check(false, "expected format '\(badFmt)' to be rejected, got \(r)")
          return
        }
        check(err.httpStatus == 400 && err.errorCode == "unsupported_format", "unexpected error for '\(badFmt)': \(err)")
      }

      // Malformed / negative width and height values
      let badDims = [
        "", "-1", "-500", "+100", "12.5", "abc", "100px", " 100", "100 ", "NaN", "Infinity",
        "99999999999999999999999999999",
      ]
      for bad in badDims {
        let rW = IosImageTransformBounds.parseQueryOptions(["width": bad])
        guard case .failure(let errW) = rW else {
          check(false, "expected width='\(bad)' to be rejected, got \(rW)")
          return
        }
        check(errW.httpStatus == 400 && errW.errorCode == "invalid_dimensions", "unexpected width error: \(errW)")

        let rH = IosImageTransformBounds.parseQueryOptions(["height": bad])
        guard case .failure(let errH) = rH else {
          check(false, "expected height='\(bad)' to be rejected, got \(rH)")
          return
        }
        check(errH.httpStatus == 400 && errH.errorCode == "invalid_dimensions", "unexpected height error: \(errH)")
      }

      // Valid explicit query parameters including 0 (unset), huge positive (clamped later), quality bounds
      let parsedValid = IosImageTransformBounds.parseQueryOptions([
        "format": "PNG",
        "width": "50000",
        "height": "0",
        "quality": "200",
        "withoutEnlargement": "0",
      ])
      check(
        parsedValid == .success(IosImageTransformBounds.QueryOptions(
          format: .png,
          quality: 100,
          requestedWidth: 50_000,
          requestedHeight: nil,
          withoutEnlargement: false
        )),
        "valid query options mismatch: \(parsedValid)"
      )
    }

    #if canImport(ImageIO) && canImport(CoreGraphics)
    run("ImageIO header inspection and bounded thumbnail decode work end-to-end on real PNG/JPEG and reject PNG bombs") {
      // 1. Real 64x32 in-memory PNG: inspect header + downscale thumbnail to 32x16
      guard let pngData = makeInMemoryImageData(
        width: 64,
        height: 32,
        typeIdentifier: "public.png" as CFString
      ) else {
        check(false, "failed to synthesize in-memory PNG")
        return
      }
      guard let inspectedPng = IosImageTransformBounds.inspectImageHeader(data: pngData) else {
        check(false, "inspectImageHeader failed on valid PNG")
        return
      }
      check(
        inspectedPng.metadata.pixelWidth == 64 &&
        inspectedPng.metadata.pixelHeight == 32 &&
        inspectedPng.metadata.exifOrientation == 1,
        "unexpected PNG metadata: \(inspectedPng.metadata)"
      )

      let pngTargetRes = IosImageTransformBounds.computeSafeImageTransformSize(
        sourceWidth: inspectedPng.metadata.pixelWidth,
        sourceHeight: inspectedPng.metadata.pixelHeight,
        exifOrientation: inspectedPng.metadata.exifOrientation,
        requestedWidth: 32,
        requestedHeight: nil,
        withoutEnlargement: true
      )
      guard case .success(let pngTarget) = pngTargetRes else {
        check(false, "expected PNG target calculation to succeed: \(pngTargetRes)")
        return
      }
      check(pngTarget == IosImageTransformBounds.TargetSize(width: 32, height: 16), "expected 32x16, got \(pngTarget)")

      guard let thumbPng = IosImageTransformBounds.decodeBoundedThumbnail(
        from: inspectedPng.source,
        targetSize: pngTarget
      ) else {
        check(false, "decodeBoundedThumbnail failed on valid PNG")
        return
      }
      check(
        thumbPng.width == 32 && thumbPng.height == 16,
        "expected decoded PNG thumbnail 32x16, got \(thumbPng.width)x\(thumbPng.height)"
      )

      // 2. Real 48x24 in-memory JPEG with EXIF orientation 6 (90° CW): visual size 24x48 -> resize width=12 -> 12x24
      guard let orientedJpegData = makeInMemoryImageData(
        width: 48,
        height: 24,
        typeIdentifier: "public.jpeg" as CFString,
        exifOrientation: 6
      ) else {
        check(false, "failed to synthesize in-memory oriented JPEG")
        return
      }
      guard let inspectedJpeg = IosImageTransformBounds.inspectImageHeader(data: orientedJpegData) else {
        check(false, "inspectImageHeader failed on oriented JPEG")
        return
      }
      check(
        inspectedJpeg.metadata.pixelWidth == 48 &&
        inspectedJpeg.metadata.pixelHeight == 24 &&
        inspectedJpeg.metadata.exifOrientation == 6,
        "unexpected oriented JPEG metadata: \(inspectedJpeg.metadata)"
      )

      let jpegTargetRes = IosImageTransformBounds.computeSafeImageTransformSize(
        sourceWidth: inspectedJpeg.metadata.pixelWidth,
        sourceHeight: inspectedJpeg.metadata.pixelHeight,
        exifOrientation: inspectedJpeg.metadata.exifOrientation,
        requestedWidth: 12,
        requestedHeight: nil,
        withoutEnlargement: true
      )
      guard case .success(let jpegTarget) = jpegTargetRes else {
        check(false, "expected oriented JPEG target calculation to succeed: \(jpegTargetRes)")
        return
      }
      check(jpegTarget == IosImageTransformBounds.TargetSize(width: 12, height: 24), "expected visual 12x24, got \(jpegTarget)")

      guard let thumbJpeg = IosImageTransformBounds.decodeBoundedThumbnail(
        from: inspectedJpeg.source,
        targetSize: jpegTarget
      ) else {
        check(false, "decodeBoundedThumbnail failed on oriented JPEG")
        return
      }
      check(
        thumbJpeg.width == 12 && thumbJpeg.height == 24,
        "expected EXIF-transformed thumbnail 12x24, got \(thumbJpeg.width)x\(thumbJpeg.height)"
      )

      // 3. Synthetic 20000x1 PNG header exceeding single-side 16384 limit:
      //    inspectImageHeader reads IHDR without decoding pixels, and computeSafeImageTransformSize
      //    immediately rejects with .sourceDimensionsTooLarge (HTTP 413).
      let oversizedSidePng = makeSyntheticPngHeaderBomb(width: 20_000, height: 1)
      guard let inspectedOversized = IosImageTransformBounds.inspectImageHeader(data: oversizedSidePng) else {
        check(false, "inspectImageHeader should read IHDR dimensions from 20000x1 synthetic PNG header")
        return
      }
      check(
        inspectedOversized.metadata.pixelWidth == 20_000 && inspectedOversized.metadata.pixelHeight == 1,
        "expected 20000x1 from oversized PNG IHDR, got \(inspectedOversized.metadata)"
      )
      let oversizedCheck = IosImageTransformBounds.computeSafeImageTransformSize(
        sourceWidth: inspectedOversized.metadata.pixelWidth,
        sourceHeight: inspectedOversized.metadata.pixelHeight,
        exifOrientation: inspectedOversized.metadata.exifOrientation
      )
      check(
        oversizedCheck == .failure(.sourceDimensionsTooLarge),
        "20000x1 PNG must be rejected with .sourceDimensionsTooLarge (413), got \(oversizedCheck)"
      )

      // 4. Synthetic 30000x30000 truncated PNG bomb: rejected before decode either by ImageIO
      //    header inspection (nil -> 400) or by computeSafeImageTransformSize (413).
      let bombData = makeSyntheticPngHeaderBomb(width: 30_000, height: 30_000)
      if let inspectedBomb = IosImageTransformBounds.inspectImageHeader(data: bombData) {
        let bombCheck = IosImageTransformBounds.computeSafeImageTransformSize(
          sourceWidth: inspectedBomb.metadata.pixelWidth,
          sourceHeight: inspectedBomb.metadata.pixelHeight,
          exifOrientation: inspectedBomb.metadata.exifOrientation
        )
        check(
          bombCheck == .failure(.sourceDimensionsTooLarge),
          "30000x30000 PNG bomb must be rejected with .sourceDimensionsTooLarge (413), got \(bombCheck)"
        )
      }

      // 5. Empty or non-image payload returns nil cleanly
      check(IosImageTransformBounds.inspectImageHeader(data: Data()) == nil, "empty data must return nil")
      check(IosImageTransformBounds.inspectImageHeader(data: Data("not an image".utf8)) == nil, "garbage data must return nil")
    }
    #endif

    print("ALL \(passed) IOS IMAGE TRANSFORM BOUNDS R49 TESTS PASSED")
  }
}
