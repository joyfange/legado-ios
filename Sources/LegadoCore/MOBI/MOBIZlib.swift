// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at https://mozilla.org/MPL/2.0/.
// Ported from Yuedu-reader (https://github.com/CHANG-JUI-LIN/Yuedu-reader), Modules/Core/ReaderCore/Customization/GzipDecoder.swift
// (zlib part only, renamed MOBIZlib); adapted for 墨卷 (Legado iOS). See THIRD_PARTY_NOTICES.md.

import Compression
import Foundation

enum MOBIZlibError: Error, Equatable {
    case truncated
    case corrupt
    case tooLarge(maximum: Int)
    case notZlib
    case presetDictionary
    case checksumMismatch
}

/// RFC 1950 zlib streams, as KF8 files store fonts. The Compression framework only
/// inflates raw DEFLATE, so the header and trailer are read here.
enum MOBIZlib {
    /// An RFC 1950 stream: a two-byte header, DEFLATE data, and the Adler-32 of
    /// the output, which is checked.
    static func decompressZlib(_ data: Data, maximumBytes: Int) throws -> Data {
        let bytes = [UInt8](data)
        guard bytes.count >= 6, bytes[0] & 0x0F == 8, (Int(bytes[0]) << 8 | Int(bytes[1])) % 31 == 0 else {
            throw MOBIZlibError.notZlib
        }
        // A preset dictionary (FDICT) is for protocols that share one; files never do.
        guard bytes[1] & 0x20 == 0 else { throw MOBIZlibError.presetDictionary }
        let output = try inflate(Array(bytes[2 ..< bytes.count - 4]), maximumBytes: maximumBytes)
        let expected = bytes[(bytes.count - 4)...].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard adler32(output) == expected else { throw MOBIZlibError.checksumMismatch }
        return output
    }

    private static func adler32(_ data: Data) -> UInt32 {
        var a: UInt32 = 1
        var b: UInt32 = 0
        // 5552 bytes is the most that can be summed before the 32-bit sums overflow.
        for start in stride(from: data.startIndex, to: data.endIndex, by: 5552) {
            for byte in data[start ..< min(start + 5552, data.endIndex)] {
                a += UInt32(byte)
                b += a
            }
            a %= 65521
            b %= 65521
        }
        return b << 16 | a
    }

    /// Raw DEFLATE (`COMPRESSION_ZLIB` is headerless), or another of the Compression
    /// framework's formats, streamed so a hostile member stops at `maximumBytes` instead of
    /// expanding in full first.
    private static func inflate(
        _ input: [UInt8], maximumBytes: Int, algorithm: compression_algorithm = COMPRESSION_ZLIB
    ) throws -> Data {
        let chunk = 64 * 1_024
        let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { destination.deallocate() }
        let placeholder = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { placeholder.deallocate() }
        var stream = compression_stream(
            dst_ptr: placeholder, dst_size: 0, src_ptr: placeholder, src_size: 0, state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, algorithm)
            == COMPRESSION_STATUS_OK else { throw MOBIZlibError.corrupt }
        defer { compression_stream_destroy(&stream) }

        var output = Data()
        return try input.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { throw MOBIZlibError.truncated }
            stream.src_ptr = base
            stream.src_size = source.count
            while true {
                stream.dst_ptr = destination
                stream.dst_size = chunk
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                output.append(destination, count: chunk - stream.dst_size)
                guard output.count <= maximumBytes else {
                    throw MOBIZlibError.tooLarge(maximum: maximumBytes)
                }
                switch status {
                case COMPRESSION_STATUS_END: return output
                case COMPRESSION_STATUS_OK:
                    // No progress with input left means the stream is cut short.
                    if stream.src_size == 0, stream.dst_size == chunk { throw MOBIZlibError.truncated }
                default: throw MOBIZlibError.corrupt
                }
            }
        }
    }
}
