import Foundation
import Testing
import MatrixKit
@testable import MatrixRTC

/// Stable MatrixRTC models against the MSC4143, MSC4195, and MSC4196
/// examples, including the reference implementation's pre-stable
/// spellings, which stable-only clients reject.
@Suite("RTCModels")
struct RTCModelsTests {
    private static func json(_ text: String) -> [String: AnyCodable] {
        (try? JSONDecoder().decode([String: AnyCodable].self, from: Data(text.utf8))) ?? [:]
    }

    // MARK: - Slots

    struct SlotCase: Sendable, CustomTestStringConvertible {
        var name: String
        var stateKey: String
        var content: String
        /// Expected status, or nil when the event is not a slot at all.
        var status: RTCSlot.Status?
        var joinableEncrypted: Bool
        var joinableUnencrypted: Bool
        var testDescription: String { name }
    }

    static let slotCases: [SlotCase] = [
        SlotCase(
            name: "MSC4196 open encrypted m.call slot", stateKey: "m.call#room",
            content: #"{"status":"open","application":{"type":"m.call"},"encryption":{"type":"m.per_member"}}"#,
            status: .open, joinableEncrypted: true, joinableUnencrypted: false),
        SlotCase(
            name: "open slot without encryption", stateKey: "m.call#room",
            content: #"{"status":"open","application":{"type":"m.call"}}"#,
            status: .open, joinableEncrypted: false, joinableUnencrypted: true),
        SlotCase(
            name: "unknown encryption type", stateKey: "m.call#room",
            content: #"{"status":"open","application":{"type":"m.call"},"encryption":{"type":"m.future"}}"#,
            status: .open, joinableEncrypted: false, joinableUnencrypted: false),
        SlotCase(
            name: "explicitly closed", stateKey: "m.call#room",
            content: #"{"status":"closed","application":{"type":"m.call"}}"#,
            status: .closed, joinableEncrypted: false, joinableUnencrypted: false),
        SlotCase(
            name: "open without an application is closed", stateKey: "m.call#room",
            content: #"{"status":"open"}"#,
            status: .closed, joinableEncrypted: false, joinableUnencrypted: false),
        SlotCase(
            name: "application misaligned with the slot ID is closed", stateKey: "m.call#room",
            content: #"{"status":"open","application":{"type":"m.other"}}"#,
            status: .closed, joinableEncrypted: false, joinableUnencrypted: false),
        SlotCase(
            name: "unknown status is closed", stateKey: "m.call#room",
            content: #"{"status":"paused","application":{"type":"m.call"}}"#,
            status: .closed, joinableEncrypted: false, joinableUnencrypted: false),
        SlotCase(
            name: "missing status is not a slot", stateKey: "m.call#room",
            content: #"{"application":{"type":"m.call"}}"#,
            status: nil, joinableEncrypted: false, joinableUnencrypted: false),
        SlotCase(
            name: "slot ID longer than 255 bytes is not a slot",
            stateKey: "m.call#" + String(repeating: "x", count: 250),
            content: #"{"status":"open","application":{"type":"m.call"}}"#,
            status: nil, joinableEncrypted: false, joinableUnencrypted: false),
    ]

    @Test("Slots resolve their effective status", arguments: slotCases)
    func slots(_ c: SlotCase) {
        let slot = RTCSlot(stateKey: c.stateKey, content: Self.json(c.content))
        #expect(slot?.status == c.status)
        #expect((slot?.isJoinable(inEncryptedRoom: true) ?? false) == c.joinableEncrypted)
        #expect((slot?.isJoinable(inEncryptedRoom: false) ?? false) == c.joinableUnencrypted)
    }

