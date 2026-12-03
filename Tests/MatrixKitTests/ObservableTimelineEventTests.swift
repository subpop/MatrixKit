import Foundation
import Testing

import MatrixKitTesting

@testable import MatrixKit

private func messageEvent(
    type: String = "m.room.message",
    sender: UserId = UserId(unchecked: "@alice:x"),
    stateKey: String? = nil,
    content: [String: AnyCodable] = [:],
    unsigned: [String: AnyCodable]? = nil
) -> MessageEvent {
    MessageEvent(
        type: type,
        eventId: EventId(unchecked: "$e\(Int.random(in: 1...1_000_000))"),
        sender: sender,
        stateKey: stateKey,
        originServerTs: 1_700_000_000_000,
        content: content,
        unsigned: unsigned)
}

private func textContent(_ body: String, formattedBody: String? = nil) -> [String: AnyCodable] {
    var dict: [String: AnyCodable] = [
        "msgtype": .string("m.text"),
        "body": .string(body),
    ]
    if let formattedBody {
        dict["formatted_body"] = .string(formattedBody)
        dict["format"] = .string("org.matrix.custom.html")
    }
    return dict
}

private func membersFixture() -> [UserId: MemberContent] {
    [
        UserId(unchecked: "@alice:x"): MemberContent(
            membership: .join, displayname: "Alice",
            avatarUrl: "mxc://x/alice"),
        UserId(unchecked: "@bob:x"): MemberContent(
            membership: .join, displayname: "Bob"),
    ]
}

@Suite("ObservableTimelineEvent classification")
@MainActor
struct ObservableTimelineEventTests {
    @Test("Sender display name and avatar resolve from members")
    func senderResolution() {
        let event = messageEvent(content: textContent("hi"))
        let wrapper = ObservableTimelineEvent.make(
            from: event, localUser: nil, members: membersFixture())
        #expect(wrapper.senderDisplayName == "Alice")
        #expect(wrapper.senderAvatarURL?.value == "mxc://x/alice")
    }

    @Test("Unknown senders resolve to nil display fields")
    func unknownSender() {
        let event = messageEvent(
            sender: UserId(unchecked: "@mallory:x"), content: textContent("hi"))
        let wrapper = ObservableTimelineEvent.make(
            from: event, localUser: nil, members: membersFixture())
        #expect(wrapper.senderDisplayName == nil)
        #expect(wrapper.senderAvatarURL == nil)
    }

    @Test("Formatted body passes through")
    func formattedBody() {
        let event = messageEvent(content: textContent("hi", formattedBody: "<b>hi</b>"))
        let wrapper = ObservableTimelineEvent.make(from: event, localUser: nil)
        #expect(wrapper.formattedBody == "<b>hi</b>")
        if case .text(let body) = wrapper.kind {
            #expect(body == "hi")
        } else {
            Issue.record("Expected .text")
        }
    }

    @Test("Sticker classifies with body, URL, and info")
    func sticker() {
        let event = messageEvent(
            type: "m.sticker",
            content: [
                "body": .string("party"),
                "url": .string("mxc://x/sticker"),
                "info": .object([
                    "mimetype": .string("image/png"),
                    "w": .int(128),
                    "h": .int(128),
                ]),
            ])
        let wrapper = ObservableTimelineEvent.make(from: event, localUser: nil)
        if case .sticker(let body, let url, let info) = wrapper.kind {
            #expect(body == "party")
            #expect(url == "mxc://x/sticker")
            #expect(info?.mimeType == "image/png")
            #expect(info?.width == 128)
        } else {
            Issue.record("Expected .sticker, got \(wrapper.kind)")
        }
    }

