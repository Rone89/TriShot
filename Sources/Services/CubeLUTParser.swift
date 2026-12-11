import Foundation
import simd

/// Parsed 3D LUT payload ready for upload into a Metal `.type3D` `.rgba16Float` texture.
struct ParsedCubeLUT: Sendable {
    let title: String
    let size: Int
    let domainMin: SIMD3<Float>
    let domainMax: SIMD3<Float>
    /// Packed RGBA16F (`size * size * size * 4` IEEE-754 half-floats, R-fastest, G-middle, B-slowest).
    let rgbaHalfData: Data
}

/// Errors produced when validating or parsing an external `.cube` 3D LUT file.
enum CubeLUTError: LocalizedError {
    case unreadableFile
    case emptyFile
    case unsupported1DLUT
    case missing3DSize
    case unsupportedSize(Int)
    case invalidDomain
    case invalidSyntax(line: Int)
    case sampleCountMismatch(expected: Int, actual: Int)

    var errorDescription: String? {
        switch self {
        case .unreadableFile:
            return "无法读取所选 .cube 文件，请重试"
        case .emptyFile:
            return "所选 .cube 文件为空"
        case .unsupported1DLUT:
            return "暂仅支持 3D .cube LUT，不支持 1D LUT"
        case .missing3DSize:
            return "文件缺少 LUT_3D_SIZE 定义，无法识别为标准 3D LUT"
        case .unsupportedSize(let n):
            return "不支持的 3D LUT 尺寸（\(n)），支持 2~65 阶"
        case .invalidDomain:
            return "LUT 域值范围（DOMAIN_MIN / DOMAIN_MAX）无效"
        case .invalidSyntax(let line):
            return "第 \(line) 行数据格式错误，请确认是标准 .cube 文本"
        case .sampleCountMismatch(let expected, let actual):
            return "LUT 色值数量不完整（需要 \(expected) 组，实际 \(actual) 组）"
        }
    }
}

/// Standards-compliant Adobe / Iridas `.cube` 3D LUT text parser with strict bounds checks
/// to prevent malformed input or excessive memory usage.
enum CubeLUTParser {
    static let minSupportedSize = 2
    static let maxSupportedSize = 65

    static func parse(fileURL: URL) throws -> ParsedCubeLUT {
        guard let data = try? Data(contentsOf: fileURL) else {
            throw CubeLUTError.unreadableFile
        }
        let fallbackName = fileURL.deletingPathExtension().lastPathComponent
        return try parse(data: data, fallbackName: fallbackName)
    }

    static func parse(data: Data, fallbackName: String) throws -> ParsedCubeLUT {
        guard !data.isEmpty else {
            throw CubeLUTError.emptyFile
        }
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii) else {
            throw CubeLUTError.unreadableFile
        }

        var parsedTitle: String?
        var lut3DSize: Int?
        var has1DSize = false
        var domainMin = SIMD3<Float>(0.0, 0.0, 0.0)
        var domainMax = SIMD3<Float>(1.0, 1.0, 1.0)

        // Pre-allocated once LUT_3D_SIZE is parsed
        var halfBuffer: [UInt16] = []
        var sampleCount = 0
        var expectedCount = 0
        let oneHalf = floatToHalf(1.0)

        var lineNumber = 0
        for rawLine in text.split(whereSeparator: \.isNewline) {
            lineNumber += 1

            // Strip inline or full-line '#' comments
            let uncommented: Substring
            if let hashIdx = rawLine.firstIndex(of: "#") {
                uncommented = rawLine[..<hashIdx]
            } else {
                uncommented = rawLine
            }

            let trimmed = uncommented.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                continue
            }

            let upperPrefix = trimmed.prefix(16).uppercased()

            if upperPrefix.hasPrefix("TITLE") {
                let rest = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                let unquoted = rest.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if !unquoted.isEmpty {
                    parsedTitle = unquoted
                }
                continue
            }

            if upperPrefix.hasPrefix("LUT_3D_SIZE") {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                guard parts.count >= 2, let n = Int(parts[1]) else {
                    throw CubeLUTError.invalidSyntax(line: lineNumber)
                }
                guard n >= minSupportedSize && n <= maxSupportedSize else {
                    throw CubeLUTError.unsupportedSize(n)
                }
                lut3DSize = n
                expectedCount = n * n * n
                halfBuffer.reserveCapacity(expectedCount * 4)
                continue
            }

