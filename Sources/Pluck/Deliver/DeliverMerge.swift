import Foundation

/// §13.0's merge rules, shared by every sync path: M picks a copy by `(rev, at, by)`, highest first (a full tie:
/// a tombstone beats an object), and MC merges a comment's replies on top of M's winner.
protocol DeliverRevised {
    var rev: Int? { get set }
    var at: Date? { get set }
    var by: String? { get set }
}

extension Deliver.Project: DeliverRevised {}
extension Deliver.Folder: DeliverRevised {}
extension Deliver.Asset: DeliverRevised {}
extension Deliver.ShareLink: DeliverRevised {}
extension Deliver.Comment: DeliverRevised {}

enum DeliverMerge {
    /// A copy's place under rule M (an object without a rev is rev 0, from before syncing).
    struct Stamp: Comparable {
        var rev: Int, at: Date, by: String
        static func < (a: Stamp, b: Stamp) -> Bool { (a.rev, a.at, a.by) < (b.rev, b.at, b.by) }
        init(rev: Int, at: Date, by: String) { self.rev = rev; self.at = at; self.by = by }
        init(_ object: some DeliverRevised) { self.init(rev: object.rev ?? 0, at: object.at ?? .distantPast, by: object.by ?? "") }
        init(_ tombstone: Deliver.Tombstone) { self.init(rev: tombstone.rev, at: tombstone.at, by: tombstone.by) }
        /// Dates compare in whole seconds, as they're written.
        var rounded: Stamp { Stamp(rev: rev, at: Date(timeIntervalSince1970: at.timeIntervalSince1970.rounded()), by: by) }
    }

    /// Rule M: whether the incoming copy replaces the stored one (nil stored: it's new, so yes).
    static func incomingWins(stored: Stamp?, storedTombstone: Bool = false, incoming: Stamp, incomingTombstone: Bool = false) -> Bool {
        guard let stored = stored?.rounded else { return true }
        let incoming = incoming.rounded
        if incoming == stored { return incomingTombstone && !storedTombstone }
        return incoming > stored
    }

    /// Rule MC: M's winner as the base; replies = both sides' union by id, minus both sides' deleted replies.
    static func comment(stored: Deliver.Comment, incoming: Deliver.Comment) -> Deliver.Comment {
        // (A full tie is the same revision: the incoming copy, which is what a host from before revisions sends changed.)
        var base = Stamp(incoming).rounded >= Stamp(stored).rounded ? incoming : stored
        let deleted = Set((stored.deletedReplies ?? []) + (incoming.deletedReplies ?? []))
        var seen = Set<UUID>(), replies: [Deliver.Comment.Reply] = []
        // Internal stays internal: a copy that lost the flag (an older Pluck) never makes a team-only reply public.
        let hidden = Set((stored.replies + incoming.replies).filter(\.isInternal).map(\.id))
        for var reply in base.replies + stored.replies + incoming.replies where !deleted.contains(reply.id) && seen.insert(reply.id).inserted {
            if hidden.contains(reply.id) { reply.internal = true }
            replies.append(reply)
        }
        base.replies = replies.sorted { ($0.created, $0.id.uuidString) < ($1.created, $1.id.uuidString) }
        base.deletedReplies = deleted.isEmpty ? nil : deleted.sorted { $0.uuidString < $1.uuidString }
        // Text, complete and reactions each from the side that changed them last (the host's merge_comment, the same vectors).
        let other = Stamp(incoming).rounded >= Stamp(stored).rounded ? stored : incoming
        if var at = times(base), let theirs = times(other) {
            func later(_ a: Date?, _ b: Date?) -> Bool { whole(a) > whole(b) }
            if later(theirs.text, at.text) { copyText(other, to: &base); at.text = theirs.text }
            if later(theirs.completed, at.completed) { base.completed = other.completed; at.completed = theirs.completed }
            if later(theirs.reactions, at.reactions) { base.reactions = other.reactions; at.reactions = theirs.reactions }
            base.fieldAt = at
        }
        return base
    }