    @Test("Poll start classifies with the question")
    func poll() {
        let event = messageEvent(
            type: "m.poll.start",
            content: [
                "m.text": .array([.object(["body": .string("Lunch?\n1. Pizza")])]),
                "m.poll": .object([
                    "kind": .string("m.disclosed"),
                    "max_selections": .int(1),
                    "question": .object([
                        "m.text": .array([.object(["body": .string("Lunch?")])]),
                    ]),
                    "answers": .array([
                        .object([
                            "m.id": .string("a1"),
                            "m.text": .array([.object(["body": .string("Pizza")])]),
                        ]),
                    ]),
                ]),
            ])
        let wrapper = ObservableTimelineEvent.make(from: event, localUser: nil)
        #expect(wrapper.kind == .poll(PollSummary(
            question: "Lunch?",
            answers: [PollSummary.Answer(id: "a1", text: "Pizza")],
            kind: .disclosed,
             maxSelections: 1)))
    }

    @Test("Unstable poll start classifies with its question")
    func unstablePoll() {
        let event = messageEvent(
            type: "org.matrix.msc3381.poll.start",
            content: [
                "org.matrix.msc1767.text": .string("Lunch?\n1. Pizza"),
                "org.matrix.msc3381.poll.start": .object([
                    "kind": .string("org.matrix.msc3381.poll.disclosed"),
                    "max_selections": .int(1),
                    "question": .object([
                        "org.matrix.msc1767.text": .string("Lunch?"),
                    ]),
                    "answers": .array([
                        .object([
                            "id": .string("a1"),
                            "org.matrix.msc1767.text": .string("Pizza"),
                        ]),
                    ]),
                ]),
            ])
        let wrapper = ObservableTimelineEvent.make(from: event, localUser: nil)
        #expect(wrapper.kind == .poll(PollSummary(
            question: "Lunch?",
            answers: [PollSummary.Answer(id: "a1", text: "Pizza")],
            kind: .disclosed,
            maxSelections: 1)))
    }

    @Test("Legacy poll shapes classify as unknown")
    func pollLegacyUnknown() {
        let event = messageEvent(
            type: "m.poll.start",
            content: ["m.poll.start": .object([
                "kind": .string("m.poll.disclosed"),
                "max_selections": .int(1),
                "question": .object([
                    "org.matrix.msc1767.text": .string("Dinner?"),
                ]),
                "answers": .array([
                    .object([
                        "id": .string("b1"),
                        "org.matrix.msc1767.text": .string("Soup"),
                    ]),
                ]),
            ])])
        let wrapper = ObservableTimelineEvent.make(from: event, localUser: nil)
        #expect(wrapper.kind == .unknown(type: "m.poll.start"))
    }

    @Test("Location with a beacon reference is live")
    func liveLocation() {
        let live = messageEvent(content: [
            "msgtype": .string("m.location"),
            "body": .string("sharing"),
            "m.relates_to": .object([
                "rel_type": .string("m.reference"),
                "event_id": .string("$beacon:x"),
            ]),
        ])
        let liveWrapper = ObservableTimelineEvent.make(from: live, localUser: nil)
        #expect(liveWrapper.kind == .liveLocation(body: "sharing"))

        let still = messageEvent(content: [
            "msgtype": .string("m.location"),
            "body": .string("here"),
        ])
        let stillWrapper = ObservableTimelineEvent.make(from: still, localUser: nil)
        #expect(stillWrapper.kind == .location(body: "here"))
    }

    @Test("Membership events use display names")
    func membership() {
        let invite = messageEvent(
            type: "m.room.member",
            stateKey: "@bob:x",
            content: ["membership": .string("invite")])
        let wrapper = ObservableTimelineEvent.make(
            from: invite, localUser: nil, members: membersFixture())
        #expect(wrapper.kind == .state(
            type: "m.room.member", description: "Alice invited Bob"))
    }

    @Test("Display-name change classifies as a profile change")
    func profileChange() {
        let event = messageEvent(
            type: "m.room.member",
            stateKey: "@alice:x",
            content: [
                "membership": .string("join"),
                "displayname": .string("Alicia"),
            ],
            unsigned: ["prev_content": .object([
                "membership": .string("join"),
                "displayname": .string("Alice"),
            ])])
        let wrapper = ObservableTimelineEvent.make(
            from: event, localUser: nil, members: membersFixture())
        if case .profileChange(let description) = wrapper.kind {
            #expect(description.contains("Alicia"))
        } else {
            Issue.record("Expected .profileChange, got \(wrapper.kind)")
        }
    }

    @Test("Membership join without a profile change stays a state event")
    func plainJoin() {
        let event = messageEvent(
            type: "m.room.member",
            stateKey: "@alice:x",
            content: [
                "membership": .string("join"),
                "displayname": .string("Alice"),
            ],
            unsigned: ["prev_content": .object([
                "membership": .string("join"),
                "displayname": .string("Alice"),
            ])])
        let wrapper = ObservableTimelineEvent.make(
            from: event, localUser: nil, members: membersFixture())
        #expect(wrapper.kind == .state(
            type: "m.room.member", description: "Alice joined"))
    }

    @Test("Invite exposes the invitee as membership target")
    func inviteTarget() {
        let invite = messageEvent(
            type: "m.room.member",
            stateKey: "@bob:x",
            content: ["membership": .string("invite")])
        let wrapper = ObservableTimelineEvent.make(
            from: invite, localUser: nil, members: membersFixture())
        #expect(wrapper.targetUserId == UserId(unchecked: "@bob:x"))
        #expect(wrapper.targetDisplayName == "Bob")
    }

    @Test("Kick exposes the removed user as membership target")
    func kickTarget() {
        let kick = messageEvent(
            type: "m.room.member",
            stateKey: "@bob:x",
            content: ["membership": .string("leave")])
        let wrapper = ObservableTimelineEvent.make(
            from: kick, localUser: nil, members: membersFixture())
        #expect(wrapper.targetUserId == UserId(unchecked: "@bob:x"))
        #expect(wrapper.targetDisplayName == "Bob")
    }

    @Test("Self join has no membership target")
    func selfJoinHasNoTarget() {
        let event = messageEvent(
            type: "m.room.member",
            stateKey: "@alice:x",
            content: [
                "membership": .string("join"),
                "displayname": .string("Alice"),
            ],
            unsigned: ["prev_content": .object([
                "membership": .string("join"),
                "displayname": .string("Alice"),
            ])])
        let wrapper = ObservableTimelineEvent.make(
            from: event, localUser: nil, members: membersFixture())
        #expect(wrapper.targetUserId == nil)
        #expect(wrapper.targetDisplayName == nil)
    }

    @Test("Non-membership state has no membership target")
    func nonMembershipHasNoTarget() {
        let event = messageEvent(
            type: "m.room.name",
            content: ["name": .string("New name")])
        let wrapper = ObservableTimelineEvent.make(
            from: event, localUser: nil, members: membersFixture())
        #expect(wrapper.targetUserId == nil)
        #expect(wrapper.targetDisplayName == nil)
    }

    @Test("Call invite and hangup classify; negotiation noise does not")
    func callEvents() {
        let invite = messageEvent(type: "m.call.invite", content: [:])
        let inviteWrapper = ObservableTimelineEvent.make(
            from: invite, localUser: nil, members: membersFixture())
        if case .callEvent(let type, let description) = inviteWrapper.kind {
            #expect(type == "m.call.invite")
            #expect(description == "Alice started a call")
        } else {
            Issue.record("Expected .callEvent, got \(inviteWrapper.kind)")
        }

        let candidates = messageEvent(type: "m.call.candidates", content: [:])
        let noise = ObservableTimelineEvent.make(from: candidates, localUser: nil)
        #expect(noise.kind == .unknown(type: "m.call.candidates"))
    }

    @Test("Undecryptable ciphertext classifies as unable to decrypt")
    func undecryptableCiphertext() {
        let event = messageEvent(
            type: "m.room.encrypted",
            content: [
                "algorithm": .string("m.megolm.v1.aes-sha2"),
                "sender_key": .string("opaque"),
            ])
        let wrapper = ObservableTimelineEvent.make(from: event, localUser: nil)
        #expect(wrapper.kind == .unableToDecrypt)
    }

    @Test("Failed-decryption placeholders classify as unable to decrypt")
    func badEncryptedMsgtype() {
        let event = messageEvent(content: [
            "msgtype": .string("m.bad.encrypted"),
            "body": .string("** Unable to decrypt: unknown session **"),
        ])
        let wrapper = ObservableTimelineEvent.make(from: event, localUser: nil)
        #expect(wrapper.kind == .unableToDecrypt)
    }

    @Test("Unknown msgtypes render their body as text")
    func unknownMsgtype() {
        let event = messageEvent(content: [
            "msgtype": .string("com.example.custom"),
            "body": .string("hello"),
        ])
        let wrapper = ObservableTimelineEvent.make(from: event, localUser: nil)
        #expect(wrapper.kind == .text(body: "hello"))
    }

    @Test("Galleries classify with their items under either msgtype")
    func gallery() {
        for msgtype in ["dm.filament.gallery", "m.gallery"] {
            let event = messageEvent(content: [
                "msgtype": .string(msgtype),
                "body": .string("two photos"),
                "itemtypes": .array([
                    .object([
                        "itemtype": .string("m.image"), "body": .string("a.png"),
                        "url": .string("mxc://x/a"),
                    ]),
                    .object([
                        "itemtype": .string("m.video"), "url": .string("mxc://x/b"),
                    ]),
                ]),
            ])
            let wrapper = ObservableTimelineEvent.make(from: event, localUser: nil)
            guard case .gallery(let body, let items) = wrapper.kind else {
                Issue.record("expected .gallery, got \(wrapper.kind)")
                continue
            }
            #expect(body == "two photos")
            #expect(items.map(\.itemtype) == [.image, .video])
            #expect(items[0].url == "mxc://x/a")
            #expect(items[1].body == nil)
        }
    }

    @Test("Galleries without items fall back to text")
    func galleryWithoutItems() {
        let event = messageEvent(content: [
            "msgtype": .string("dm.filament.gallery"),
            "body": .string("empty"),
        ])
        let wrapper = ObservableTimelineEvent.make(from: event, localUser: nil)
        #expect(wrapper.kind == .text(body: "empty"))
    }

    @Test("In-room verification requests classify with the sender name")
    func verificationRequest() {
        let event = messageEvent(content: [
            "msgtype": .string("m.key.verification.request"),
            "body": .string("wants to verify"),
        ])
        let wrapper = ObservableTimelineEvent.make(
            from: event, localUser: nil, members: membersFixture())
        #expect(wrapper.kind == .verificationRequest(
            description: "Alice requested verification"))
    }

    struct VoIPCase: Sendable {
        var type: String
        var expectedDescription: String?
    }

    nonisolated static let voipCases: [VoIPCase] = [
        VoIPCase(type: "m.call.invite", expectedDescription: "Alice started a call"),
        VoIPCase(type: "m.call.answer", expectedDescription: "Alice answered the call"),
        VoIPCase(type: "m.call.hangup", expectedDescription: "Alice ended the call"),
        VoIPCase(type: "m.call.reject", expectedDescription: "Alice ended the call"),
        VoIPCase(type: "m.call.candidates", expectedDescription: nil),
        VoIPCase(type: "m.call.negotiate", expectedDescription: nil),
        VoIPCase(type: "m.call.select_answer", expectedDescription: nil),
        VoIPCase(
            type: "m.call.sdp_stream_metadata_changed", expectedDescription: nil),
    ]

    @Test("VoIP signalling classifies; negotiation noise does not", arguments: voipCases)
    func voipSignalling(row: VoIPCase) {
        let event = messageEvent(type: row.type, content: [:])
        let wrapper = ObservableTimelineEvent.make(
            from: event, localUser: nil, members: membersFixture())
        if let expected = row.expectedDescription {
            if case .callEvent(let type, let description) = wrapper.kind {
                #expect(type == row.type)
                #expect(description == expected)
            } else {
                Issue.record("Expected .callEvent, got \(wrapper.kind)")
            }
        } else {
            #expect(wrapper.kind == .unknown(type: row.type))
        }
    }

    struct RTCSlotCase: Sendable {
        var stateKey: String
        var content: [String: AnyCodable]
        var expectedDescription: String
    }

    nonisolated static let rtcSlotCases: [RTCSlotCase] = [
        RTCSlotCase(
            stateKey: "m.call#room",
            content: ["status": .string("open"), "application": .object(["type": .string("m.call")])],
            expectedDescription: "Alice enabled calls"),
        RTCSlotCase(
            stateKey: "m.call#room", content: ["status": .string("closed")],
            expectedDescription: "Alice turned off calls"),
        RTCSlotCase(
            stateKey: "m.call#room", content: [:],
            expectedDescription: "Alice turned off calls"),
        RTCSlotCase(
            stateKey: "org.example.whiteboard#main",
            content: ["status": .string("open")],
            expectedDescription: "Alice opened a real-time session"),
    ]

    @Test("MatrixRTC invites and declines read as call events")
    func rtcRinging() {
        let invite = messageEvent(
            type: "org.matrix.msc4075.rtc.notification",
            content: ["slot_id": .string("m.call#room"), "msc4354_sticky_key": .string("m.call#room")])
        #expect(ObservableTimelineEvent.make(from: invite, localUser: nil, members: membersFixture()).kind
            == .callEvent(type: "org.matrix.msc4075.rtc.notification", description: "Alice called"))
        let decline = messageEvent(type: "org.matrix.msc4310.rtc.decline")
        #expect(ObservableTimelineEvent.make(from: decline, localUser: nil, members: membersFixture()).kind
            == .callEvent(type: "org.matrix.msc4310.rtc.decline", description: "Alice declined the call"))
    }

    @Test("Withdrawn invites are hidden; invites are not")
    func rtcInviteWithdrawalHidden() {
        func event(_ id: String, _ content: [String: AnyCodable]) -> MessageEvent {
            MessageEvent(
                type: "org.matrix.msc4075.rtc.notification", eventId: EventId(unchecked: id),
                sender: UserId(unchecked: "@alice:x"), originServerTs: 1_700_000_000_000, content: content)
        }
        let invite = event("$invite", [
            "slot_id": .string("m.call#room"), "msc4354_sticky_key": .string("m.call#room"),
        ])
        let withdrawal = event("$withdrawal", ["msc4354_sticky_key": .string("m.call#room")])
        let rendered = ObservableTimelineEvent.render([invite, withdrawal], members: membersFixture())
        #expect(rendered.map(\.eventId) == [EventId(unchecked: "$invite")])
    }

    @Test("MatrixRTC slot changes describe calls being enabled or turned off", arguments: rtcSlotCases)
    func rtcSlot(row: RTCSlotCase) {
        let event = messageEvent(type: "m.rtc.slot", stateKey: row.stateKey, content: row.content)
        let wrapper = ObservableTimelineEvent.make(
            from: event, localUser: nil, members: membersFixture())
        #expect(wrapper.kind == .state(type: "m.rtc.slot", description: row.expectedDescription))
    }

    struct RTCMemberCase: Sendable {
        var content: [String: AnyCodable]
        var expectedDescription: String
    }

    nonisolated static let rtcMemberCases: [RTCMemberCase] = [
        RTCMemberCase(
            content: [
                "slot_id": .string("m.call#room"),
                "member": .object(["id": .string("abc"), "membership": .string("join")]),
                "application": .object(["type": .string("m.call")]),
            ],
            expectedDescription: "Alice joined the call"),
        RTCMemberCase(
            content: [
                "slot_id": .string("m.call#room"),
                "member": .object(["id": .string("abc"), "membership": .string("leave")]),
                "leave_reason": .object(["code": .string("leave")]),
            ],
            expectedDescription: "Alice left the call"),
        RTCMemberCase(
            content: [
                "slot_id": .string("org.example.whiteboard#main"),
                "member": .object(["id": .string("abc"), "membership": .string("join")]),
            ],
            expectedDescription: "Alice joined a real-time session"),
    ]

    @Test("MatrixRTC memberships describe joining and leaving calls", arguments: rtcMemberCases)
    func rtcMember(row: RTCMemberCase) {
        let event = messageEvent(type: "m.rtc.member", content: row.content)
        let wrapper = ObservableTimelineEvent.make(
            from: event, localUser: nil, members: membersFixture())
        #expect(wrapper.kind == .callEvent(type: "m.rtc.member", description: row.expectedDescription))
    }

    struct PollEndCase: Sendable {
        var type: String
    }
    nonisolated static let pollEndCases: [PollEndCase] = [
        PollEndCase(type: "m.poll.end"),
        PollEndCase(type: "org.matrix.msc3381.poll.end"),
    ]

    @Test("Poll end classifies under either prefix", arguments: pollEndCases)
    func pollEnd(row: PollEndCase) {
        let event = messageEvent(
            type: row.type,
            content: ["m.relates_to": .object([
                "rel_type": .string("m.reference"),
                "event_id": .string("$poll:x"),
            ])])
        let wrapper = ObservableTimelineEvent.make(from: event, localUser: nil)
        #expect(wrapper.kind == .pollEnd)
    }

    struct ServerNoticeCase: Sendable {
        var id: String
        var noticeType: String?
        var limitType: String?
        var expectedDescription: String
    }

    nonisolated static let serverNoticeCases: [ServerNoticeCase] = [
        ServerNoticeCase(
            id: "monthly active user limit",
            noticeType: "m.server_notice.usage_limit_reached",
            limitType: "monthly_active_user",
            expectedDescription:
                "Your account has reached the monthly active user limit"),
        ServerNoticeCase(
            id: "media quota limit",
            noticeType: "m.server_notice.usage_limit_reached",
            limitType: "media_quota_size",
            expectedDescription:
                "Your account has reached its media storage quota"),
        ServerNoticeCase(
            id: "usage limit without a limit type",
            noticeType: "m.server_notice.usage_limit_reached",
            limitType: nil,
            expectedDescription: "Your account has reached its resource limit"),
        ServerNoticeCase(
            id: "unknown notice type falls back to body",
            noticeType: "com.example.future_notice",
            limitType: nil,
            expectedDescription: "Server says hi"),
        ServerNoticeCase(
            id: "body-only notice falls back to body",
            noticeType: nil,
            limitType: nil,
            expectedDescription: "Server says hi"),
    ]

    @Test("Server notices classify with limit wording", arguments: serverNoticeCases)
    func serverNotice(row: ServerNoticeCase) {
        var content: [String: AnyCodable] = [
            "msgtype": .string("m.server_notice"),
            "body": .string("Server says hi"),
        ]
        if let noticeType = row.noticeType {
            content["server_notice_type"] = .string(noticeType)
        }
        if let limitType = row.limitType {
            content["limit_type"] = .string(limitType)
        }
        let event = messageEvent(content: content)
        let wrapper = ObservableTimelineEvent.make(from: event, localUser: nil)
        #expect(wrapper.kind == .serverNotice(
            description: row.expectedDescription))
    }

    @Test("Call member state classifies")
    func callMember() {
        let event = messageEvent(
            type: "org.matrix.msc3401.call.member", content: [:])
        let wrapper = ObservableTimelineEvent.make(
            from: event, localUser: nil, members: membersFixture())
        if case .callEvent(let type, _) = wrapper.kind {
            #expect(type == "org.matrix.msc3401.call.member")
        } else {
            Issue.record("Expected .callEvent, got \(wrapper.kind)")
        }
    }

    @Test("Server ACL classifies as a state event with friendly text")
    func serverACL() {
        let event = messageEvent(type: "m.room.server_acl", content: [:])
        let wrapper = ObservableTimelineEvent.make(from: event, localUser: nil)
        #expect(wrapper.kind == .state(
            type: "m.room.server_acl",
            description: "Server access control was updated"))
    }

    @Test("Room state events use friendly descriptions", arguments: [
        ("m.room.create", "The room was created"),
        ("m.room.avatar", "Room avatar was updated"),
        ("m.room.power_levels", "Room permissions were updated"),
        ("m.room.encryption", "Encryption was enabled"),
        ("m.room.tombstone", "The room was upgraded"),
        ("m.room.canonical_alias", "Room address was updated"),
        ("m.room.pinned_events", "Pinned messages were updated"),
        ("m.room.join_rules", "Join rules were updated"),
        ("m.room.history_visibility", "History visibility was updated"),
        ("m.room.guest_access", "Guest access was updated"),
        ("m.room.topic", "Topic changed"),
    ])
    func roomStateDescriptions(type: String, description: String) {
        let event = messageEvent(type: type, content: [:])
        let wrapper = ObservableTimelineEvent.make(from: event, localUser: nil)
        #expect(wrapper.kind == .state(type: type, description: description))
    }

    @Test("Guest access state event describes enabled/disabled")
    func guestAccessDescription() {
        let enabled = messageEvent(
            type: "m.room.guest_access",
            content: ["guest_access": .string("can_join")])
        let enabledWrapper = ObservableTimelineEvent.make(from: enabled, localUser: nil)
        #expect(enabledWrapper.kind == .state(
            type: "m.room.guest_access",
            description: "Guest access was enabled"))

        let disabled = messageEvent(
            type: "m.room.guest_access",
            content: ["guest_access": .string("forbidden")])
        let disabledWrapper = ObservableTimelineEvent.make(from: disabled, localUser: nil)
        #expect(disabledWrapper.kind == .state(
            type: "m.room.guest_access",
            description: "Guest access was disabled"))
    }

    @Test("Timeline descriptions resolve through the package's string bundle")
    func descriptionsAreLocalizable() {
        // The package declares English as its development language. Entries
        // with no translation are not compiled into the bundle, so lookups
        // fall back to the English text.
        #expect(Bundle.module.developmentLocalization == "en")
        #expect(
            String(localized: "\("Ana") joined", bundle: .module) == "Ana joined")
    }

    struct ImagePackCase: Sendable {
        var id: String
        var stateKey: String
        var content: [String: AnyCodable]
        var previous: [String: AnyCodable]?
        var description: String
    }

    nonisolated static let imagePackCases: [ImagePackCase] = {
        let images: [String: AnyCodable] = ["images": .object([:])]
        func named(_ name: String) -> [String: AnyCodable] {
            ["images": .object([:]), "pack": .object(["display_name": .string(name)])]
        }
        return [
            ImagePackCase(
                id: "added with a display name", stateKey: "cats", content: named("Cats"),
                previous: nil, description: "Alice added the image pack \u{201C}Cats\u{201D}"),
            ImagePackCase(
                id: "added, named by its state key", stateKey: "cats", content: images,
                previous: nil, description: "Alice added the image pack \u{201C}cats\u{201D}"),
            ImagePackCase(
                id: "added without any name", stateKey: "", content: images,
                previous: nil, description: "Alice added an image pack"),
            ImagePackCase(
                id: "updated", stateKey: "cats", content: named("Cats"),
                previous: named("Kittens"),
                description: "Alice updated the image pack \u{201C}Cats\u{201D}"),
            ImagePackCase(
                id: "removed, named from the previous content", stateKey: "cats", content: [:],
                previous: named("Cats"),
                description: "Alice removed the image pack \u{201C}Cats\u{201D}"),
            ImagePackCase(
                id: "removed, named by its state key", stateKey: "cats", content: [:],
                previous: nil, description: "Alice removed the image pack \u{201C}cats\u{201D}"),
        ]
    }()

    @Test("Image pack changes read as added, updated, or removed", arguments: imagePackCases)
    func imagePackDescriptions(_ row: ImagePackCase) {
        let event = messageEvent(
            type: "m.room.image_pack", stateKey: row.stateKey, content: row.content,
            unsigned: row.previous.map { ["prev_content": .object($0)] })
        let wrapper = ObservableTimelineEvent.make(
            from: event, localUser: nil, members: membersFixture())
        #expect(wrapper.kind == .state(type: "m.room.image_pack", description: row.description))
    }

    private func stickerEvent(
        id: String, relatesTo: [String: AnyCodable]? = nil
    ) -> MessageEvent {
        var content: [String: AnyCodable] = [
            "body": .string("a waving cat"), "url": .string("mxc://x/cat"),
            "info": .object([:]),
        ]
        if let relatesTo { content["m.relates_to"] = .object(relatesTo) }
        return MessageEvent(
            type: "m.sticker", eventId: EventId(unchecked: id),
            sender: UserId(unchecked: "@alice:x"), originServerTs: 1_700_000_000_000,
            content: content)
    }

    private func textMessage(id: String, relatesTo: [String: AnyCodable]? = nil) -> MessageEvent {
        var content = textContent("hello")
        if let relatesTo { content["m.relates_to"] = .object(relatesTo) }
        return MessageEvent(
            type: "m.room.message", eventId: EventId(unchecked: id),
            sender: UserId(unchecked: "@bob:x"), originServerTs: 1_700_000_000_000,
            content: content)
    }

    private func reply(to id: String) -> [String: AnyCodable] {
        ["m.in_reply_to": .object(["event_id": .string(id)])]
    }

    @Test("A sticker sent as a reply resolves its parent")
    func stickerReplyResolvesParent() {
        let rendered = ObservableTimelineEvent.render(
            [textMessage(id: "$parent"), stickerEvent(id: "$sticker", relatesTo: reply(to: "$parent"))],
            members: membersFixture())
        let sticker = rendered[1]
        #expect(sticker.reply?.eventID == EventId(unchecked: "$parent"))
        #expect(sticker.reply?.body == "hello")
    }

    @Test("A reply to a sticker quotes its description and image")
    func replyToStickerQuotesIt() {
        let rendered = ObservableTimelineEvent.render(
            [stickerEvent(id: "$sticker"), textMessage(id: "$reply", relatesTo: reply(to: "$sticker"))],
            members: membersFixture())
        let quote = rendered[1].reply
        #expect(quote?.eventID == EventId(unchecked: "$sticker"))
        #expect(quote?.body == "a waving cat")
        #expect(quote?.imageURL == "mxc://x/cat")
        #expect(quote?.formattedBody == nil)
    }

    @Test("A sticker in a thread records its thread root")
    func stickerThreadRoot() {
        let relation: [String: AnyCodable] = [
            "rel_type": .string("m.thread"), "event_id": .string("$root"),
        ]
        let rendered = ObservableTimelineEvent.render(
            [stickerEvent(id: "$sticker", relatesTo: relation)], members: membersFixture())
        #expect(rendered[0].threadRootEventId == EventId(unchecked: "$root"))
    }

    @Test("Stickers without a relation have no reply or thread")
    func plainStickerHasNoRelation() {
        let rendered = ObservableTimelineEvent.render(
            [stickerEvent(id: "$sticker")], members: membersFixture())
        #expect(rendered[0].reply == nil)
        #expect(rendered[0].threadRootEventId == nil)
    }

    @Test("Ban classifies with sender and target names")
    func banDescription() {
        let ban = messageEvent(
            type: "m.room.member",
            stateKey: "@bob:x",
            content: ["membership": .string("ban")])
        let wrapper = ObservableTimelineEvent.make(
            from: ban, localUser: nil, members: membersFixture())
        #expect(wrapper.kind == .state(
            type: "m.room.member", description: "Alice banned Bob"))
    }

    @Test("Age strings bucket recency", arguments: [
        (30, "Just now"),
        (300, "5m ago"),
        (7200, "2h ago"),
        (90000, "1d ago"),
    ])
    func ageBuckets(secondsAgo: Int, expected: String) {
        let ts = Int(Date.now.timeIntervalSince1970) * 1000 - secondsAgo * 1000
        let event = MessageEvent(
            type: "m.room.message",
            eventId: EventId(unchecked: "$age:x"),
            sender: UserId(unchecked: "@alice:x"),
            originServerTs: ts,
            content: textContent("hi"))
        #expect(ObservableTimelineEvent.make(from: event, localUser: nil).age == expected)
    }

    @Test("Mentions parse user IDs and the room flag")
    func mentions() {
        let event = messageEvent(content: [
            "msgtype": .string("m.text"),
            "body": .string("hi @bob"),
            "m.mentions": .object([
                "user_ids": .array([.string("@bob:x")]),
                "room": .bool(false),
            ]),
        ])
        #expect(ObservableTimelineEvent.mentions(in: event) == [UserId(unchecked: "@bob:x")])
        #expect(ObservableTimelineEvent.mentionsRoom(in: event) == false)
    }
}

