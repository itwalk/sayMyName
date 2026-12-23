import Foundation

/// Recording policy limits that depend on the local engine's capabilities.
enum DictationLimits {
  /// SenseVoice needs Silero VAD for long audio; without it the ceiling stays 60 s.
  /// WhisperKit slides its own 30 s windows and handles 5 minutes natively.
  static func maximumRecordingDuration(
    engine: LocalASREngineKind, vadInstalled: Bool
  ) -> TimeInterval {
    switch engine {
    case .whisperKit: 300
    case .senseVoice: vadInstalled ? 300 : 60
    }
  }
}

/// Pure chunking + joining logic for long-audio segmented decoding. No ASR or
/// VAD dependencies, so the boundaries are unit-testable with synthetic ranges.
enum SpeechSegmenter {
  struct Chunk: Sendable, Equatable {
    let startSample: Int
    let length: Int
    /// True when this chunk continues a segment that was force-split, meaning
    /// its head may duplicate the previous chunk's tail (the overlap window).
    let followsForcedSplit: Bool

    var endSample: Int { startSample + length }
  }

  // sherpa-onnx decides speech start/end once per acceptWaveform call.
  // Feed one Silero window at a time, including the final partial window.
  static let windowSize = 512

  static func feedWindows(_ samples: [Float], accept: ([Float]) -> Void) {
    for start in stride(from: 0, to: samples.count, by: windowSize) {
      let end = min(start + windowSize, samples.count)
      var window = Array(samples[start..<end])
      if window.count < windowSize {
        window.append(contentsOf: repeatElement(0, count: windowSize - window.count))
      }
      accept(window)
    }
  }

  /// Use pauses as preferred cut points only. Quiet words missed by VAD
  /// still reach the decoder. Fall back to overlapping cuts for continuous speech.
  static func fullCoverageChunks(
    totalSamples: Int, speechRanges: [(start: Int, length: Int)],
    maxChunkSamples: Int, overlapSamples: Int
  ) -> [Chunk] {
    precondition(maxChunkSamples > overlapSamples && overlapSamples >= 0)
    let pauses = zip(speechRanges, speechRanges.dropFirst()).compactMap { a, b -> Int? in
      let end = a.start + a.length
      guard b.start > end else { return nil }
      return end + (b.start - end) / 2
    }
    if pauses.isEmpty {
      return decodeChunks(
        totalSamples: totalSamples, speechRanges: singleRange(totalSamples: totalSamples),
        maxChunkSamples: maxChunkSamples, overlapSamples: overlapSamples
      )
    }
    var pieces: [Chunk] = []
    var start = 0
    var overlapping = false
    while start < totalSamples {
      let limit = start + nextLength(
        remaining: totalSamples - start, maximum: maxChunkSamples, overlap: overlapSamples
      )
      let pause = limit == totalSamples ? nil : pauses.last {
        $0 > start + maxChunkSamples / 2 && $0 <= limit
      }
      let end = pause ?? limit
      pieces.append(Chunk(startSample: start, length: end - start, followsForcedSplit: overlapping))
      if end == totalSamples { break }
      overlapping = pause == nil
      start = overlapping ? end - overlapSamples : end
    }
    return pieces
  }

  /// Avoid handing the recognizer a final fragment containing only a fraction
  /// of a word if recording stopped just past a forced cut.
  private static func nextLength(remaining: Int, maximum: Int, overlap: Int) -> Int {
    guard remaining > maximum else { return remaining }
    let minimumTail = min(maximum / 6, maximum - overlap)
    return min(maximum, remaining - minimumTail)
  }

  /// Converts VAD speech ranges into decode chunks:
  /// - a natural speech segment at or under `maxChunkSamples` passes through whole;
  /// - longer speech is force-split into `maxChunkSamples` pieces that carry
  ///   `overlapSamples` of the previous piece, so boundary words survive the cut.
  static func decodeChunks(
    totalSamples: Int,
    speechRanges: [(start: Int, length: Int)],
    maxChunkSamples: Int,
    overlapSamples: Int
  ) -> [Chunk] {
    precondition(maxChunkSamples > overlapSamples, "overlap must be smaller than the chunk limit")
    var chunks: [Chunk] = []
    for range in speechRanges where range.length > 0 {
      let start = max(0, range.start)
      let end = min(totalSamples, range.start + range.length)
      guard end > start else { continue }

      if end - start <= maxChunkSamples {
        chunks.append(Chunk(startSample: start, length: end - start, followsForcedSplit: false))
        continue
      }

      // Forced split. The stride keeps `overlap` shared between neighbors so the
      // cut lands with context; the very first piece has no head overlap.
      var cursor = start
      while cursor < end {
        let length = nextLength(remaining: end - cursor, maximum: maxChunkSamples, overlap: overlapSamples)
        chunks.append(
          Chunk(
            startSample: cursor,
            length: length,
            followsForcedSplit: cursor > start
          )
        )
        if cursor + length == end { break }
        cursor += length - overlapSamples
      }
    }
    return chunks
  }

  /// Decode all samples when no useful pauses are available.
  static func singleRange(totalSamples: Int) -> [(start: Int, length: Int)] {
    totalSamples > 0 ? [(0, totalSamples)] : []
  }
}

/// Joins per-chunk transcripts. When a chunk followed a forced split, its head
/// may repeat the previous chunk's tail because the audio overlap window is
/// decoded twice; the longest matching suffix/prefix (2…12 characters) is
/// collapsed. Natural VAD boundaries are concatenated verbatim.
enum TranscriptJoiner {
  static func join(_ parts: [(text: String, dedup: Bool)]) -> String {
    var result = ""
    for part in parts {
      let text = part.text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty else { continue }
      if part.dedup, !result.isEmpty, let merged = mergeOverlap(tail: result, head: text) {
        result = merged
      } else if part.dedup, let mark = result.last, "。！？.?!，,".contains(mark),
        let merged = mergeOverlap(tail: String(result.dropLast()), head: text) {
        // A hard cut can introduce a false sentence ending before a repeated word.
        result = merged
      } else {
        if !result.isEmpty { result += " " }
        result += text
      }
    }
    return result
  }

  /// - Returns: the combined text with the duplicated span collapsed, or nil if
  ///   the fragments do not plausibly overlap.
  static func mergeOverlap(tail: String, head: String) -> String? {
    let maxOverlap = min(12, min(tail.count, head.count))
    guard maxOverlap >= 2 else { return nil }
    for length in stride(from: maxOverlap, through: 2, by: -1) {
      guard
        let tailSuffix = tail.suffixRange(length),
        let headPrefix = head.prefixRange(length)
      else { continue }
      // Whitespace-separated latin words must match on whole words only.
      if tailSuffix.last == " " || headPrefix.first == " " { continue }
      if tailSuffix.lowercased() == headPrefix.lowercased() {
        return tail + head.dropFirst(length)
      }
    }
    return nil
  }
}

private extension String {
  func suffixRange(_ length: Int) -> String? {
    guard count >= length else { return nil }
    return String(suffix(length))
  }

  func prefixRange(_ length: Int) -> String? {
    guard count >= length else { return nil }
    return String(prefix(length))
  }
}
