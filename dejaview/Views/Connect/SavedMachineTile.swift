import SwiftUI

struct SavedMachineTile: View {
    let machine: SavedMachine
    let reachabilityStatus: MachineReachabilityStatus
    let isWaking: Bool
    var isConnecting = false
    var failure: MachineConnectionFailure?
    let connect: () -> Void
    let wakeAndConnect: (() -> Void)?
    let cancelWake: () -> Void
    let edit: () -> Void
    let delete: () -> Void
    var dismissFailure: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isMachineOptionsPresented = false
    @State private var isShowingFailureDetails = false
    @State private var shakeCount = 0

    private var isBusy: Bool { isWaking || isConnecting }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            machineRow

            if let failure {
                MachineConnectionFailurePanel(
                    failure: failure,
                    isShowingDetails: $isShowingFailureDetails,
                    retry: connect,
                    edit: edit,
                    dismiss: dismissFailure
                )
                .padding(.top, 12)
                .transition(.asymmetric(
                    insertion: .move(edge: .top).combined(with: .opacity),
                    removal: .opacity
                ))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 76, alignment: .topLeading)
        .glassPanel(cornerRadius: 24, isInteractive: true)
        .keyframeAnimator(initialValue: 0.0, trigger: shakeCount) { content, offset in
            content.offset(x: offset)
        } keyframes: { _ in
            KeyframeTrack {
                CubicKeyframe(-9, duration: 0.06)
                CubicKeyframe(8, duration: 0.08)
                CubicKeyframe(-6, duration: 0.08)
                CubicKeyframe(4, duration: 0.08)
                CubicKeyframe(-2, duration: 0.07)
                SpringKeyframe(0, duration: 0.2)
            }
        }
        .sensoryFeedback(.error, trigger: failure?.id) { _, newValue in newValue != nil }
        .animation(.spring(duration: 0.4, bounce: 0.25), value: failure?.id)
        .animation(.snappy, value: isBusy)
        .onChange(of: failure?.id) { _, newValue in
            isShowingFailureDetails = false
            if newValue != nil, !reduceMotion {
                shakeCount += 1
            }
        }
    }

    private var machineRow: some View {
        HStack(spacing: 12) {
            Button(action: connectIfIdle) {
                HStack(spacing: 14) {
                    Image(systemName: "desktopcomputer")
                        .font(.title3)
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.tint)
                        .frame(width: 44, height: 44)
                        .background(.tint.opacity(0.14), in: Circle())

                    VStack(alignment: .leading, spacing: 3) {
                        Text(machine.displayName)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text(machine.subtitle)
                            .font(.subheadline.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        ReachabilityStatusBadge(status: reachabilityStatus)
                    }

                    Spacer(minLength: 8)

                    if isBusy {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 24, height: 24)
                            .transition(.scale.combined(with: .opacity))
                    } else {
                        Image(systemName: "play.circle.fill")
                            .font(.title3)
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(.tint)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(primaryActionAccessibilityHint)

            Button("Machine Options",
                   systemImage: "ellipsis.circle",
                   action: showMachineOptions)
            .labelStyle(.iconOnly)
            .font(.title3)
            .symbolRenderingMode(.hierarchical)
            .frame(width: 44, height: 44)
            .contentShape(Circle())
            .buttonStyle(.plain)
            .confirmationDialog("Machine Options",
                                isPresented: $isMachineOptionsPresented,
                                titleVisibility: .hidden) {
                machineActions
            }
        }
    }

    @ViewBuilder
    private var machineActions: some View {
        if isWaking {
            Button("Cancel Wake Attempt", systemImage: "xmark.circle", action: cancelWake)
        } else if let wakeAndConnect {
            Button("Wake and Connect", systemImage: "power", action: wakeAndConnect)
        }

        Button("Edit", systemImage: "slider.horizontal.3", action: edit)

        Button("Delete", systemImage: "trash", role: .destructive, action: delete)
    }

    /// Ignores taps while waking or connecting instead of disabling the
    /// button, so the card stays at full strength while it works.
    private func connectIfIdle() {
        guard !isBusy else { return }
        connect()
    }

    private func showMachineOptions() {
        isMachineOptionsPresented = true
    }

    private var primaryActionAccessibilityHint: String {
        if isWaking {
            String(localized: "Waiting for this Mac to wake.")
        } else if isConnecting {
            String(localized: "Connecting to this Mac.")
        } else if wakeAndConnect != nil && reachabilityStatus != .reachable {
            String(localized: "Wakes this Mac if needed, then connects.")
        } else {
            String(localized: "Connects to this saved machine.")
        }
    }
}

/// The inline replacement for a connection-failure alert: what went wrong,
/// what to check, and the next step, all on the affected Mac's card.
private struct MachineConnectionFailurePanel: View {
    let failure: MachineConnectionFailure
    @Binding var isShowingDetails: Bool
    let retry: () -> Void
    let edit: () -> Void
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: failure.symbolName)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.red)
                    .frame(width: 28, height: 28)
                    .background(.red.opacity(0.14), in: Circle())
                    .symbolEffect(.bounce, value: failure.id)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(failure.headline)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)

                    Text(failure.suggestion)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if isShowingDetails {
                        Text(failure.details)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .padding(.top, 4)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .accessibilityElement(children: .combine)

                Spacer(minLength: 0)

                Button("Dismiss", systemImage: "xmark", action: dismiss)
                    .labelStyle(.iconOnly)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
                    .buttonStyle(.plain)
            }

            HStack(spacing: 8) {
                switch failure.primaryAction {
                case .retry:
                    Button("Try Again", systemImage: "arrow.clockwise", action: retry)
                        .buttonStyle(.glassProminent)
                    Button("Edit", action: edit)
                        .buttonStyle(.glass)
                case .edit:
                    Button("Edit Mac", systemImage: "slider.horizontal.3", action: edit)
                        .buttonStyle(.glassProminent)
                }

                Spacer(minLength: 0)

                if failure.details != failure.suggestion {
                    Button(isShowingDetails ? "Less" : "Details") {
                        withAnimation(.snappy) {
                            isShowingDetails.toggle()
                        }
                    }
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.borderless)
                }
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.red.opacity(0.18), lineWidth: 1)
        }
    }
}