@Suite("ObservableTimeline polls")
@MainActor
struct ObservableTimelinePollTests {
    private let alice = UserId(unchecked: "@alice:x")
    private let bob = UserId(unchecked: "@bob:x")
    private let carol = UserId(unchecked: "@carol:x")
    private let pollId = EventId(unchecked: "$poll:x")

    private func start(kind: String? = nil, maxSelections: Int? = nil) -> MessageEvent {
        var block: [String: AnyCodable] = [
            "answers": .array([
                .object([
                    "m.id": .string("a1"),
                    "m.text": .array([.object(["body": .string("Pizza")])]),
                ]),
                .object([
                    "m.id": .string("a2"),
                    "m.text": .array([.object(["body": .string("Tacos")])]),
                ]),
            ])
        ]
        if let kind { block["kind"] = .string(kind) }
        if let maxSelections { block["max_selections"] = .int(maxSelections) }
        block["question"] = .object([
            "m.text": .array([.object(["body": .string("Lunch?")])]),
        ])
        return MessageEvent(
            type: "m.poll.start", eventId: pollId, sender: alice,
            originServerTs: 1_000,
            content: [
                "m.text": .array([.object([
                    "body": .string("Lunch?\n1. Pizza\n2. Tacos"),
                ])]),
                "m.poll": .object(block),
            ])
    }

