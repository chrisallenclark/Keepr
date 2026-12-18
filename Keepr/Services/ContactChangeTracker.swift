import Foundation

/// The slice of `UserDefaults` this app needs, as a protocol so the tracker can
/// be tested without touching a real defaults database.
/// Distinct method names rather than overloads: `store(nil, forKey:)` would be
/// ambiguous between a `Data?` and a `Bool` overload, and the compiler is right
/// to complain.
protocol KeyValueStoring: AnyObject {
    func storedData(forKey key: String) -> Data?
    func storeData(_ data: Data?, forKey key: String)
    func storedFlag(forKey key: String) -> Bool
    func storeFlag(_ value: Bool, forKey key: String)
}

extension UserDefaults: KeyValueStoring {
    func storedData(forKey key: String) -> Data? { data(forKey: key) }
    func storeData(_ data: Data?, forKey key: String) { set(data, forKey: key) }
    func storedFlag(forKey key: String) -> Bool { bool(forKey: key) }
    func storeFlag(_ value: Bool, forKey key: String) { set(value, forKey: key) }
}

/// Notices contacts added to the phone since Keepr last looked.
///
/// The point is the window right after you meet someone: you save their number,
/// and for about a day you still remember which bar it was and what they do. A
/// week later that's gone. So the app watches for cards it hasn't seen before
/// and asks while the answer is still available.
///
/// Two rules keep this from being annoying:
///
/// - **The first run establishes a baseline and reports nothing.** An address
///   book of 900 contacts is not 900 new people to categorize, and a screen
///   that opens by demanding 900 decisions gets closed forever.
/// - **Anything the user has answered — or waved off — is remembered as seen.**
///   The same contact is never raised twice.
///
/// Contacts gives apps no "date added", so the tracker also writes down the
/// moment it first noticed each card. That is what puts the catch-up list in
/// newest-first order. It is the time Keepr saw them, not the time the phone
/// saved them, and the two match closely in the case that matters: you save a
/// number and open the app the same day.
///
/// Only identifiers and those timestamps are stored. No names, no numbers,
/// nothing readable.
@MainActor
final class ContactChangeTracker {

    private enum Key {
        static let known = "keepr.knownContactIdentifiers"
        static let hasBaseline = "keepr.hasContactBaseline"
        static let firstSeen = "keepr.contactFirstSeen"
    }

    static let shared = ContactChangeTracker()

    private let store: KeyValueStoring
    private var known: Set<String>
    private var firstSeen: [String: Date]
    private let clock: () -> Date

    init(store: KeyValueStoring = UserDefaults.standard, clock: @escaping () -> Date = { Date() }) {
        self.store = store
        self.clock = clock
        let data = store.storedData(forKey: Key.known) ?? Data()
        self.known = (try? JSONDecoder().decode(Set<String>.self, from: data)) ?? []
        let seen = store.storedData(forKey: Key.firstSeen) ?? Data()
        self.firstSeen = (try? JSONDecoder().decode([String: Date].self, from: seen)) ?? [:]
    }

    var hasBaseline: Bool { store.storedFlag(forKey: Key.hasBaseline) }

    /// When each waiting contact was first noticed, keyed by identifier.
    ///
    /// Cards that were already here before Keepr started keeping times are
    /// absent, which sorts them last — correctly, since they are the oldest.
    var discoveryDates: [String: Date] { firstSeen }

    func discoveredAt(_ identifier: String) -> Date? { firstSeen[identifier] }

    /// Contacts that weren't there the last time Keepr looked.
    ///
    /// Also drops identifiers that have left the address book, so deleting and
    /// re-adding a contact surfaces them again — which is the right answer, and
    /// keeps the stored set from growing forever.
    func newContacts(in contacts: [ContactSummary]) -> [ContactSummary] {
        let current = Set(contacts.map(\.identifier))

        guard hasBaseline else {
            record(current)
            store.storeFlag(true, forKey: Key.hasBaseline)
            return []
        }

        let unseen = contacts.filter { !known.contains($0.identifier) }
        let pruned = known.intersection(current)
        if pruned != known { record(pruned) }
        stamp(unseen.map(\.identifier), keeping: current)
        return unseen
    }

    /// Marks contacts as dealt with, whether they were categorized or waved off.
    func acknowledge(_ identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        record(known.union(identifiers))
        forget(identifiers)
    }

    func acknowledge(_ contacts: [ContactSummary]) {
        acknowledge(contacts.map(\.identifier))
    }

    /// Forgets everything, so the next pass re-baselines. Used by Erase All Data —
    /// leaving a stale identifier set behind after a wipe would mean a newly
    /// re-added contact was silently treated as old.
    func reset() {
        known = []
        firstSeen = [:]
        store.storeData(nil, forKey: Key.known)
        store.storeData(nil, forKey: Key.firstSeen)
        store.storeFlag(false, forKey: Key.hasBaseline)
    }

    private func record(_ identifiers: Set<String>) {
        known = identifiers
        store.storeData(try? JSONEncoder().encode(identifiers), forKey: Key.known)
    }

    /// Notes the time an identifier was first seen and never revises it: a
    /// contact that stays in the queue over several looks keeps the moment it
    /// actually turned up, not the moment of the most recent glance.
    private func stamp(_ identifiers: [String], keeping current: Set<String>) {
        let now = clock()
        var updated = firstSeen.filter { current.contains($0.key) }
        for identifier in identifiers where updated[identifier] == nil {
            updated[identifier] = now
        }
        guard updated != firstSeen else { return }
        recordFirstSeen(updated)
    }

    private func forget(_ identifiers: [String]) {
        var updated = firstSeen
        for identifier in identifiers { updated.removeValue(forKey: identifier) }
        guard updated != firstSeen else { return }
        recordFirstSeen(updated)
    }

    private func recordFirstSeen(_ dates: [String: Date]) {
        firstSeen = dates
        store.storeData(try? JSONEncoder().encode(dates), forKey: Key.firstSeen)
    }
}
