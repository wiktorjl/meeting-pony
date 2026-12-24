import Foundation

extension MeetingRecord {
    private static let placeholderSpeakerPattern = #"^(you( \(mic\))?|(room )?speaker( \d+)?)$"#

    private static func isPlaceholderSpeakerLabel(_ label: String) -> Bool {
        label.isEmpty || label.range(of: placeholderSpeakerPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Old recordings only have labels. Offer unambiguous names for review, but
    /// never infer links for new, explicitly unlinked speakers or generic labels.
    mutating func resolveLegacySpeakers(profiles: [RememberedSpeaker]) {
        for index in speakers.indices where speakers[index].profileLink == nil {
            let label = speakers[index].label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !Self.isPlaceholderSpeakerLabel(label),
                  speakers.filter({ $0.label.trimmingCharacters(in: .whitespacesAndNewlines)
                      .localizedCaseInsensitiveCompare(label) == .orderedSame }).count == 1 else {
                speakers[index].profileLink = .unlinked
                continue
            }
            // A profile may be saved later, while this library is still open.
            let matches = profiles.filter { $0.name.localizedCaseInsensitiveCompare(label) == .orderedSame }
            guard matches.count == 1 else { continue }
            speakers[index].profileLink = .nameOnly(matches[0].id)
        }
    }

    /// Repairs dangling `.linked` or `.nameOnly` references whose profile ID no longer exists in
    /// the saved voice library (for example, after an interrupted profile merge or forget).
    /// Call only when the voice library loaded without error. Returns `true` if any link changed.
    @discardableResult
    mutating func repairDanglingSpeakerLinks(profiles: [RememberedSpeaker]) -> Bool {
        let validIDs = Set(profiles.map(\.id))
        var changed = false

        func repair(_ list: inout [SpeakerProfile]) {
            for index in list.indices {
                guard let linkedID = list[index].profileLink?.profileID, !validIDs.contains(linkedID) else {
                    continue
                }
                let label = list[index].label.trimmingCharacters(in: .whitespacesAndNewlines)
                if !Self.isPlaceholderSpeakerLabel(label) {
                    let matches = profiles.filter { $0.name.localizedCaseInsensitiveCompare(label) == .orderedSame }
                    if matches.count == 1 {
                        list[index].profileLink = .nameOnly(matches[0].id)
                        changed = true
                        continue
                    }
                }
                list[index].profileLink = .unlinked
                changed = true
            }
        }

        repair(&speakers)
        if var echoes = microphoneEchoes {
            repair(&echoes.speakers)
            microphoneEchoes = echoes
        }
        return changed
    }
}

/// A read-only view over the actual transcript turns. Reassignment, deletion,
/// and undo are reflected without maintaining a second copy of the transcript.
struct SpeakerHistory {
    struct Recording: Identifiable {
        let id: UUID
        let title: String
        let date: Date
        let nameOnlySpeakers: [SpeakerProfile]
        var turns: [TranscriptSegment]
    }

    private var byProfile: [UUID: [Recording]] = [:]

    init(meetings: [MeetingRecord], validProfileIDs: Set<UUID>? = nil) {
        for meeting in meetings.sorted(by: { $0.createdAt > $1.createdAt }) {
            var profiles: [UUID: UUID] = [:]
            for speaker in meeting.speakers {
                guard let profileID = speaker.profileLink?.profileID else { continue }
                if let validProfileIDs, !validProfileIDs.contains(profileID) { continue }
                profiles[speaker.id] = profileID
            }
            guard !profiles.isEmpty else { continue }
            var turns: [UUID: [TranscriptSegment]] = [:]
            for segment in meeting.segments {
                guard let profileID = profiles[segment.speakerId] else { continue }
                turns[profileID, default: []].append(segment)
            }
            for (id, segments) in turns {
                byProfile[id, default: []].append(Recording(
                    id: meeting.id, title: meeting.title, date: meeting.createdAt,
                    nameOnlySpeakers: meeting.speakers.filter { $0.profileLink == .nameOnly(id) },
                    turns: segments.sorted { $0.startTime < $1.startTime }
                ))
            }
        }
    }

    func recordings(for profileID: UUID, matching query: String = "") -> [Recording] {
        let all = byProfile[profileID] ?? []
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return all }
        return all.compactMap { recording in
            if recording.title.localizedStandardContains(term) { return recording }
            var result = recording
            result.turns = recording.turns.filter { $0.matchesSearch(term) }
            return result.turns.isEmpty ? nil : result
        }
    }
}