    private func vote(
        _ sender: UserId, _ answers: [String], at ts: Int, id: String? = nil
    ) -> MessageEvent {
        MessageEvent(
            type: "m.poll.response",
            eventId: EventId(unchecked: id ?? "$vote-\(sender.value)-\(ts)"),
            sender: sender, originServerTs: ts,
            content: [
                "m.relates_to": .object([
                    "rel_type": .string("m.reference"),
                    "event_id": .string("$poll:x"),
                ]),
                "m.selections": .array(answers.map { AnyCodable.string($0) }),
            ],
            unsigned: id == nil ? nil : ["transaction_id": .string("t1")])
    }

    private func end(by sender: UserId, at ts: Int) -> MessageEvent {
        MessageEvent(
            type: "m.poll.end", eventId: EventId(unchecked: "$end-\(ts)"),
            sender: sender, originServerTs: ts,
            content: ["m.relates_to": .object([
                "rel_type": .string("m.reference"),
                "event_id": .string("$poll:x"),
            ])])
    }

    private func summary(
        _ events: [MessageEvent], localUser: UserId? = UserId(unchecked: "@alice:x")
    ) -> PollSummary {
        let rendered = ObservableTimelineEvent.render(events, localUser: localUser)
        guard case .poll(let summary)? = rendered.first(where: { $0.eventId == EventId(unchecked: "$poll:x") })?.kind else {
            Issue.record("Expected a rendered poll")
            return PollSummary(question: "", answers: [])
        }
        return summary
    }

