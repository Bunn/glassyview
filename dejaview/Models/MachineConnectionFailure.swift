import Foundation

/// A failed attempt to reach a saved Mac. It is shown on that Mac's card
/// rather than in a modal alert, so failures for several Macs never stack up
/// and each one stays next to the machine it describes.
struct MachineConnectionFailure: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// No route answered before the connection timeout.
        case unresponsive
        /// There was no saved or discovered address to try.
        case noAddress
        /// Fast Connection is turned off in this build.
        case unavailable
        /// A wake packet was sent but the Mac never became reachable.
        case didNotWake
        /// The wake packet itself could not be sent.
        case wakeNotSent
        /// Any other transport, authentication or video failure.
        case other
    }

    enum PrimaryAction: Equatable, Sendable {
        case retry
        case edit
    }

    /// A fresh identifier for every failure, so a repeated failure with the
    /// same text still replays the card's attention animation.
    let id = UUID()
    let kind: Kind
    /// A short reason shown in bold on the card.
    let headline: String
    /// One sentence saying what to check next.
    let suggestion: String
    /// A longer explanation, including the routes tried, shown on request.
    let details: String

    var primaryAction: PrimaryAction {
        switch kind {
        case .noAddress, .unavailable:
            .edit
        case .unresponsive, .didNotWake, .wakeNotSent, .other:
            .retry
        }
    }

    var symbolName: String {
        switch kind {
        case .unresponsive:
            "wifi.exclamationmark"
        case .noAddress:
            "mappin.slash"
        case .unavailable:
            "bolt.slash"
        case .didNotWake:
            "moon.zzz"
        case .wakeNotSent:
            "antenna.radiowaves.left.and.right.slash"
        case .other:
            "exclamationmark.triangle"
        }
    }
}

extension MachineConnectionFailure {
    /// - Parameters:
    ///   - triedRoutes: Human-readable routes, in the order they were tried.
    ///   - isMachineReachable: Whether the Mac answered the background
    ///     reachability probe, which separates "asleep or offline" from
    ///     "online but Glassy Desk is not answering".
    ///   - triedTailscale: Whether any route was a Tailscale address.
    static func unresponsive(
        triedRoutes: [String],
        timeoutSeconds: Int,
        isMachineReachable: Bool,
        triedTailscale: Bool
    ) -> Self {
        let suggestion = isMachineReachable
            ? String(localized: "The Mac is online. Open Glassy Desk on it, then try again.")
            : String(localized: "Make sure the Mac is awake and Glassy Desk is open.")

        var details = triedRoutes.isEmpty
            ? String(localized: "No answer within \(timeoutSeconds) seconds.")
            : String(localized: "Tried \(triedRoutes.formatted(.list(type: .and))) for \(timeoutSeconds) seconds without an answer.")
        if triedTailscale {
            details += " " + String(localized: "Away from home? Check that Tailscale is connected on both devices.")
        }

        return Self(
            kind: .unresponsive,
            headline: String(localized: "Didn't respond"),
            suggestion: suggestion,
            details: details
        )
    }

    static func noAddress(machineName: String) -> Self {
        Self(
            kind: .noAddress,
            headline: String(localized: "No address to try"),
            suggestion: String(localized: "Scan its Glassy Desk QR code or add an address."),
            details: String(localized: "\(machineName) has no saved address and wasn't found on this network. Add an address reachable through your local network or a VPN such as Tailscale.")
        )
    }

    static var fastConnectionUnavailable: Self {
        Self(
            kind: .unavailable,
            headline: String(localized: "Fast Connection unavailable"),
            suggestion: String(localized: "Switch this Mac to Screen Sharing in Edit."),
            details: String(localized: "Fast Connection is not available in this build.")
        )
    }

    static func didNotWake(machineName: String) -> Self {
        Self(
            kind: .didNotWake,
            headline: String(localized: "Didn't wake up"),
            suggestion: String(localized: "Check “Wake for network access” on the Mac."),
            details: String(localized: "The wake signal was sent, but \(machineName) didn't come online within one minute. Wake on LAN only works when both devices are on the same local network.")
        )
    }

    static func wakeNotSent(errorDescription: String) -> Self {
        Self(
            kind: .wakeNotSent,
            headline: String(localized: "Couldn't send wake signal"),
            suggestion: String(localized: "Check that Local Network access is on for Glassy Desk."),
            details: errorDescription
        )
    }

    static func other(description: String, recoverySuggestion: String?) -> Self {
        Self(
            kind: .other,
            headline: String(localized: "Couldn't connect"),
            suggestion: description,
            details: recoverySuggestion ?? description
        )
    }
}
