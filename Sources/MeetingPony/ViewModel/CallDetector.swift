import Foundation

/// Decides when to offer to record a call and when to offer to stop. It has no clock and calls
/// nothing: it is told who is using the microphone, what Meeting Pony is doing and the time.
struct CallDetector {
    enum Recording: Equatable {
        case idle
        /// Starting, finishing, or playing a demo or an import: nothing is offered.
        case busy
        case live
        /// A paused recording is still open, so its call can still end.
        case paused

        init(_ phase: RecordingPhase) {
            switch phase {
            case .idle: self = .idle
            case .recording(.liveCall): self = .live
            case .paused(.liveCall): self = .paused
            case .starting, .finalizing, .recording, .paused: self = .busy
            }
        }

        fileprivate var isOpen: Bool { self == .live || self == .paused }
    }

    enum Prompt: Equatable {
        case record(CallApp)
        case callEnded(CallApp)
    }

    /// Shorter use of the microphone isn't a call.
    static let settleTime: TimeInterval = 3
    /// How long the offer to record stays up.
    static let promptTime: TimeInterval = 20
    /// An app that has been off the microphone this long is on a new call when it comes back.
    static let newCallGap: TimeInterval = 60
    /// How long an app must be off the microphone before its call counts as over.
    static let endTime: TimeInterval = 10
    /// An app that takes the microphone mid-recording may only be dictating. It counts as the call after this long.
    static let joinTime: TimeInterval = 30
    /// Call apps often reopen the microphone between their preview and the call, which withdraws the
    /// offer before anyone could answer. It may come back once.
    static let maxShowings = 2

    private struct Use {
        var app: CallApp
        /// When the current stretch on the microphone began.
        var since: TimeInterval
        var releasedAt: TimeInterval?
        /// The offer to record was answered, ran out, or isn't needed because the call was recorded.
        var isSettled = false
        var showings = 0
        /// On the call that is being recorded.
        var isOnCall = false
        /// The recording was started for this app.
        var wasAccepted = false
        /// The offer to stop was answered for the current release.
        var endIsSettled = false
    }

    private(set) var prompt: Prompt?
    private var shownAt: TimeInterval = 0
    private var uses: [String: Use] = [:]
    private var recording = Recording.idle
    private var recordingSince: TimeInterval = 0

    /// Takes the current state and returns what to show. Calling it again changes nothing until time has passed.
    @discardableResult
    mutating func update(apps: [CallApp], silenced: Set<String> = [], recording new: Recording, now: TimeInterval) -> Prompt? {
        changeRecording(to: new, now: now)
        for id in silenced { uses[id] = nil }
        updateUses(apps.filter { !silenced.contains($0.id) }, now: now)
        if new.isOpen { followCall(now: now) }
        withdrawPrompt(now: now)
        if prompt == nil { choosePrompt(now: now) }
        return prompt
    }

    /// The user answered the prompt: `accepted` is Record or Stop. Returns false for a prompt that has already gone.
    @discardableResult
    mutating func answer(_ answered: Prompt, accepted: Bool) -> Bool {
        guard prompt == answered else { return false }
        prompt = nil
        switch answered {
        case .record(let app):
            uses[app.id]?.isSettled = true
            uses[app.id]?.isOnCall = accepted
            uses[app.id]?.wasAccepted = accepted
        case .callEnded:
            for (id, use) in uses where use.releasedAt != nil { uses[id]?.endIsSettled = true }
        }
        return true
    }

    /// When the decision could next change without any new event.
    func nextCheck(after now: TimeInterval) -> TimeInterval? {
        var times = uses.values.flatMap { use -> [TimeInterval] in
            if let releasedAt = use.releasedAt { return use.isOnCall ? [releasedAt + Self.endTime] : [] }
            return [use.since + Self.settleTime] + (recording.isOpen && !use.isOnCall ? [use.since + Self.joinTime] : [])
        }
        if case .record = prompt { times.append(shownAt + Self.promptTime) }
        return times.filter { $0 > now }.min()
    }