    @Test("The m.call open slot serializes as MSC4196 shows", arguments: [true, false])
    func openCallSlot(_ encrypted: Bool) {
        let slot = CallApplication.openSlot(encryptedRoom: encrypted)
        #expect(slot.slotId == "m.call#room")
        let reparsed = RTCSlot(stateKey: slot.slotId, content: slot.content)
        #expect(reparsed == slot)
        #expect(slot.isJoinable(inEncryptedRoom: encrypted))
        #expect(slot.content["encryption"] == (encrypted
            ? .object(["type": .string("m.per_member")]) : nil))
    }

    @Test("Slots parse from stored state events only")
    func slotFromEvent() {
        let content = Self.json(#"{"status":"open","application":{"type":"m.call"}}"#)
        let slot = MessageEvent(
            type: "m.rtc.slot", eventId: EventId(unchecked: "$s"),
            sender: UserId(unchecked: "@admin:x"), stateKey: "m.call#room",
            originServerTs: 1, content: content)
        #expect(RTCSlot(event: slot)?.status == .open)
        var other = slot
        other.type = "m.room.topic"
        #expect(RTCSlot(event: other) == nil)
        var noKey = slot
        noKey.stateKey = nil
        #expect(RTCSlot(event: noKey) == nil)
    }

    // MARK: - Members

    /// MSC4196's joining member example, with MSC4195 transports.
    static let joinExample = #"""
        {"slot_id":"m.call#room",
         "member":{"id":"xyzABCDEF0123","membership":"join"},
         "application":{"type":"m.call","intent":"m.audio",
                        "capabilities":["m.render_audio","m.render_video"]},
         "transports":{"published":[{"type":"m.livekit","url":"wss://livekit.alice.com"}],
                       "can_subscribe":["m.livekit"]},
         "msc4354_sticky_key":"xyzABCDEF0123"}
        """#

    @Test("The MSC4196 join example parses and round-trips")
    func joinExample() throws {
        let member = try #require(RTCMember(content: Self.json(Self.joinExample)))
        #expect(member.slotId == "m.call#room")
        #expect(member.memberId == "xyzABCDEF0123")
        #expect(member.membership == .join)
        #expect(member.transports?.canSubscribe == ["m.livekit"])
        #expect(RTCMember(content: member.content) == member)
        #expect(member.content["msc4354_sticky_key"] == .string("xyzABCDEF0123"))
        let call = try #require(member.application.flatMap(CallApplication.init))
        #expect(call.intent == .audio)
        #expect(call.supports(CallApplication.Capability.renderVideo) == true)
        #expect(call.supports(CallApplication.Capability.exposesE2EE) == false)
        let transport = try #require(member.transports?.published.first.flatMap(LiveKitTransport.init))
        #expect(transport.url.absoluteString == "wss://livekit.alice.com")
        #expect(transport.tokenServerName(sender: UserId(unchecked: "@alice:alice.com")) == "alice.com")
    }

    struct MemberCase: Sendable, CustomTestStringConvertible {
        var name: String
        var content: String
        var valid: Bool
        var testDescription: String { name }
    }

    static let memberCases: [MemberCase] = [
        MemberCase(
            name: "leave with a reason",
            content: #"{"slot_id":"m.call#room","member":{"id":"m1","membership":"leave"},"leave_reason":{"code":"delayed_leave"},"msc4354_sticky_key":"m1"}"#,
            valid: true),
        MemberCase(
            name: "sticky_key must equal member.id",
            content: #"{"slot_id":"m.call#room","member":{"id":"m1","membership":"leave"},"msc4354_sticky_key":"m2"}"#,
            valid: false),
        MemberCase(
            name: "a join needs an application",
            content: #"{"slot_id":"m.call#room","member":{"id":"m1","membership":"join"},"msc4354_sticky_key":"m1"}"#,
            valid: false),
        MemberCase(
            name: "unknown membership",
            content: #"{"slot_id":"m.call#room","member":{"id":"m1","membership":"knock"},"msc4354_sticky_key":"m1"}"#,
            valid: false),
        MemberCase(
            name: "missing slot_id",
            content: #"{"member":{"id":"m1","membership":"leave"},"msc4354_sticky_key":"m1"}"#,
            valid: false),
        MemberCase(
            name: "empty member ID",
            content: #"{"slot_id":"m.call#room","member":{"id":"","membership":"leave"},"msc4354_sticky_key":""}"#,
            valid: false),
        MemberCase(
            name: "content cleared to just the sticky key (MSC4354 map removal)",
            content: #"{"msc4354_sticky_key":"m1"}"#, valid: false),
    ]

    @Test("Member content is validated strictly", arguments: memberCases)
    func members(_ c: MemberCase) {
        #expect((RTCMember(content: Self.json(c.content)) != nil) == c.valid)
    }

    @Test("Leaving keeps the member ID and drops join-only fields")
    func leaving() throws {
        let joined = try #require(RTCMember(content: Self.json(Self.joinExample)))
        let left = joined.leaving(reason: RTCLeaveReason(code: RTCLeaveReason.Code.leave))
        #expect(left.memberId == joined.memberId)
        #expect(left.membership == .leave)
        #expect(left.application == nil && left.transports == nil)
        #expect(RTCMember(content: left.content) == left)
    }

    @Test("Malformed transport entries are skipped individually")
    func lenientTransports() throws {
        let content = Self.json(#"""
            {"slot_id":"m.call#room","member":{"id":"m1","membership":"join"},
             "application":{"type":"m.call"},
             "transports":{"published":["nope",{"url":"wss://x"},{"type":"m.livekit","url":"wss://sfu.x"}],
                           "can_subscribe":["m.livekit",7]},
             "msc4354_sticky_key":"m1"}
            """#)
        let member = try #require(RTCMember(content: content))
        #expect(member.transports?.published.map(\.type) == ["m.livekit"])
        #expect(member.transports?.canSubscribe == ["m.livekit"])
    }

    @Test("Fresh member IDs are random 128-bit hex")
    func memberIds() {
        let ids = (0..<64).map { _ in RTCMember.newMemberId() }
        #expect(Set(ids).count == ids.count)
        #expect(ids.allSatisfy { $0.count == 32 && $0.allSatisfy(\.isHexDigit) })
        let join = RTCMember.join(
            slotId: CallApplication.slotId, application: CallApplication().application,
            transports: nil)
        #expect(join.content["msc4354_sticky_key"] == .string(join.memberId))
    }

    // MARK: - m.call and m.livekit

    struct IntentCase: Sendable, CustomTestStringConvertible {
        var name: String
        var application: String
        var intent: CallApplication.Intent?
        var capabilities: Set<String>?
        var testDescription: String { name }
    }

    static let intentCases: [IntentCase] = [
        IntentCase(
            name: "video intent", application: #"{"type":"m.call","intent":"m.video"}"#,
            intent: .video, capabilities: nil),
        IntentCase(
            name: "reference-implementation m.call.intent is not stable",
            application: #"{"type":"m.call","m.call.intent":"audio"}"#,
            intent: nil, capabilities: nil),
        IntentCase(
            name: "unprefixed intent value is not stable",
            application: #"{"type":"m.call","intent":"video"}"#,
            intent: nil, capabilities: nil),
        IntentCase(
            name: "empty capabilities means none are supported",
            application: #"{"type":"m.call","capabilities":[]}"#,
            intent: nil, capabilities: []),
    ]

    @Test("m.call intent and capabilities read only the stable fields", arguments: intentCases)
    func intents(_ c: IntentCase) throws {
        let application = try #require(RTCApplication(Self.json(c.application)))
        let call = try #require(CallApplication(application))
        #expect(call.intent == c.intent)
        #expect(call.capabilities == c.capabilities)
        #expect(CallApplication(call.application) == call)
    }

    @Test("Other applications are not m.call")
    func otherApplication() {
        #expect(CallApplication(RTCApplication(type: "m.other")) == nil)
    }

    struct TransportCase: Sendable, CustomTestStringConvertible {
        var name: String
        var transport: String
        var valid: Bool
        var testDescription: String { name }
    }

    static let transportCases: [TransportCase] = [
        TransportCase(
            name: "MSC4195 remote SFU with server_name",
            transport: #"{"type":"m.livekit","url":"wss://livekit.bob.com","server_name":"bob.com"}"#,
            valid: true),
        TransportCase(
            name: "reference-implementation livekit type is not stable",
            transport: #"{"type":"livekit","url":"wss://livekit.bob.com"}"#, valid: false),
        TransportCase(
            name: "a non-WebSocket URL is rejected",
            transport: #"{"type":"m.livekit","url":"https://livekit.bob.com"}"#, valid: false),
        TransportCase(
            name: "a missing URL is rejected",
            transport: #"{"type":"m.livekit"}"#, valid: false),
    ]

    @Test("m.livekit transports need a WebSocket URL", arguments: transportCases)
    func transports(_ c: TransportCase) throws {
        let transport = try #require(RTCTransport(Self.json(c.transport)))
        let livekit = LiveKitTransport(transport)
        #expect((livekit != nil) == c.valid)
        if let livekit {
            #expect(livekit.tokenServerName(sender: UserId(unchecked: "@alice:alice.com")) == "bob.com")
            #expect(LiveKitTransport(livekit.transport) == livekit)
        }
    }
}
