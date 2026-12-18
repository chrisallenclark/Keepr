import Foundation
import Testing

@testable import Keepr

/// An in-memory stand-in for `UserDefaults`, so these tests never write to the
/// machine running them.
private final class MemoryStore: KeyValueStoring {
    private var data: [String: Data] = [:]
    private var flags: [String: Bool] = [:]

    func storedData(forKey key: String) -> Data? { data[key] }
    func storeData(_ value: Data?, forKey key: String) { data[key] = value }
    func storedFlag(forKey key: String) -> Bool { flags[key] ?? false }
    func storeFlag(_ value: Bool, forKey key: String) { flags[key] = value }
}

/// Noticing new contacts is only useful if it stays quiet the rest of the time.
/// These tests are mostly about the not-nagging half.
@Suite("New contact detection")
@MainActor
struct ContactChangeTrackerTests {

    private func contact(_ identifier: String) -> ContactSummary {
        ContactSummary(
            identifier: identifier,
            givenName: "Test",
            familyName: identifier,
            organizationName: nil,
            jobTitle: nil,
            phoneNumbers: [],
            emailAddresses: [],
            thumbnailData: nil
        )
    }

    private func contacts(_ identifiers: String...) -> [ContactSummary] {
        identifiers.map(contact)
    }

    @Test("The first look reports nothing — an address book is not a to-do list")
    func firstRunEstablishesABaseline() {
        let tracker = ContactChangeTracker(store: MemoryStore())

        let result = tracker.newContacts(in: contacts("a", "b", "c"))

        #expect(result.isEmpty)
        #expect(tracker.hasBaseline)
    }

    @Test("Contacts added after the baseline are reported")
    func laterAdditionsAreNoticed() {
        let tracker = ContactChangeTracker(store: MemoryStore())
        _ = tracker.newContacts(in: contacts("a", "b"))

        let result = tracker.newContacts(in: contacts("a", "b", "c", "d"))

        #expect(result.map(\.identifier) == ["c", "d"])
    }

    @Test("The same new contact is reported until it's answered for, then never again")
    func acknowledgingStopsTheNagging() {
        let tracker = ContactChangeTracker(store: MemoryStore())
        _ = tracker.newContacts(in: contacts("a"))

        #expect(tracker.newContacts(in: contacts("a", "b")).count == 1)
        #expect(tracker.newContacts(in: contacts("a", "b")).count == 1, "unanswered stays open")

        tracker.acknowledge(contacts("b"))

        #expect(tracker.newContacts(in: contacts("a", "b")).isEmpty)
    }

    @Test("State survives a relaunch, because it lives in the store not in memory")
    func stateIsPersisted() {
        let store = MemoryStore()
        let first = ContactChangeTracker(store: store)
        _ = first.newContacts(in: contacts("a"))

        let second = ContactChangeTracker(store: store)

        #expect(second.hasBaseline)
        #expect(second.newContacts(in: contacts("a", "b")).map(\.identifier) == ["b"])
    }

    @Test("A contact deleted and re-added counts as new again")
    func deletedContactsAreForgotten() {
        let tracker = ContactChangeTracker(store: MemoryStore())
        _ = tracker.newContacts(in: contacts("a", "b"))

        // "b" leaves the address book...
        #expect(tracker.newContacts(in: contacts("a")).isEmpty)
        // ...and comes back.
        #expect(tracker.newContacts(in: contacts("a", "b")).map(\.identifier) == ["b"])
    }

    @Test("Erasing everything re-baselines rather than leaving stale identifiers")
    func resetClearsTheBaseline() {
        let tracker = ContactChangeTracker(store: MemoryStore())
        _ = tracker.newContacts(in: contacts("a"))

        tracker.reset()

        #expect(!tracker.hasBaseline)
        #expect(tracker.newContacts(in: contacts("a", "b")).isEmpty, "the next look re-baselines")
        #expect(tracker.newContacts(in: contacts("a", "b", "c")).map(\.identifier) == ["c"])
    }

