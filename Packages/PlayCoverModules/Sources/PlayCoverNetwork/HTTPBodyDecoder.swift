import Compression
import Foundation
import zlib

public struct DecodedHTTPBody: Equatable, Sendable {
    public let data: Data
    public let appliedEncodings: [String]
    public let outputTruncated: Bool
    public let decodingFailed: Bool

    public init(
        data: Data,
        appliedEncodings: [String] = [],
        outputTruncated: Bool = false,
        decodingFailed: Bool = false
    ) {
        self.data = data
        self.appliedEncodings = appliedEncodings
        self.outputTruncated = outputTruncated
        self.decodingFailed = decodingFailed
    }
}

public struct FormattedHTTPBody: Equatable, Sendable {
    public let text: String
    public let isHex: Bool
    public let decoded: DecodedHTTPBody

    public init(text: String, isHex: Bool, decoded: DecodedHTTPBody) {
        self.text = text
        self.isHex = isHex
        self.decoded = decoded
    }
}

public enum HTTPBodyDecoder {
    public static let defaultMaxDecodedBytes = 4 * 1024 * 1024

    public static func headerValue(named lowerName: String, in headers: [String: String]) -> String? {
        for (key, value) in headers where key.lowercased() == lowerName {
            return value
        }
        return nil
    }

    public static func decode(
        _ rawData: Data,
        headers: [String: String],
        maxOutputBytes: Int = defaultMaxDecodedBytes
    ) -> DecodedHTTPBody {
        guard !rawData.isEmpty else {
            return DecodedHTTPBody(data: rawData)
        }
        let budget = max(1024, maxOutputBytes)
        let rawEncoding = headerValue(named: "content-encoding", in: headers) ?? ""
        let encodings = rawEncoding
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && $0 != "identity" }

        if encodings.isEmpty {
            if hasGzipMagic(rawData),
               let result = decompressZlib(rawData, windowBits: 16 + MAX_WBITS, maxOutputBytes: budget) {
                return DecodedHTTPBody(
                    data: result.data,
                    appliedEncodings: ["gzip"],
                    outputTruncated: result.truncated,
                    decodingFailed: false
                )
            }
            return DecodedHTTPBody(data: rawData)
        }

        var current = rawData
        var applied: [String] = []
        var anyTruncated = false

        for encoding in encodings.reversed() {
            let decompressed: (data: Data, truncated: Bool)?
            switch encoding {
            case "gzip", "x-gzip":
                decompressed = decompressZlib(current, windowBits: 16 + MAX_WBITS, maxOutputBytes: budget)
            case "deflate":
                decompressed = decompressZlib(current, windowBits: MAX_WBITS, maxOutputBytes: budget)
                    ?? decompressZlib(current, windowBits: -MAX_WBITS, maxOutputBytes: budget)
            case "br":
                decompressed = decompressBrotli(current, maxOutputBytes: budget)
            default:
                decompressed = nil
            }

            guard let output = decompressed else {
                return DecodedHTTPBody(
                    data: current,
                    appliedEncodings: applied,
                    outputTruncated: anyTruncated,
                    decodingFailed: true
                )
            }
            current = output.data
            applied.append(encoding)
            if output.truncated {
                anyTruncated = true
                break
            }
        }

