import Foundation

extension MeetingRecord {
    /// Old recordings only have labels. Offer unambiguous names for review, but
    /// never infer links for new, explicitly unlinked speakers or generic labels.
    mutating func resolveLegacySpeakers(profiles: [RememberedSpeaker]) {
        for index in speakers.indices where speakers[index].profileLink == nil {
            let label = speakers[index].label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty,
                  label.range(of: #"^(you( \(mic\))?|(room )?speaker( \d+)?)$"#,
                              options: [.regularExpression, .caseInsensitive]) == nil,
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

    init(meetings: [MeetingRecord]) {
        for meeting in meetings.sorted(by: { $0.createdAt > $1.createdAt }) {
            var profiles: [UUID: UUID] = [:]
            for speaker in meeting.speakers {
                guard let profileID = speaker.profileLink?.profileID else { continue }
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
            result.turns = recording.turns.filter { $0.text.localizedStandardContains(term) }
            return result.turns.isEmpty ? nil : result
        }
    }
}