    // MARK: - Steps

    private mutating func changeRecording(to new: Recording, now: TimeInterval) {
        let old = recording
        recording = new
        if new.isOpen, !old.isOpen { recordingSince = now }
        if old.isOpen, !new.isOpen {
            // A call that ended with the recording is done with: the app's next one is new. An app still
            // on the microphone stays settled, because the user chose to stop recording it.
            uses = uses.filter { $0.value.releasedAt == nil }
        }
        if new == .idle, old != .idle {
            for id in uses.keys {
                uses[id]?.isOnCall = false
                uses[id]?.wasAccepted = false
                uses[id]?.endIsSettled = false
            }
        }
    }

    private mutating func updateUses(_ apps: [CallApp], now: TimeInterval) {
        for app in apps {
            guard var use = uses[app.id] else {
                uses[app.id] = Use(app: app, since: now)
                continue
            }
            guard let releasedAt = use.releasedAt else { continue }
            use.releasedAt = nil
            use.since = now
            if now >= releasedAt + Self.newCallGap {
                use.isSettled = false
                use.showings = 0
            }
            uses[app.id] = use
        }
        let current = Set(apps.map(\.id))
        for (id, use) in uses where use.releasedAt == nil && !current.contains(id) { uses[id]?.releasedAt = now }
        // Forget apps that are long gone, unless the recording is still about them.
        uses = uses.filter { _, use in
            guard let releasedAt = use.releasedAt else { return true }
            return use.isOnCall || now < releasedAt + Self.newCallGap
        }
    }

    private mutating func followCall(now: TimeInterval) {
        for (id, use) in uses where use.releasedAt == nil {
            uses[id]?.isSettled = true
            let wait = use.since <= recordingSince ? Self.settleTime : Self.joinTime
            if now >= use.since + wait { uses[id]?.isOnCall = true }
            // Back on the call, so it can end again. A blip after Keep Recording doesn't count.
            if now >= use.since + Self.settleTime { uses[id]?.endIsSettled = false }
        }
    }

    private mutating func withdrawPrompt(now: TimeInterval) {
        switch prompt {
        case .record(let app):
            guard let use = uses[app.id] else { prompt = nil; return }
            if now >= shownAt + Self.promptTime {
                uses[app.id]?.isSettled = true
                prompt = nil
            } else if use.releasedAt != nil || recording != .idle {
                if use.showings >= Self.maxShowings { uses[app.id]?.isSettled = true }
                prompt = nil
            }
        case .callEnded(let app):
            if uses[app.id].map({ callHasEnded($0, now: now) }) != true { prompt = nil }
        case nil:
            break
        }
    }

    private mutating func choosePrompt(now: TimeInterval) {
        if recording == .idle {
            let waiting = uses.values.filter { $0.releasedAt == nil && !$0.isSettled && now >= $0.since + Self.settleTime }
            guard let first = waiting.min(by: { ($0.since, $0.app.id) < ($1.since, $1.app.id) }) else { return }
            uses[first.app.id]?.showings += 1
            shownAt = now
            prompt = .record(first.app)
        } else {
            let ended = uses.values.filter { callHasEnded($0, now: now) }
            guard let last = ended.max(by: { ($0.releasedAt ?? 0, $0.app.id) < ($1.releasedAt ?? 0, $1.app.id) }) else { return }
            prompt = .callEnded(last.app)
        }
    }

    private func callHasEnded(_ use: Use, now: TimeInterval) -> Bool {
        guard recording.isOpen, use.isOnCall, !use.endIsSettled, let releasedAt = use.releasedAt,
              now >= releasedAt + Self.endTime else { return false }
        // Started by hand with several apps on the microphone, any of them could be the call, so all must be done.
        return use.wasAccepted || uses.values.allSatisfy { other in
            !other.isOnCall || other.releasedAt.map { now >= $0 + Self.endTime } == true
        }
    }
}
