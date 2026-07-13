import Foundation

/// Resolves the rendering engine for an address-bar navigation. A URL rule is an explicit user
/// decision and wins first. Otherwise, navigation inside one profile keeps the tab's current
/// engine—including when leaving its dashboard—while cross-profile routing uses the destination
/// profile's preference.
public enum AddressNavigationEnginePolicy {
    public static func resolve(
        ruledEngineID: RenderingEngineID?,
        currentProfileID: ProfileID,
        currentEngineID: RenderingEngineID,
        targetProfileID: ProfileID,
        targetPreferredEngineID: RenderingEngineID
    ) -> RenderingEngineID {
        ruledEngineID
            ?? (targetProfileID == currentProfileID ? currentEngineID : targetPreferredEngineID)
    }
}
