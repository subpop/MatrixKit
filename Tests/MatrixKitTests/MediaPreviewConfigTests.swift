import Foundation
import Testing

@testable import MatrixKit

@Suite("Media preview configuration")
struct MediaPreviewConfigTests {
    @Test("Each property resolves room, then global, then on")
    func resolution() {
        let room = MediaPreviewConfig(mediaPreviews: .on)
        let global = MediaPreviewConfig(mediaPreviews: .off, inviteAvatars: .off)
        // The spec's worked example.
        #expect(MediaPreviewConfig.resolved(global: global, room: room)
            == .init(mediaPreviews: .on, inviteAvatars: .off))
        #expect(MediaPreviewConfig.resolved(global: global, room: nil)
            == .init(mediaPreviews: .off, inviteAvatars: .off))
        #expect(MediaPreviewConfig.resolved(global: nil, room: nil)
            == .init(mediaPreviews: .on, inviteAvatars: .on))
        #expect(MediaPreviewConfig.resolved(global: MediaPreviewConfig(), room: room)
            == .init(mediaPreviews: .on, inviteAvatars: .on))
    }

    @Test("Unrecognised values read as off; absent ones stay unset", arguments: [
        (["media_previews": AnyCodable.string("blurred")], MediaPreviewConfig(mediaPreviews: .off)),
        (["invite_avatars": AnyCodable.int(1)], MediaPreviewConfig(inviteAvatars: .off)),
        (["media_previews": AnyCodable.string("private")], MediaPreviewConfig(mediaPreviews: .private)),
        ([:], MediaPreviewConfig()),
    ])
    func parsing(content: [String: AnyCodable], expected: MediaPreviewConfig) {
        #expect(MediaPreviewConfig(content: content) == expected)
    }

    @Test("Private means invite, knock or restricted join rules", arguments: [
        ("invite", true), ("knock", true), ("restricted", true),
        ("knock_restricted", true), ("public", false), ("private", false),
    ])
    func privateRooms(joinRule: String, isPrivate: Bool) {
        #expect(MediaPreviewConfig.isPrivate(joinRule: joinRule) == isPrivate)
        let resolved = MediaPreviewConfig.Resolved(mediaPreviews: .private, inviteAvatars: .on)
        #expect(resolved.showsMediaPreviews(joinRule: joinRule) == isPrivate)
    }

    @Test("Rooms without a known join rule are public")
    func unknownJoinRule() {
        let resolved = MediaPreviewConfig.Resolved(mediaPreviews: .private, inviteAvatars: .on)
        #expect(!resolved.showsMediaPreviews(joinRule: nil))
        #expect(MediaPreviewConfig.Resolved(mediaPreviews: .on, inviteAvatars: .on)
            .showsMediaPreviews(joinRule: nil))
        #expect(!MediaPreviewConfig.Resolved(mediaPreviews: .off, inviteAvatars: .on)
            .showsMediaPreviews(joinRule: "invite"))
    }
}