        return DecodedHTTPBody(
            data: current,
            appliedEncodings: applied,
            outputTruncated: anyTruncated,
            decodingFailed: false
        )
    }

    public static func decodeText(_ data: Data, contentType: String?) -> String? {
        guard !data.isEmpty else { return "" }
        var candidate: String?
        if let charset = parseCharset(from: contentType) {
            let cfEnc = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            if cfEnc != kCFStringEncodingInvalidId {
                let nsEnc = CFStringConvertEncodingToNSStringEncoding(cfEnc)
                candidate = String(data: data, encoding: String.Encoding(rawValue: nsEnc))
            }
        }
        if candidate == nil {
            candidate = String(data: data, encoding: .utf8)
        }
        guard let text = candidate else { return nil }
        return looksLikeReadableText(text, contentType: contentType) ? text : nil
    }

    public static func formatDisplayText(
        _ rawData: Data,
        headers: [String: String],
        maxOutputBytes: Int = defaultMaxDecodedBytes
    ) -> FormattedHTTPBody {
        let decoded = decode(rawData, headers: headers, maxOutputBytes: maxOutputBytes)
        if !decoded.data.isEmpty,
           let jsonObj = try? JSONSerialization.jsonObject(with: decoded.data),
           let pretty = try? JSONSerialization.data(
               withJSONObject: jsonObj,
               options: [.prettyPrinted, .sortedKeys]
           ),
           let jsonStr = String(data: pretty, encoding: .utf8) {
            return FormattedHTTPBody(text: jsonStr, isHex: false, decoded: decoded)
        }
        let contentType = headerValue(named: "content-type", in: headers)
        if let text = decodeText(decoded.data, contentType: contentType) {
            return FormattedHTTPBody(text: text, isHex: false, decoded: decoded)
        }
        return FormattedHTTPBody(
            text: hexString(for: decoded.data),
            isHex: true,
            decoded: decoded
        )
    }

    private static let hexDigits: [UInt8] = Array("0123456789ABCDEF".utf8)

    public static func hexString(for data: Data, maxBytes: Int = 4096) -> String {
        let slice = data.prefix(maxBytes)
        let count = slice.count
        guard count > 0 else { return "" }
        var out = [UInt8](repeating: 0x20, count: count * 3 - 1)
        slice.withUnsafeBytes { rawBuf in
            guard let src = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            out.withUnsafeMutableBufferPointer { dstBuf in
                guard let dst = dstBuf.baseAddress else { return }
                var outIdx = 0
                for idx in 0..<count {
                    let b = src[idx]
                    dst[outIdx] = hexDigits[Int(b >> 4)]
                    dst[outIdx + 1] = hexDigits[Int(b & 0x0F)]
                    outIdx += 3
                }
            }
        }
        return String(bytes: out, encoding: .utf8) ?? ""
    }

    private static func hasGzipMagic(_ data: Data) -> Bool {
        data.count >= 3 &&
            data[data.startIndex] == 0x1F &&
            data[data.startIndex + 1] == 0x8B &&
            data[data.startIndex + 2] == 0x08
    }

    private static func decompressZlib(
        _ input: Data,
        windowBits: Int32,
        maxOutputBytes: Int
    ) -> (data: Data, truncated: Bool)? {
        guard !input.isEmpty else { return nil }
        return input.withUnsafeBytes { rawBuf -> (Data, Bool)? in
            guard let base = rawBuf.bindMemory(to: Bytef.self).baseAddress else { return nil }
            var stream = z_stream()
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(min(rawBuf.count, Int(uInt.max)))
            guard inflateInit2_(&stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                return nil
            }
            defer { inflateEnd(&stream) }

            let chunkSize = 65_536
            let dstBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
            defer { dstBuf.deallocate() }

            var output = Data()
            var endedAny = false
            var truncated = false
            let allowMultiMember = windowBits > MAX_WBITS

            while true {
                stream.next_out = dstBuf
                stream.avail_out = uInt(chunkSize)
                let rc = inflate(&stream, Z_NO_FLUSH)
                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    let remaining = max(0, maxOutputBytes - output.count)
                    if produced > remaining {
                        if remaining > 0 {
                            output.append(dstBuf, count: remaining)
                        }
                        truncated = true
                        break
                    }
                    output.append(dstBuf, count: produced)
                }
                if rc == Z_STREAM_END {
                    endedAny = true
                    if !allowMultiMember || stream.avail_in == 0 {
                        break
                    }
                    guard inflateReset(&stream) == Z_OK else {
                        truncated = true
                        break
                    }
                } else if rc == Z_OK || rc == Z_BUF_ERROR {
                    if produced == 0 && stream.avail_in == 0 {
                        truncated = true
                        break
                    }
                } else {
                    if !endedAny && output.isEmpty {
                        return nil
                    }
                    truncated = true
                    break
                }
            }
            if output.isEmpty && !endedAny {
                return nil
            }
            return (output, truncated)
        }
    }

    private static func decompressBrotli(_ input: Data, maxOutputBytes: Int) -> (data: Data, truncated: Bool)? {
        guard !input.isEmpty else { return nil }
        return input.withUnsafeBytes { rawBuf -> (Data, Bool)? in
            guard let baseAddr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let scratchSize = 65_536
            let dstBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: scratchSize)
            defer { dstBuf.deallocate() }

            var stream = compression_stream(
                dst_ptr: dstBuf, dst_size: scratchSize, src_ptr: baseAddr, src_size: rawBuf.count, state: nil
            )
            guard compression_stream_init(
                &stream, COMPRESSION_STREAM_DECODE, COMPRESSION_BROTLI
            ) == COMPRESSION_STATUS_OK else { return nil }
            defer { compression_stream_destroy(&stream) }
            stream.src_ptr = baseAddr
            stream.src_size = rawBuf.count

            var output = Data()
            var ended = false
            var truncated = false
            while true {
                stream.dst_ptr = dstBuf
                stream.dst_size = scratchSize
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = scratchSize - stream.dst_size
                if produced > 0 {
                    let remaining = maxOutputBytes - output.count
                    if produced >= remaining {
                        if remaining > 0 { output.append(dstBuf, count: remaining) }
                        if status != COMPRESSION_STATUS_END || produced > remaining {
                            truncated = true
                        } else {
                            ended = true
                        }
                        break
                    }
                    output.append(dstBuf, count: produced)
                }
                if status == COMPRESSION_STATUS_END {
                    ended = true
                    break
                } else if status == COMPRESSION_STATUS_ERROR {
                    return output.isEmpty ? nil : (output, true)
                } else if produced == 0 && stream.src_size == 0 {
                    if !output.isEmpty { truncated = true }
                    break
                }
            }
            return (ended || !output.isEmpty) ? (output, truncated) : nil
        }
    }

    private static func parseCharset(from contentType: String?) -> String? {
        guard let contentType else { return nil }
        for param in contentType.split(separator: ";").dropFirst() {
            let trimmed = param.trimmingCharacters(in: .whitespacesAndNewlines)
            if let eq = trimmed.firstIndex(of: "=") {
                let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
                if key == "charset" {
                    var val = trimmed[trimmed.index(after: eq)...]
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if val.hasPrefix("\""), val.hasSuffix("\""), val.count >= 2 {
                        val = String(val.dropFirst().dropLast())
                    }
                    return val.isEmpty ? nil : val
                }
            }
        }
        return nil
    }

    private static func looksLikeReadableText(_ text: String, contentType: String?) -> Bool {
        if text.unicodeScalars.contains("\0") {
            return false
        }
        let lowerCT = contentType?.lowercased() ?? ""
        let explicitlyText = lowerCT.contains("text/") ||
            lowerCT.contains("json") ||
            lowerCT.contains("xml") ||
            lowerCT.contains("javascript") ||
            lowerCT.contains("x-www-form-urlencoded") ||
            lowerCT.contains("graphql")
        if explicitlyText {
            return true
        }
        var total = 0
        var controlCount = 0
        for scalar in text.unicodeScalars.prefix(4096) {
            total += 1
            let v = scalar.value
            if (v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D) || v == 0x7F {
                controlCount += 1
            }
        }
        guard total > 0 else { return true }
        return controlCount * 100 <= total * 15
    }
}