    private static func whole(_ date: Date?) -> Double { (date?.timeIntervalSince1970 ?? 0).rounded(.down) }
    /// `fieldAt`, when it belongs to this revision.
    private static func times(_ comment: Deliver.Comment) -> Deliver.Comment.FieldAt? { comment.fieldAt.flatMap { $0.rev != nil && $0.rev == comment.rev ? $0 : nil } }
    private static func copyText(_ from: Deliver.Comment, to: inout Deliver.Comment) {
        (to.text, to.edited, to.drawing, to.mentions) = (from.text, from.edited, from.drawing, from.mentions)
        (to.frame, to.endFrame, to.page, to.anchor) = (from.frame, from.endFrame, from.page, from.anchor)
    }
    /// Whether two copies of a comment say the same (replies and revisions aside).
    static func sameFields(_ a: Deliver.Comment, _ b: Deliver.Comment) -> Bool {
        var text = a
        copyText(b, to: &text)
        return text == a && a.completed == b.completed && (a.reactions ?? [:]) == (b.reactions ?? [:])
    }

    /// A comment changed here (its new rev and at are set): when each part last changed.
    static func stamp(_ comment: inout Deliver.Comment, before: Deliver.Comment) {
        let was = before.at ?? before.created, known = times(before)
        var text = comment
        copyText(before, to: &text)
        comment.fieldAt = .init(rev: comment.rev, text: text == comment ? known?.text ?? was : comment.at,
                                completed: before.completed == comment.completed ? known?.completed ?? was : comment.at,
                                reactions: before.reactions == comment.reactions ? known?.reactions ?? was : comment.at)
    }

    /// Two copies of an asset changed at once (the host's join_versions, the same vectors): M's winner, with the versions
    /// the other one has and it doesn't, minus what either removed. Both must carry `removedVersions`; without it the
    /// winner's versions count as before, and those that go are remembered. nil: the plain rule is enough.
    static func versions(stored: Deliver.Asset, incoming: Deliver.Asset, incomingWins: Bool) -> Deliver.Asset? {
        let win = incomingWins ? incoming : stored, lose = incomingWins ? stored : incoming
        let has = Set(win.versions.map(\.id))
        var removed = Set((win.removedVersions ?? []) + (lose.removedVersions ?? []))
        var out = win
        guard win.removedVersions != nil, lose.removedVersions != nil else {
            guard incomingWins, win.removedVersions == nil else { return nil }
            removed = removed.union(lose.versions.map(\.id)).subtracting(has)
            out.removedVersions = removed.sorted { $0.uuidString < $1.uuidString }
            return removed.isEmpty ? nil : out
        }
        var all = win.versions.filter { !removed.contains($0.id) }
        var more = lose.versions.filter { !has.contains($0.id) && !removed.contains($0.id) }
        if all.isEmpty, more.isEmpty { // an asset has at least one
            all = win.versions
            removed.subtract(has)
        }
        // The winner's order stays (the last one is current); another goes in by when it was added, under a number of its own.
        more.sort { (whole($0.added), $0.id.uuidString) < (whole($1.added), $1.id.uuidString) }
        for var version in more {
            if all.contains(where: { $0.number == version.number }) { version.number = (all.map(\.number).max() ?? 0) + 1 }
            all.insert(version, at: all.lastIndex { whole($0.added) <= whole(version.added) }.map { $0 + 1 } ?? 0)
        }
        guard all.map(\.id) != win.versions.map(\.id) || removed != Set(win.removedVersions ?? []) else { return nil }
        out.versions = all
        out.removedVersions = removed.sorted { $0.uuidString < $1.uuidString }
        // A revision above both, so every copy takes it (and all make the same one).
        out.rev = max(win.rev ?? 0, lose.rev ?? 0) + 1
        return out
    }

    /// A comment tombstone (a "deleted" entry with its rev) beats every comment with `rev ≤` its own.
    static func tombstoneBeats(_ tombstoneRev: Int, _ comment: Deliver.Comment) -> Bool { (comment.rev ?? 0) <= tombstoneRev }

    /// This Mac's id in `by` (made once).
    @MainActor static var device: String {
        let key = "reviewDeviceID"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: key)
        return id
    }

    /// The next revision of a changed object: `max(seen) + 1`, now, by this Mac.
    @MainActor static func bump<T: DeliverRevised>(_ object: inout T, by: String? = nil) {
        object.rev = (object.rev ?? 0) + 1
        object.at = Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded())
        object.by = by ?? device
    }
}
