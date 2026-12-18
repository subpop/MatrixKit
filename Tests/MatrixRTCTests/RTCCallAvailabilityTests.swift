import Foundation
import Testing
import MatrixKit
@testable import MatrixRTC

/// Server support, MatrixRTC permissions, and call availability.
@Suite("RTCCallAvailability")
struct RTCCallAvailabilityTests {
    static let alice = UserId(unchecked: "@alice:x")
    static let creator = UserId(unchecked: "@creator:x")

    // MARK: - Server support

    static let allFlags = Dictionary(uniqueKeysWithValues: RTCServerSupport.requiredFlags.map { ($0, true) })
    static let delayed = ServerCapabilities(
        delayedEvents: DelayedEventsCapability(maxDelayMs: 86_400_000, maxScheduled: 10))

    @Test("Stable flags and delayed events are all required", arguments: [
        (allFlags, true, true),
        (allFlags, false, false),
        (allFlags.merging(["org.matrix.msc4195.stable": false]) { $1 }, true, false),
        (allFlags.filter { $0.key != "org.matrix.msc4140.stable" }, true, false),
        // Stable MatrixRTC without sticky events: memberships never stick.
        (allFlags.filter { $0.key != "org.matrix.msc4354" }, true, false),
        ([String: Bool](), true, false),
    ])
    func serverSupport(_ flags: [String: Bool], _ delayedEnabled: Bool, _ expected: Bool) {
        let versions = ServerVersions(versions: ["v1.19"], unstableFeatures: flags)
        let caps = delayedEnabled ? Self.delayed : ServerCapabilities()
        #expect(RTCServerSupport.isSupported(versions: versions, capabilities: caps) == expected)
    }

    @Test("Unknown versions or capabilities are unsupported")
    func serverSupportUnknown() {
        let versions = ServerVersions(versions: ["v1.19"], unstableFeatures: Self.allFlags)
        #expect(!RTCServerSupport.isSupported(versions: nil, capabilities: Self.delayed))
        #expect(!RTCServerSupport.isSupported(versions: versions, capabilities: nil))
    }

    // MARK: - Permissions

    struct PermissionCase: Sendable, CustomTestStringConvertible {
        var name: String
        var user: UserId
        var powerLevels: [String: AnyCodable]?
        var roomVersion: String
        var additionalCreators: [String]
        var canOpen: Bool
        var canJoin: Bool
        var testDescription: String { name }
    }

    static let permissionCases: [PermissionCase] = [
        PermissionCase(
            name: "ordinary member under default levels", user: alice,
            powerLevels: ["users": .object([:])], roomVersion: "11", additionalCreators: [],
            canOpen: false, canJoin: true),
        PermissionCase(
            name: "moderator at state_default", user: alice,
            powerLevels: ["users": .object([alice.value: .int(50)])], roomVersion: "11",
            additionalCreators: [], canOpen: true, canJoin: true),
        PermissionCase(
            name: "explicit m.rtc.slot level", user: alice,
            powerLevels: ["users": .object([alice.value: .int(10)]),
                          "events": .object(["m.rtc.slot": .int(10)])],
            roomVersion: "11", additionalCreators: [], canOpen: true, canJoin: true),
        PermissionCase(
            name: "m.rtc.member restricted above the user", user: alice,
            powerLevels: ["events": .object(["m.rtc.member": .int(20)])],
            roomVersion: "11", additionalCreators: [], canOpen: false, canJoin: false),
        PermissionCase(
            name: "no power levels: others at 0 with state_default 0", user: alice,
            powerLevels: nil, roomVersion: "11", additionalCreators: [],
            canOpen: true, canJoin: true),
        PermissionCase(
            name: "room v12 creator ignores power levels", user: creator,
            powerLevels: ["state_default": .int(100)], roomVersion: "12", additionalCreators: [],
            canOpen: true, canJoin: true),
        PermissionCase(
            name: "room v12 additional creator", user: alice,
            powerLevels: ["state_default": .int(100)], roomVersion: "12",
            additionalCreators: [alice.value], canOpen: true, canJoin: true),
        PermissionCase(
            name: "pre-v12 creator uses their power level", user: creator,
            powerLevels: ["state_default": .int(100), "users": .object([creator.value: .int(50)])],
            roomVersion: "11", additionalCreators: [], canOpen: false, canJoin: true),
    ]

    @Test("Slot and membership permissions follow power levels", arguments: permissionCases)
    func permissions(_ c: PermissionCase) {
        let create: [String: AnyCodable] = [
            "room_version": .string(c.roomVersion),
            "additional_creators": .array(c.additionalCreators.map(AnyCodable.string)),
        ]
        #expect(RTCPermissions.canOpenSlot(
            c.user, powerLevels: c.powerLevels, createSender: Self.creator,
            createContent: create) == c.canOpen)
        #expect(RTCPermissions.canJoin(
            c.user, powerLevels: c.powerLevels, createSender: Self.creator,
            createContent: create) == c.canJoin)
    }

    // MARK: - Availability

    struct AvailabilityCase: Sendable, CustomTestStringConvertible {
        var name: String
        var supported: Bool
        var slot: RTCSlot?
        var encrypted: Bool
        var canOpen: Bool
        var canJoin: Bool
        var expected: RTCCallAvailability
        var testDescription: String { name }
    }

    static let closed = RTCSlot(
        slotId: CallApplication.slotId, status: .closed, application: nil, encryption: nil)

    static let availabilityCases: [AvailabilityCase] = [
        AvailabilityCase(
            name: "open encrypted slot", supported: true,
            slot: CallApplication.openSlot(encryptedRoom: true), encrypted: true,
            canOpen: false, canJoin: true, expected: .available),
        AvailabilityCase(
            name: "unsupported server wins", supported: false,
            slot: CallApplication.openSlot(encryptedRoom: true), encrypted: true,
            canOpen: true, canJoin: true, expected: .serverUnsupported),
        AvailabilityCase(
            name: "no slot, admin", supported: true, slot: nil, encrypted: true,
            canOpen: true, canJoin: true, expected: .slotClosed(canOpen: true)),
        AvailabilityCase(
            name: "closed slot, member", supported: true, slot: closed, encrypted: true,
            canOpen: false, canJoin: true, expected: .slotClosed(canOpen: false)),
        AvailabilityCase(
            name: "room became encrypted under an unencrypted slot", supported: true,
            slot: CallApplication.openSlot(encryptedRoom: false), encrypted: true,
            canOpen: true, canJoin: true, expected: .slotMisconfigured(canFix: true)),
        AvailabilityCase(
            name: "member events restricted", supported: true,
            slot: CallApplication.openSlot(encryptedRoom: false), encrypted: false,
            canOpen: false, canJoin: false, expected: .notPermitted),
    ]

    @Test("Availability explains why a call cannot start", arguments: availabilityCases)
    func availability(_ c: AvailabilityCase) {
        #expect(RTCCallAvailability.evaluate(
            serverSupported: c.supported, slot: c.slot, roomIsEncrypted: c.encrypted,
            canOpenSlot: c.canOpen, canJoin: c.canJoin) == c.expected)
    }
}