    @Test("Latest vote per sender wins and voters are counted once")
    func latestVoteWins() {
        let result = summary([
            start(),
            vote(bob, ["a1"], at: 2_000),
            vote(bob, ["a2"], at: 3_000),
            vote(carol, ["a1"], at: 2_500),
        ])
        #expect(result.answers.map(\.voteCount) == [1, 1])
        #expect(result.totalVotes == 2)
    }

    @Test("Selections truncate to maxSelections")
    func maxSelectionsTruncates() {
        let result = summary([start(), vote(bob, ["a1", "a2"], at: 2_000)])
        #expect(result.maxSelections == 1)
        #expect(result.answers.map(\.voteCount) == [1, 0])
    }

    @Test("Unknown answers are ignored and an empty selection retracts")
    func unknownAnswersAndRetraction() {
        let kept = summary([start(maxSelections: 2), vote(bob, ["zzz", "a1"], at: 2_000)])
        #expect(kept.answers.map(\.voteCount) == [1, 0])

        let retracted = summary([
            start(maxSelections: 2),
            vote(bob, ["a1"], at: 2_000),
            vote(bob, [], at: 2_100),
        ])
        #expect(retracted.totalVotes == 0)
        #expect(retracted.answers.map(\.voteCount) == [0, 0])
    }

    @Test("Votes after the end are excluded and winners are highlighted")
    func votesAfterEnd() {
        let result = summary([
            start(),
            vote(bob, ["a1"], at: 2_000),
            end(by: alice, at: 3_000),
            vote(carol, ["a2"], at: 4_000),
            vote(bob, ["a2"], at: 5_000),
        ])
        #expect(result.isEnded)
        #expect(result.answers.map(\.voteCount) == [1, 0])
        #expect(result.winningAnswerIds == ["a1"])
    }

    @Test("An end from someone other than the creator is ignored")
    func foreignEndIgnored() {
        let result = summary([start(), end(by: bob, at: 3_000)])
        #expect(!result.isEnded)
        #expect(result.winningAnswerIds.isEmpty)
    }

    @Test("Own selections include a staged echo")
    func ownSelectionsIncludeEcho() {
        let result = summary([
            start(),
            vote(alice, ["a2"], at: 2_000, id: "local:t1"),
        ])
        #expect(result.ownSelections == ["a2"])
        #expect(result.totalVotes == 1)
    }

    @Test("Undisclosed kind carries through")
    func undisclosedKind() {
        let result = summary([
            start(kind: "m.undisclosed"),
        ])
        #expect(result.kind == .undisclosed)
    }

    @Test("Unknown kind assumes undisclosed")
    func unknownKindDefaultsUndisclosed() {
        let result = summary([
            start(kind: "org.example.custom"),
        ])
        #expect(result.kind == .undisclosed)
    }