    @Test("Acknowledging nothing is not an error")
    func acknowledgingAnEmptyListIsHarmless() {
        let tracker = ContactChangeTracker(store: MemoryStore())
        _ = tracker.newContacts(in: contacts("a"))

        tracker.acknowledge([String]())

        #expect(tracker.newContacts(in: contacts("a", "b")).map(\.identifier) == ["b"])
    }

    // MARK: - When each contact turned up

    /// Contacts hands out no "date added", so the catch-up list orders itself by
    /// the moment Keepr first saw each card. That only works if the moment is
    /// written down once and never rewritten.

    @Test("Each new contact is stamped with the moment it turned up")
    func newContactsAreTimestamped() {
        var now = TestDates.now
        let tracker = ContactChangeTracker(store: MemoryStore(), clock: { now })
        _ = tracker.newContacts(in: contacts("a"))

        now = TestDates.days(3)
        _ = tracker.newContacts(in: contacts("a", "b"))

        #expect(tracker.discoveredAt("b") == TestDates.days(3))
    }

    @Test("A later look doesn't reset the clock on a contact already waiting")
    func timestampsAreNotRevised() {
        var now = TestDates.days(-5)
        let tracker = ContactChangeTracker(store: MemoryStore(), clock: { now })
        _ = tracker.newContacts(in: contacts("a"))
        _ = tracker.newContacts(in: contacts("a", "b"))
        #expect(tracker.discoveredAt("b") == TestDates.days(-5))

        now = TestDates.now
        _ = tracker.newContacts(in: contacts("a", "b"))

        #expect(tracker.discoveredAt("b") == TestDates.days(-5), "still the day it appeared")
    }

    @Test("Contacts that arrive later are stamped later, so the list can order them")
    func arrivalOrderIsRecoverable() throws {
        var now = TestDates.days(-9)
        let tracker = ContactChangeTracker(store: MemoryStore(), clock: { now })
        _ = tracker.newContacts(in: contacts("baseline"))

        now = TestDates.days(-6)
        _ = tracker.newContacts(in: contacts("baseline", "older"))

        now = TestDates.days(-2)
        _ = tracker.newContacts(in: contacts("baseline", "older", "newer"))

        let older = try #require(tracker.discoveredAt("older"))
        let newer = try #require(tracker.discoveredAt("newer"))
        #expect(newer > older)
    }

    @Test("Times survive a relaunch, like the identifiers do")
    func timestampsPersist() {
        let store = MemoryStore()
        let first = ContactChangeTracker(store: store, clock: { TestDates.now })
        _ = first.newContacts(in: contacts("a"))
        _ = first.newContacts(in: contacts("a", "b"))

        let second = ContactChangeTracker(store: store, clock: { TestDates.days(5) })

        #expect(second.discoveredAt("b") == TestDates.now)
    }

    @Test("A contact that's been dealt with stops being tracked")
    func acknowledgedContactsLoseTheirTimestamp() {
        let tracker = ContactChangeTracker(store: MemoryStore(), clock: { TestDates.now })
        _ = tracker.newContacts(in: contacts("a"))
        _ = tracker.newContacts(in: contacts("a", "b"))
        #expect(tracker.discoveredAt("b") != nil)

        tracker.acknowledge(["b"])

        #expect(tracker.discoveredAt("b") == nil)
    }

    @Test("A contact deleted from the phone stops being tracked")
    func deletedContactsLoseTheirTimestamp() {
        let tracker = ContactChangeTracker(store: MemoryStore(), clock: { TestDates.now })
        _ = tracker.newContacts(in: contacts("a"))
        _ = tracker.newContacts(in: contacts("a", "b"))
        #expect(tracker.discoveredAt("b") != nil)

        _ = tracker.newContacts(in: contacts("a"))

        #expect(tracker.discoveredAt("b") == nil)
    }

    @Test("Erasing everything forgets the times too")
    func resetClearsTimestamps() {
        let tracker = ContactChangeTracker(store: MemoryStore(), clock: { TestDates.now })
        _ = tracker.newContacts(in: contacts("a"))
        _ = tracker.newContacts(in: contacts("a", "b"))

        tracker.reset()

        #expect(tracker.discoveryDates.isEmpty)
    }
}
