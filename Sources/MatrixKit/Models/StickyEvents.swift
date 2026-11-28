/// MSC4354 sticky-event wire names.
///
/// Matrix v1.20 specifies sticky events under unprefixed names (`sticky`,
/// `sticky_duration_ms`, `sticky_duration_remaining_ms`, `sticky_key`),
/// but servers so far advertise only the unstable `org.matrix.msc4354`
/// feature and serve the unstable names below. Switch to the v1.20 names
/// once supported servers advertise v1.20. `MessageEvent` and
/// `JoinedRoomSync` repeat `eventField` and `syncSection` as `CodingKeys`
/// literals; `StickyEventTests` keeps them in step.
public enum StickyEvents {
    /// `unstable_features` flag for servers supporting sticky events.
    public static let unstableFeature = "org.matrix.msc4354"
    /// `PUT /send` query parameter requesting stickiness.
    public static let sendQueryParameter = "org.matrix.msc4354.sticky_duration_ms"
    /// `/delayed_event` body field requesting stickiness.
    public static let delayedEventBodyField = "org.matrix.msc4354.sticky_duration_ms"
    /// Top-level PDU object carrying `duration_ms`.
    public static let eventField = "msc4354_sticky"
    /// `/sync` section with sticky events from before the timeline.
    public static let syncSection = "msc4354_sticky"
    /// `unsigned` field with the milliseconds of stickiness left.
    public static let remainingDurationField = "msc4354_sticky_duration_ttl_ms"
    /// `content` key that places an event in an ephemeral map.
    public static let contentKey = "msc4354_sticky_key"
}