    @Test("Unstable poll start, votes, and end aggregate")
    func unstablePollEventsAggregate() {
        let unstableStart = MessageEvent(
            type: "org.matrix.msc3381.poll.start", eventId: pollId, sender: alice,
            originServerTs: 1_000,
            content: [
                "org.matrix.msc1767.text": .string("Lunch?\n1. Pizza\n2. Tacos"),
                "org.matrix.msc3381.poll.start": .object([
                    "kind": .string("org.matrix.msc3381.poll.disclosed"),
                    "max_selections": .int(1),
                    "question": .object([
                        "org.matrix.msc1767.text": .string("Lunch?"),
                    ]),
                    "answers": .array([
                        .object([
                            "id": .string("a1"),
                            "org.matrix.msc1767.text": .string("Pizza"),
                        ]),
                        .object([
                            "id": .string("a2"),
                            "org.matrix.msc1767.text": .string("Tacos"),
                        ]),
                    ]),
                ]),
            ])
        let unstableVote = MessageEvent(
            type: "org.matrix.msc3381.poll.response",
            eventId: EventId(unchecked: "$unstable-vote:x"),
            sender: bob, originServerTs: 2_000,
            content: [
                "m.relates_to": .object([
                    "rel_type": .string("m.reference"),
                    "event_id": .string("$poll:x"),
                ]),
                "org.matrix.msc3381.poll.response": .object([
                    "answers": .array([.string("a2")]),
                ]),
            ])
        let unstableEnd = MessageEvent(
            type: "org.matrix.msc3381.poll.end",
            eventId: EventId(unchecked: "$unstable-end:x"),
            sender: alice, originServerTs: 3_000,
            content: [
                "m.relates_to": .object([
                    "rel_type": .string("m.reference"),
                    "event_id": .string("$poll:x"),
                ]),
                "org.matrix.msc1767.text": .string("Poll ended"),
                "org.matrix.msc3381.poll.end": .object([:]),
            ])

        let result = summary([unstableStart, unstableVote, unstableEnd])
        #expect(result.answers.map(\.voteCount) == [0, 1])
        #expect(result.totalVotes == 1)
        #expect(result.isEnded)
        #expect(result.winningAnswerIds == ["a2"])
    }
}

@Suite("ObservableTimeline highlights and reactions")
@MainActor
struct ObservableTimelineHighlightTests {
    private func rendered(
        events: [MessageEvent], localUser: UserId? = UserId(unchecked: "@alice:x"),
        highlightKeywords: [String] = []
    ) -> [ObservableTimelineEvent] {
        ObservableTimelineEvent.render(
            events, localUser: localUser,
            highlightKeywords: highlightKeywords)
    }

    @Test("Self-mention highlights with the local user flagged")
    func selfMention() async {
        let event = messageEvent(content: [
            "msgtype": .string("m.text"),
            "body": .string("hi alice"),
            "m.mentions": .object(["user_ids": .array([.string("@alice:x")])]),
        ])
        let events = rendered(events: [event])
        #expect(events.count == 1)
        #expect(events[0].isHighlighted)
        #expect(events[0].highlightedMentionUserId == UserId(unchecked: "@alice:x"))
    }

    @Test("Keyword match highlights and records the keyword")
    func keyword() async {
        let event = messageEvent(content: textContent("deploy the thing"))
        let events = rendered(events: [event], highlightKeywords: ["deploy"])
        #expect(events[0].isHighlighted)
        #expect(events[0].highlightKeywords == ["deploy"])
    }

    @Test("Plain message is not highlighted")
    func plain() async {
        let event = messageEvent(content: textContent("just chatting"))
        let events = rendered(events: [event])
        #expect(!events[0].isHighlighted)
    }

    @Test("Own reactions are flagged on the target")
    func ownReactions() async {
        let target = EventId(unchecked: "$target:x")
        let message = MessageEvent(
            type: "m.room.message",
            eventId: target,
            sender: UserId(unchecked: "@bob:x"),
            originServerTs: 1_700_000_000_000,
            content: textContent("hi"))
        let reaction = messageEvent(
            type: "m.reaction",
            sender: UserId(unchecked: "@alice:x"),
            content: ["m.relates_to": .object([
                "event_id": .string("$target:x"),
                "rel_type": .string("m.annotation"),
                "key": .string("👍"),
            ])])
        let events = rendered(events: [message, reaction])
        #expect(events.count == 1)
        #expect(events[0].reactions["👍"] == [UserId(unchecked: "@alice:x")])
        #expect(events[0].ownReactions == ["👍"])
    }

    @Test("Staged echo reactions aggregate immediately")
    func stagedEchoReactionAggregates() async {
        let target = EventId(unchecked: "$target:x")
        let message = MessageEvent(
            type: "m.room.message",
            eventId: target,
            sender: UserId(unchecked: "@bob:x"),
            originServerTs: 1_700_000_000_000,
            content: textContent("hi"))
        let echo = MessageEvent(
            type: "m.reaction",
            eventId: EventId(unchecked: "local:t1"),
            sender: UserId(unchecked: "@alice:x"),
            originServerTs: 1_700_000_000_001,
            content: ["m.relates_to": .object([
                "event_id": .string("$target:x"),
                "rel_type": .string("m.annotation"),
                "key": .string("🎉"),
            ])],
            unsigned: ["transaction_id": .string("t1")])
        let events = rendered(events: [message, echo])
        #expect(events.count == 1)
        #expect(events[0].reactions["🎉"] == [UserId(unchecked: "@alice:x")])
        #expect(events[0].ownReactions == ["🎉"])
    }

    struct PollVoteCase: Sendable {
        var type: String
    }

    nonisolated static let pollVoteCases: [PollVoteCase] = [
        PollVoteCase(type: "m.poll.response"),
        PollVoteCase(type: "org.matrix.msc3381.poll.response"),
    ]