#Preview("Connection states") {
    ScrollView {
        VStack(spacing: 16) {
            SavedMachineTile(
                machine: SavedMachine(name: "M4Duck", host: "M4Duck.local", port: GlassyStreamEndpoint.defaultPort,
                                      username: "", connectionMode: .glassyStream),
                reachabilityStatus: .reachable,
                isWaking: false,
                isConnecting: true,
                connect: {}, wakeAndConnect: nil, cancelWake: {}, edit: {}, delete: {}
            )

            SavedMachineTile(
                machine: SavedMachine(name: "mini", host: "mini", port: GlassyStreamEndpoint.defaultPort,
                                      username: "", connectionMode: .glassyStream),
                reachabilityStatus: .unreachable,
                isWaking: false,
                failure: .unresponsive(
                    triedRoutes: ["mini:51515", "192.168.1.40:51515", "100.101.12.7:51515"],
                    timeoutSeconds: 8,
                    isMachineReachable: false,
                    triedTailscale: true
                ),
                connect: {}, wakeAndConnect: nil, cancelWake: {}, edit: {}, delete: {}
            )

            SavedMachineTile(
                machine: SavedMachine(name: "m1stadium", host: "", port: GlassyStreamEndpoint.defaultPort,
                                      username: "", connectionMode: .glassyStream),
                reachabilityStatus: .unreachable,
                isWaking: false,
                failure: .noAddress(machineName: "m1stadium"),
                connect: {}, wakeAndConnect: nil, cancelWake: {}, edit: {}, delete: {}
            )
        }
        .padding()
    }
    .background(Color(.systemGroupedBackground))
}
