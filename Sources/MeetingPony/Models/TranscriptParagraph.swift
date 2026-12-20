import Foundation

/// Presentation only. Notes, edits and attribution continue to reference the
/// original timed sentences. Keep review, translation and jump targets separate.
struct TranscriptParagraph: Identifiable {
    let first: TranscriptSegment
    private(set) var following: [TranscriptSegment] = []
    var id: UUID { first.id }
    var last: TranscriptSegment { following.last ?? first }
    var lines: [TranscriptSegment] { [first] + following }

    static func group(_ lines: [TranscriptSegment], unidentified: Set<UUID> = [],
                      target: UUID? = nil) -> [Self] {
        var result: [Self] = []
        var size = 0
        var canAppend = false
        for line in lines {
            let ordinary = line.id != target && !line.needsReview && !line.hasTranslation &&
                !unidentified.contains(line.speakerId)
            let length = line.text.utf8.count
            if ordinary && canAppend, let previous = result.last, line.continues(previous.last),
               line.startTime - previous.last.endTime < 3, line.endTime - previous.first.startTime <= 22,
               size + length <= 420, previous.following.count < 4 {
                result[result.count - 1].following.append(line)
                size += length + 1
            } else {
                result.append(Self(first: line))
                size = length
            }
            canAppend = ordinary
        }
        return result
    }

    /// AppKit hit testing returns a UTF-16 offset. Keep that coordinate system
    /// when resolving a click inside a paragraph with composed characters.
    func sentence(at offset: Int) -> (line: TranscriptSegment, offset: Int) {
        var remaining = max(0, offset)
        for line in lines {
            let length = line.text.utf16.count
            if remaining <= length { return (line, remaining) }
            remaining -= length + 1
        }
        return (last, last.text.utf16.count)
    }
}