    @Test("Poll votes do not render as timeline bubbles", arguments: pollVoteCases)
    func pollVotesHidden(row: PollVoteCase) async {
        let message = MessageEvent(
            type: "m.poll.start",
            eventId: EventId(unchecked: "$poll:x"),
            sender: UserId(unchecked: "@bob:x"),
            originServerTs: 1_700_000_000_000,
            content: [
                "m.text": .array([.object(["body": .string("Lunch?\n1. Pizza")])]),
                "m.poll": .object([
                    "kind": .string("m.disclosed"),
                    "max_selections": .int(1),
                    "question": .object([
                        "m.text": .array([.object(["body": .string("Lunch?")])]),
                    ]),
                    "answers": .array([
                        .object([
                            "m.id": .string("a1"),
                            "m.text": .array([.object(["body": .string("Pizza")])]),
                        ]),
                    ]),
                ]),
            ])
        let vote = messageEvent(
            type: row.type,
            sender: UserId(unchecked: "@alice:x"),
            content: [
                "m.relates_to": .object([
                    "rel_type": .string("m.reference"),
                    "event_id": .string("$poll:x"),
                ]),
                "m.selections": .array([.string("a1")]),
            ])
        let events = rendered(events: [message, vote])
        #expect(events.count == 1)
        #expect(events[0].kind == .poll(PollSummary(
            question: "Lunch?",
            answers: [PollSummary.Answer(id: "a1", text: "Pizza", voteCount: 1)],
            kind: .disclosed,
            maxSelections: 1,
            totalVotes: 1,
            ownSelections: ["a1"])))
    }

    @Test("Redacted reactions are excluded from aggregation")
    func redactedReactionsExcluded() async {
        let target = EventId(unchecked: "$target:x")
        let message = MessageEvent(
            type: "m.room.message",
            eventId: target,
            sender: UserId(unchecked: "@bob:x"),
            originServerTs: 1_700_000_000_000,
            content: textContent("hi"))
        let reaction = MessageEvent(
            type: "m.reaction",
            eventId: EventId(unchecked: "$reaction:x"),
            sender: UserId(unchecked: "@alice:x"),
            originServerTs: 1_700_000_000_001,
            content: ["m.relates_to": .object([
                "event_id": .string("$target:x"),
                "rel_type": .string("m.annotation"),
                "key": .string("👍"),
            ])],
            unsigned: ["redacted_because": .object([
                "event_id": .string("$redaction:x"),
            ])])
        let events = rendered(events: [message, reaction])
        #expect(events.count == 1)
        #expect(events[0].reactions.isEmpty)
        #expect(events[0].ownReactions.isEmpty)
    }

    @Test("Redaction events do not render as deleted bubbles")
    func redactionEventsHidden() async {
        let target = EventId(unchecked: "$target:x")
        let message = MessageEvent(
            type: "m.room.message",
            eventId: target,
            sender: UserId(unchecked: "@bob:x"),
            originServerTs: 1_700_000_000_000,
            content: textContent("hi"))
        let redaction = MessageEvent(
            type: "m.room.redaction",
            eventId: EventId(unchecked: "$redaction:x"),
            sender: UserId(unchecked: "@alice:x"),
            originServerTs: 1_700_000_000_001,
            content: [:],
            unsigned: ["transaction_id": .string("txn1")])
        var redactionWithTarget = redaction
        redactionWithTarget.redacts = EventId(unchecked: "$reaction:x")
        let timeline = ObservableTimelineEvent.render([message, redactionWithTarget])
        #expect(timeline.count == 1)
        if case .text = timeline[0].kind {
        } else {
            Issue.record("Expected the plain message, got \(timeline[0].kind)")
        }
    }

    @Test("Redacted messages still render a tombstone")
    func redactedMessageTombstone() async {
        let message = MessageEvent(
            type: "m.room.message",
            eventId: EventId(unchecked: "$target:x"),
            sender: UserId(unchecked: "@bob:x"),
            originServerTs: 1_700_000_000_000,
            content: textContent("hi"),
            unsigned: ["redacted_because": .object([
                "event_id": .string("$redaction:x"),
            ])])
        let timeline = ObservableTimelineEvent.render([message])
        #expect(timeline.count == 1)
        #expect(timeline[0].isRedacted)
        if case .redacted = timeline[0].kind {
        } else {
            Issue.record("Expected .redacted, got \(timeline[0].kind)")
        }
    }

    @Test("Redacted join still renders as a join")
    func redactedJoinRenders() async {
        let event = MessageEvent(
            type: "m.room.member",
            eventId: EventId(unchecked: "$target:x"),
            sender: UserId(unchecked: "@bob:x"),
            stateKey: "@bob:x",
            originServerTs: 1_700_000_000_000,
            content: ["membership": .string("join")],
            unsigned: ["redacted_because": .object([
                "event_id": .string("$redaction:x"),
            ])])
        let timeline = ObservableTimelineEvent.render([event], members: membersFixture())
        #expect(timeline.count == 1)
        #expect(timeline[0].isRedacted)
        #expect(timeline[0].kind == .state(
            type: "m.room.member", description: "Bob joined"))
    }

    @Test("Redacted ban still renders, resolving the target")
    func redactedBanRenders() async {
        let event = MessageEvent(
            type: "m.room.member",
            eventId: EventId(unchecked: "$target:x"),
            sender: UserId(unchecked: "@alice:x"),
            stateKey: "@bob:x",
            originServerTs: 1_700_000_000_000,
            content: ["membership": .string("ban")],
            unsigned: ["redacted_because": .object([
                "event_id": .string("$redaction:x"),
            ])])
        let timeline = ObservableTimelineEvent.render([event], members: membersFixture())
        #expect(timeline.count == 1)
        #expect(timeline[0].isRedacted)
        #expect(timeline[0].targetUserId == UserId(unchecked: "@bob:x"))
        #expect(timeline[0].kind == .state(
            type: "m.room.member", description: "Alice banned Bob"))
    }

    @Test("Redacted join→join profile change stays a tombstone")
    func redactedProfileChangeStaysTombstone() async {
        let event = MessageEvent(
            type: "m.room.member",
            eventId: EventId(unchecked: "$target:x"),
            sender: UserId(unchecked: "@bob:x"),
            stateKey: "@bob:x",
            originServerTs: 1_700_000_000_000,
            content: ["membership": .string("join")],
            unsigned: [
                "redacted_because": .object(["event_id": .string("$redaction:x")]),
                "prev_content": .object([
                    "membership": .string("join"),
                    "avatar_url": .string("mxc://x/old-avatar"),
                ]),
            ])
        let timeline = ObservableTimelineEvent.render([event], members: membersFixture())
        #expect(timeline.count == 1)
        #expect(timeline[0].isRedacted)
        if case .redacted = timeline[0].kind {
        } else {
            Issue.record("Expected .redacted, got \(timeline[0].kind)")
        }
    }

    @Test("Edit folds into its target and marks it edited")
    func editFolding() async {
        let target = EventId(unchecked: "$target:x")
        let message = MessageEvent(
            type: "m.room.message",
            eventId: target,
            sender: UserId(unchecked: "@bob:x"),
            originServerTs: 1_700_000_000_000,
            content: textContent("hello"))
        let edit = messageEvent(
            type: "m.room.message",
            sender: UserId(unchecked: "@bob:x"),
            content: [
                "msgtype": .string("m.text"),
                "body": .string(" * hello world"),
                "m.new_content": .object([
                    "msgtype": .string("m.text"),
                    "body": .string("hello world"),
                ]),
                "m.relates_to": .object([
                    "rel_type": .string("m.replace"),
                    "event_id": .string("$target:x"),
                ]),
            ])
        let timeline = ObservableTimelineEvent.render([message, edit])
        #expect(timeline.count == 1)
        if case .text(let body) = timeline[0].kind {
            #expect(body == "hello world")
        } else {
            Issue.record("Expected folded .text, got \(timeline[0].kind)")
        }
        #expect(timeline[0].isEdited)
    }

    @Test("Reply resolves its parent with sender name")
    func replyResolution() async {
        let parentId = EventId(unchecked: "$parent:x")
        let parent = MessageEvent(
            type: "m.room.message",
            eventId: parentId,
            sender: UserId(unchecked: "@bob:x"),
            originServerTs: 1_700_000_000_000,
            content: textContent("parent body"))
        let reply = messageEvent(content: [
            "msgtype": .string("m.text"),
            "body": .string("reply body"),
            "m.relates_to": .object([
                "m.in_reply_to": .object(["event_id": .string("$parent:x")])]),
        ])
        let timeline = ObservableTimelineEvent.render(
            [parent, reply], localUser: UserId(unchecked: "@alice:x"))
        let rendered = timeline.first { $0.reply != nil }
        #expect(rendered?.reply?.body == "parent body")
        #expect(rendered?.reply?.eventID == parentId)
        #expect(rendered?.reply?.displayName == "@bob:x")
    }

    @Test("Reply to an unknown event resolves to nil")
    func replyUnknown() async {
        let reply = messageEvent(content: [
            "msgtype": .string("m.text"),
            "body": .string("reply body"),
            "m.relates_to": .object([
                "m.in_reply_to": .object(["event_id": .string("$missing:x")])]),
        ])
        let events = ObservableTimelineEvent.render([reply])
        #expect(events.count == 1)
        #expect(events[0].reply == nil)
    }
}

@Suite("Join and profile-change coalescing")
@MainActor
struct JoinCoalescingTests {
    private var nextId = 0