            if upperPrefix.hasPrefix("LUT_1D_SIZE") {
                has1DSize = true
                continue
            }

            if upperPrefix.hasPrefix("DOMAIN_MIN") {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                guard parts.count >= 4,
                      let r = Float(parts[1]),
                      let g = Float(parts[2]),
                      let b = Float(parts[3]),
                      r.isFinite && g.isFinite && b.isFinite else {
                    throw CubeLUTError.invalidDomain
                }
                domainMin = SIMD3<Float>(r, g, b)
                continue
            }

            if upperPrefix.hasPrefix("DOMAIN_MAX") {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                guard parts.count >= 4,
                      let r = Float(parts[1]),
                      let g = Float(parts[2]),
                      let b = Float(parts[3]),
                      r.isFinite && g.isFinite && b.isFinite else {
                    throw CubeLUTError.invalidDomain
                }
                domainMax = SIMD3<Float>(r, g, b)
                continue
            }

            // Skip optional non-numeric header keywords (e.g., LUT_3D_INPUT_RANGE, SHAPER, etc.)
            if let firstChar = trimmed.first, firstChar.isLetter {
                continue
            }

            // Parse R G B float triplet
            let parts = trimmed.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 3,
                  let r = Float(parts[0]),
                  let g = Float(parts[1]),
                  let b = Float(parts[2]),
                  r.isFinite && g.isFinite && b.isFinite else {
                throw CubeLUTError.invalidSyntax(line: lineNumber)
            }

            // Guard against oversized malformed files lacking LUT_3D_SIZE
            if sampleCount >= maxSupportedSize * maxSupportedSize * maxSupportedSize {
                throw CubeLUTError.unsupportedSize(maxSupportedSize + 1)
            }

            halfBuffer.append(floatToHalf(r))
            halfBuffer.append(floatToHalf(g))
            halfBuffer.append(floatToHalf(b))
            halfBuffer.append(oneHalf)
            sampleCount += 1
        }

        guard let size = lut3DSize else {
            if has1DSize {
                throw CubeLUTError.unsupported1DLUT
            }
            throw CubeLUTError.missing3DSize
        }

        guard domainMax.x > domainMin.x + 1e-5 &&
              domainMax.y > domainMin.y + 1e-5 &&
              domainMax.z > domainMin.z + 1e-5 else {
            throw CubeLUTError.invalidDomain
        }

        expectedCount = size * size * size
        guard sampleCount == expectedCount else {
            throw CubeLUTError.sampleCountMismatch(expected: expectedCount, actual: sampleCount)
        }

        let cleanTitle = sanitizeTitle(parsedTitle ?? fallbackName)
        let rgbaData = halfBuffer.withUnsafeBufferPointer { ptr in
            Data(buffer: ptr)
        }

        return ParsedCubeLUT(
            title: cleanTitle,
            size: size,
            domainMin: domainMin,
            domainMax: domainMax,
            rgbaHalfData: rgbaData
        )
    }

    private static func sanitizeTitle(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty {
            return "Custom LUT"
        }
        return String(cleaned.prefix(24))
    }

    /// Portable IEEE-754 binary32 -> binary16 (half-float) converter for `.rgba16Float` Metal uploads.
    private static func floatToHalf(_ value: Float) -> UInt16 {
        let bits = value.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        var exp = Int((bits >> 23) & 0xFF) - 127 + 15
        let mantissa = bits & 0x007FFFFF

        if exp <= 0 {
            if exp < -10 {
                return sign
            }
            let shifted = (mantissa | 0x00800000) >> UInt32(1 - exp + 13)
            return sign | UInt16(shifted)
        } else if exp >= 31 {
            // Clamp huge/infinite values safely to max finite half (65504)
            return sign | 0x7BFF
        }

        // Round to nearest even
        let rounded = (mantissa + 0x00001000) >> 13
        if rounded == 0x0400 {
            exp += 1
            if exp >= 31 {
                return sign | 0x7BFF
            }
            return sign | UInt16(exp << 10)
        }
        return sign | UInt16(exp << 10) | UInt16(rounded & 0x03FF)
    }
}
