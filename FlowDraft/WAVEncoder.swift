//
//  WAVEncoder.swift
//  FlowDraft
//
//  Stateless helpers that wrap 16-bit mono PCM samples in a canonical 44-byte
//  RIFF/WAVE container (what Groq's /audio/transcriptions endpoint expects), plus
//  a small RMS helper for the silence gate.
//

import Foundation

enum WAVEncoder {

    /// Wrap little-endian 16-bit PCM samples in a canonical 44-byte RIFF/WAVE
    /// container. Defaults to mono, which is what we feed Whisper.
    ///
    /// Header layout (all multi-byte fields little-endian):
    ///   "RIFF" | chunkSize(36+data) | "WAVE"
    ///   "fmt " | 16 | audioFormat(1=PCM) | channels | sampleRate
    ///         | byteRate(sampleRate*blockAlign) | blockAlign(channels*bits/8) | bits(16)
    ///   "data" | dataSize | <pcm bytes>
    static func encode(pcm16 samples: [Int16], sampleRate: Int, channels: Int = 1) -> Data {
        let bitsPerSample = 16
        let blockAlign = channels * bitsPerSample / 8
        let byteRate = sampleRate * blockAlign
        let dataSize = samples.count * MemoryLayout<Int16>.size
        let chunkSize = 36 + dataSize

        var data = Data(capacity: 44 + dataSize)

        func appendASCII(_ s: String) { data.append(contentsOf: Array(s.utf8)) }
        func appendLE16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func appendLE32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }

        // RIFF header
        appendASCII("RIFF")
        appendLE32(UInt32(chunkSize))
        appendASCII("WAVE")

        // fmt subchunk
        appendASCII("fmt ")
        appendLE32(16)                          // PCM fmt chunk size
        appendLE16(1)                           // audioFormat: 1 = PCM
        appendLE16(UInt16(channels))
        appendLE32(UInt32(sampleRate))
        appendLE32(UInt32(byteRate))
        appendLE16(UInt16(blockAlign))
        appendLE16(UInt16(bitsPerSample))

        // data subchunk
        appendASCII("data")
        appendLE32(UInt32(dataSize))

        // Int16 is already little-endian on Apple Silicon/Intel, so copy raw bytes.
        samples.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                data.append(base.assumingMemoryBound(to: UInt8.self), count: raw.count)
            }
        }

        return data
    }

    /// Root-mean-square energy of 16-bit samples, normalized to 0...1.
    static func rms(_ samples: [Int16]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var acc = 0.0
        for s in samples {
            let f = Double(s) / 32_768.0
            acc += f * f
        }
        return Float((acc / Double(samples.count)).squareRoot())
    }
}