    private mutating func memberEvent(
        user: String, membership: String, displayName: String? = nil,
        avatarUrl: String? = nil, prevMembership: String? = nil,
        prevDisplayName: String? = nil
    ) -> MessageEvent {
        nextId += 1
        var content: [String: AnyCodable] = ["membership": .string(membership)]
        if let displayName {
            content["displayname"] = .string(displayName)
        }
        if let avatarUrl {
            content["avatar_url"] = .string(avatarUrl)
        }
        var unsigned: [String: AnyCodable]? = nil
        if let prevMembership {
            var prev: [String: AnyCodable] = ["membership": .string(prevMembership)]
            if let prevDisplayName {
                prev["displayname"] = .string(prevDisplayName)
            }
            unsigned = ["prev_content": .object(prev)]
        }
        return MessageEvent(
            type: "m.room.member",
            eventId: EventId(unchecked: "$join\(nextId):x"),
            sender: UserId(unchecked: user),
            stateKey: user,
            originServerTs: 1_700_000_000_000 + nextId,
            content: content,
            unsigned: unsigned)
    }

    private mutating func textEvent(user: String, body: String) -> MessageEvent {
        nextId += 1
        return MessageEvent(
            type: "m.room.message",
            eventId: EventId(unchecked: "$msg\(nextId):x"),
            sender: UserId(unchecked: user),
            originServerTs: 1_700_000_000_000 + nextId,
            content: [
                "msgtype": .string("m.text"),
                "body": .string(body),
            ])
    }

    private func rendered(events: [MessageEvent]) -> [ObservableTimelineEvent] {
        ObservableTimelineEvent.render(events)
    }

    @Test("Initial join carrying a profile renders as a join, not a profile change")
    func initialJoinWithProfile() {
        let event = messageEvent(
            type: "m.room.member",
            sender: UserId(unchecked: "@cresh:x"),
            stateKey: "@cresh:x",
            content: [
                "membership": .string("join"),
                "displayname": .string("Cresh"),
            ])
        let wrapper = ObservableTimelineEvent.make(from: event, localUser: nil)
        #expect(wrapper.kind == .state(
            type: "m.room.member", description: "Cresh joined"))
        #expect(wrapper.senderDisplayName == "Cresh")
    }

    @Test("Invite target resolves from event content when state is unknown")
    func inviteTargetFromContent() {
        let event = messageEvent(
            type: "m.room.member",
            sender: UserId(unchecked: "@alice:x"),
            stateKey: "@bob:x",
            content: [
                "membership": .string("invite"),
                "displayname": .string("Bob"),
            ])
        let wrapper = ObservableTimelineEvent.make(from: event, localUser: nil)
        #expect(wrapper.kind == .state(
            type: "m.room.member", description: "@alice:x invited Bob"))
        #expect(wrapper.targetDisplayName == "Bob")
        // The invite content describes the target, never the sender.
        #expect(wrapper.senderDisplayName == nil)
    }

    @Test("Rejoin after a leave renders as a join even when it sets a profile")
    func rejoinWithProfile() {
        let event = messageEvent(
            type: "m.room.member",
            sender: UserId(unchecked: "@cresh:x"),
            stateKey: "@cresh:x",
            content: [
                "membership": .string("join"),
                "displayname": .string("Cresh"),
            ],
            unsigned: ["prev_content": .object([
                "membership": .string("leave"),
            ])])
        let wrapper = ObservableTimelineEvent.make(from: event, localUser: nil)
        #expect(wrapper.kind == .state(
            type: "m.room.member", description: "Cresh joined"))
    }

    @Test("Genuine rename on a join-to-join transition stays a profile change")
    func genuineRename() {
        let event = messageEvent(
            type: "m.room.member",
            sender: UserId(unchecked: "@alice:x"),
            stateKey: "@alice:x",
            content: [
                "membership": .string("join"),
                "displayname": .string("Alicia"),
            ],
            unsigned: ["prev_content": .object([
                "membership": .string("join"),
                "displayname": .string("Alice"),
            ])])
        let wrapper = ObservableTimelineEvent.make(from: event, localUser: nil)
        if case .profileChange = wrapper.kind {
        } else {
            Issue.record("Expected .profileChange, got \(wrapper.kind)")
        }
    }

    @Test("Join followed by an immediate profile set coalesces into one join row")
    func joinThenProfileSet() async {
        var harness = self
        let join = harness.memberEvent(user: "@cresh:x", membership: "join")
        let profile = harness.memberEvent(
            user: "@cresh:x", membership: "join", displayName: "Cresh",
            prevMembership: "join")
        let timeline = await harness.rendered(events: [join, profile])
        #expect(timeline.count == 1)
        #expect(timeline[0].kind == .state(
            type: "m.room.member", description: "@cresh:x joined"))
    }

    @Test("Messages from others between join and profile set do not break coalescing")
    func interleavedMessages() async {
        var harness = self
        let join = harness.memberEvent(user: "@cresh:x", membership: "join")
        let chat = harness.textEvent(user: "@alice:x", body: "welcome!")
        let profile = harness.memberEvent(
            user: "@cresh:x", membership: "join", displayName: "Cresh",
            prevMembership: "join")
        let timeline = await harness.rendered(events: [join, chat, profile])
        #expect(timeline.count == 2)
        #expect(timeline[0].kind == .state(
            type: "m.room.member", description: "@cresh:x joined"))
    }

    @Test("Profile change after the user speaks stays visible")
    func renameAfterActivity() async {
        var harness = self
        let join = harness.memberEvent(user: "@alice:x", membership: "join")
        let chat = harness.textEvent(user: "@alice:x", body: "hello")
        let rename = harness.memberEvent(
            user: "@alice:x", membership: "join", displayName: "Alicia",
            prevMembership: "join", prevDisplayName: "Alice")
        let timeline = await harness.rendered(events: [join, chat, rename])
        #expect(timeline.count == 3)
        if case .profileChange = timeline[2].kind {
        } else {
            Issue.record("Expected .profileChange, got \(timeline[2].kind)")
        }
    }

    @Test("Profile changes from other users are never folded into a join")
    func otherUserUnaffected() async {
        var harness = self
        let join = harness.memberEvent(user: "@cresh:x", membership: "join")
        let rename = harness.memberEvent(
            user: "@alice:x", membership: "join", displayName: "Alicia",
            prevMembership: "join", prevDisplayName: "Alice")
        let timeline = await harness.rendered(events: [join, rename])
        #expect(timeline.count == 2)
    }

    @Test("Leave ends the fresh-join window")
    func leaveEndsWindow() async {
        var harness = self
        let join = harness.memberEvent(user: "@cresh:x", membership: "join")
        let leave = harness.memberEvent(
            user: "@cresh:x", membership: "leave", prevMembership: "join")
        let timeline = await harness.rendered(events: [join, leave])
        #expect(timeline.count == 2)
    }

    @Test("Profile-less leave resolves the name from pre-transition content")
    func leaveFromPrevContent() {
        var harness = self
        let leave = harness.memberEvent(
            user: "@cresh:x", membership: "leave",
            prevMembership: "join", prevDisplayName: "Cresh")
        let wrapper = ObservableTimelineEvent.make(from: leave, localUser: nil)
        #expect(wrapper.kind == .state(
            type: "m.room.member", description: "Cresh left"))
        #expect(wrapper.senderDisplayName == "Cresh")
    }

    @Test("Profile-less leave keeps the stored display name after sync state")
    func leaveKeepsStoredProfile() async {
        var harness = self
        let leave = harness.memberEvent(user: "@cresh:x", membership: "leave")
        // Sync state kept the profile despite the bare leave event.
        let members = [UserId(unchecked: "@cresh:x"): MemberContent(
            membership: .leave, displayname: "Cresh")]
        let wrapper = ObservableTimelineEvent.make(
            from: leave, localUser: nil, members: members)
        #expect(wrapper.kind == .state(
            type: "m.room.member", description: "Cresh left"))
        #expect(wrapper.senderDisplayName == "Cresh")
    }
}
