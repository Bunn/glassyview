import SwiftUI
import OSLog

struct ContentView<Session: RemoteSessionControlling,
                   Browser: BonjourBrowsing,
                   Store: MachineStoring,
                   Router: AppIntentRouting>: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.analyticsTracker) private var analytics
    @Environment(\.funnelMilestoneTracker) private var funnelMilestones

    @StateObject private var session: Session
    @StateObject private var glassySession: GlassyStreamRemoteSession
    @Environment(SubscriptionStore.self) private var subscriptionStore

    @State private var browser: Browser
    @State private var store: Store
    @State private var intentRouter: Router
    @State private var networkPathObserver = NetworkPathObserver()
    @State private var glassyHostBrowser = GlassyHostBrowser()
    private let wakeOnLANSender: any WakeOnLANSending
    private let widgetSnapshotPublisher: any WidgetSnapshotPublishing

    @State private var selectedSection: ConnectSection? = .hosts
    @State private var searchText = ""

    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @State private var isOnboardingPresented = false
    @State private var isSessionPresented = false
    @State private var isSettingsPresented = false
    @State private var releaseAnnouncement: ReleaseAnnouncement?

    @State private var machineEditorRequest: MachineEditorRequest?
    @State private var addMachineRequest: AddMachineRequest?
    @State private var pendingConnectionMachine: SavedMachine?
    @State private var pendingConnectionPassword = ""
    @State private var glassyPairingRequest: GlassyStreamPairingRequest?
    @State private var preparedGlassySession: PreparedGlassySession?
    @State private var glassyConnectTask: Task<Void, Never>?
    @State private var pendingDeletionMachine: SavedMachine?
    @State private var isDeleteConfirmationPresented = false
    @State private var isDeletionFailurePresented = false
    @State private var isClearRecentConnectionsConfirmationPresented = false
    @State private var sessionMachine: SavedMachine?
    @State private var sessionPreferences = SessionPreferences.default
    @State private var sessionHistoryContext: SessionHistoryContext?
    @State private var machineReachabilityStatuses: [UUID: MachineReachabilityStatus] = [:]
    @State private var machineReachabilityEndpoints: [UUID: String] = [:]
    @State private var reachabilityProbeGeneration = 0
    @State private var shouldSkipNextSceneActiveRefresh = true
    @State private var wakingMachineID: UUID?
    @State private var wakeRequestID: UUID?
    @State private var wakeTask: Task<Void, Never>?
    /// Connection failures shown inline on each saved Mac's card.
    @State private var connectionFailures: [UUID: MachineConnectionFailure] = [:]
    @State private var connectingMachineID: UUID?
    @State private var failureScrollTarget: UUID?
    @State private var pictureInPictureSuspensionTask: Task<Void, Never>?

    private let appleScreenSharingHelpURL = URL(string: "https://support.apple.com/guide/mac-help/turn-screen-sharing-on-or-off-mh11848/mac")!
    private let reachabilityRefreshInterval: Duration = .seconds(30)
    private let wakeReachabilityAttemptCount = 20
    private let wakeReachabilityPollInterval: Duration = .seconds(2)

    init(dependencies: AppDependencies<Session, Browser, Store, Router>) {
        _session = StateObject(wrappedValue: dependencies.makeSession())
        _glassySession = StateObject(wrappedValue: GlassyStreamRemoteSession())
        _browser = State(initialValue: dependencies.makeBrowser())
        _store = State(initialValue: dependencies.makeStore())
        _intentRouter = State(initialValue: dependencies.makeIntentRouter())
        wakeOnLANSender = dependencies.wakeOnLANSender
        widgetSnapshotPublisher = dependencies.widgetSnapshotPublisher
    }

    var body: some View {
        NavigationSplitView {
            ConnectSidebarView(selection: $selectedSection,
                               hostCount: store.machines.count + resolvedServices.count,
                               recentCount: store.recentConnections.count,
                               nearbyCount: resolvedServices.count)
        } detail: {
            detailRoot
        }
        .navigationSplitViewStyle(.balanced)
        .alert("Could Not Forget Mac", isPresented: $isDeletionFailurePresented) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The local pairing credentials could not be removed from Keychain. The saved Mac has been kept. Unlock your device and try again.")
        }
        .fullScreenCover(isPresented: $isSessionPresented, onDismiss: handleSessionDismissed) {
            if sessionMachine?.connectionMode == .glassyStream {
                SessionView(session: glassySession,
                            preferences: $sessionPreferences,
                            sessionTitle: sessionMachine?.displayName ?? "Remote Mac",
                            glassyStream: glassySession.controller)
            } else {
                SessionView(session: session,
                            preferences: $sessionPreferences,
                            sessionTitle: sessionMachine?.displayName ?? "Remote Mac")
            }
        }
        .fullScreenCover(isPresented: $isOnboardingPresented) {
            NavigationStack {
                OnboardingView(onComplete: completeOnboarding)
            }
            .interactiveDismissDisabled()
        }
        .sheet(item: $releaseAnnouncement) { announcement in
            ReleaseAnnouncementView(announcement: announcement)
        }
        .sheet(isPresented: $isSettingsPresented) {
            NavigationStack {
                SettingsView()
                    .environment(glassyHostBrowser)
                    .navigationTitle("Settings")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done", systemImage: "checkmark", action: dismissSettings)
                        }
                    }
            }
        }
        .sheet(item: $machineEditorRequest, onDismiss: connectPendingMachine) { request in
            EditMachineView(store: store,
                            machine: request.machine,
                            password: request.password,
                            glassyHostBrowser: glassyHostBrowser,
                            discoveredService: request.discoveredService,
                            connectAfterDismiss: queueConnectionAfterEditor)
        }
        .sheet(item: $addMachineRequest, onDismiss: finishAddingMachine) { request in
            AddMachineView(
                store: store,
                browser: browser,
                machine: request.machine,
                initialCandidate: request.candidate,
                startsWithScreenSharing: request.startsWithScreenSharing,
                pairAndConnect: { candidate, credential in
                    try await pairGlassyStream(
                        candidate: candidate,
                        bootstrapCredential: credential,
                        request: GlassyStreamPairingRequest(
                            machine: request.machine, vncPassword: "", savesNewMachine: true
                        )
                    )
                },
                connectScreenSharing: queueConnectionAfterEditor
            )
            .environment(glassyHostBrowser)
        }
        .sheet(item: $glassyPairingRequest, onDismiss: finishGlassyPairing) { request in
            GlassyStreamPairingView(
                machine: request.machine,
                initialErrorMessage: request.initialErrorMessage,
                fixedCandidate: request.fixedCandidate,
                startsWithScanner: request.startsWithScanner,
                restrictsScannedEndpoint: store.contains(request.machine)
            ) { candidate, bootstrapCredential in
                try await pairGlassyStream(
                    candidate: candidate,
                    bootstrapCredential: bootstrapCredential,
                    request: request
                )
            }
            .environment(glassyHostBrowser)
        }
        .alert("Delete Machine?",
               isPresented: $isDeleteConfirmationPresented,
               presenting: pendingDeletionMachine) { machine in
            Button("Delete", role: .destructive) {
                delete(machine)
            }

            Button("Cancel", role: .cancel) {
                pendingDeletionMachine = nil
            }
        } message: { machine in
            Text("This removes \(machine.displayName) from your saved machines.")
        }
        .onAppear {
            AppLog.ui.info("Connect view appeared; starting nearby Mac discovery")
            browser.start()
            glassyHostBrowser.start()
            networkPathObserver.start()
            presentOnboardingIfNeeded()
            handlePendingIntentRequest()

            if scenePhase == .active {
                shouldSkipNextSceneActiveRefresh = false
            }
        }
        .onDisappear {
            glassyHostBrowser.stop()
            networkPathObserver.stop()
        }
        .onChange(of: intentRouter.request) { _, request in
            guard let request else { return }
            handleIntentRequest(request)
        }
        .onChange(of: intentRouter.disconnectGeneration) { _, _ in
            disconnectFromIntent()
        }
        .onOpenURL(perform: handleWidgetURL)
        .onChange(of: session.status) { _, status in
            guard sessionMachine?.connectionMode == .vnc else { return }
            handleSessionStatusChanged(status)
        }
        .onChange(of: glassySession.status) { _, status in
            guard sessionMachine?.connectionMode == .glassyStream else { return }
            handleSessionStatusChanged(status)
        }
        .onChange(of: selectedSection) { _, section in
            logSectionSelection(section)
        }
        .onChange(of: networkPathObserver.snapshot) { oldSnapshot, newSnapshot in
            guard oldSnapshot != nil, let newSnapshot else { return }

            Task {
                await refreshForNetworkPathChange(newSnapshot)
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                suspendGlassyForBackground()
                return
            }

            guard newPhase == .active else { return }

            pictureInPictureSuspensionTask?.cancel()
            pictureInPictureSuspensionTask = nil
            // Returning to the app shows the session full size again.
            RemotePictureInPictureCoordinator.shared.stop()
            handlePendingIntentRequest()

            let resumedGlassySession = glassySession.resumeAfterBackground()
            if resumedGlassySession {
                AppLog.ui.info("Resuming the presented Glassy Stream after foregrounding")
            }

            guard !shouldSkipNextSceneActiveRefresh else {
                shouldSkipNextSceneActiveRefresh = false
                AppLog.ui.debug("Skipping initial scene active machine refresh")
                return
            }

            Task {
                await refreshMachineList(reason: "sceneBecameActive", marksMachinesChecking: false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: RemotePictureInPictureCoordinator.didStopNotification)) { _ in
            // Closing the floating window while the app is in the background
            // ends the only reason to keep the connection open.
            guard UIApplication.shared.applicationState == .background else { return }
            suspendGlassyForBackground(allowsPictureInPictureGrace: false)
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await presentReleaseAnnouncementIfDue()
        }
        .task(id: machineReachabilitySignature) {
            await monitorSavedMachineReachability()
        }
    }

    private func suspendGlassyForBackground(allowsPictureInPictureGrace: Bool = true) {
        let isAddingGlassyConnection = addMachineRequest != nil
            && (glassySession.status == .connecting || preparedGlassySession != nil)
        let hasActiveGlassyWork = glassyConnectTask != nil
            || glassyPairingRequest != nil
            || isAddingGlassyConnection
            || preparedGlassySession != nil
            || sessionMachine?.connectionMode == .glassyStream
        guard hasActiveGlassyWork else { return }

        if sessionMachine?.connectionMode == .glassyStream,
           deferSuspensionForPictureInPicture(allowsGrace: allowsPictureInPictureGrace) {
            return
        }

        if sessionMachine?.connectionMode == .glassyStream,
           glassySession.suspendForBackground() {
            AppLog.ui.info("Suspending the presented Glassy Stream while the app is in the background")
            return
        }

        AppLog.ui.info("Cancelling an unfinished Glassy Stream connection because the app entered the background")
        glassyConnectTask?.cancel()
        glassyConnectTask = nil
        glassyPairingRequest = nil
        if isAddingGlassyConnection { addMachineRequest = nil }
        preparedGlassySession = nil
        glassySession.disconnect()
    }

    /// Keeps a presented Fast Connection open while it plays in Picture in
    /// Picture. AVKit may open the window just after the scene reaches the
    /// background, so an expected automatic start gets a short grace period.
    private func deferSuspensionForPictureInPicture(allowsGrace: Bool) -> Bool {
        let pictureInPicture = RemotePictureInPictureCoordinator.shared
        if pictureInPicture.keepsSessionAlive {
            AppLog.ui.info("Keeping the Glassy Stream open for Picture in Picture")
            return true
        }
        guard allowsGrace, pictureInPicture.mayStartAutomatically else { return false }
        guard pictureInPictureSuspensionTask == nil else { return true }

        // Hold a background assertion so the grace period cannot be frozen
        // mid-way and finish only after the person returns.
        let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Picture in Picture grace")
        pictureInPictureSuspensionTask = Task { @MainActor in
            defer {
                if backgroundTask != .invalid {
                    UIApplication.shared.endBackgroundTask(backgroundTask)
                }
            }
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            pictureInPictureSuspensionTask = nil
            guard UIApplication.shared.applicationState == .background,
                  !RemotePictureInPictureCoordinator.shared.keepsSessionAlive else { return }
            suspendGlassyForBackground(allowsPictureInPictureGrace: false)
        }
        return true
    }

    // MARK: - Detail

    private var currentSection: ConnectSection {
        selectedSection ?? .hosts
    }

    private var detailView: some View {
        connectDetailView
    }

    private var detailRoot: some View {
        detailView
            .navigationTitle(currentSection.title)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText,
                        placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Search")
            .toolbar {
                detailToolbar
            }
    }

    @ToolbarContentBuilder
    private var detailToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            if currentSection != .recents {
                Button("Add Mac", systemImage: "plus", action: addMachine)
                    .accessibilityIdentifier("connection.add-mac")
            }

            Menu("More", systemImage: "ellipsis.circle") {
                if currentSection == .recents {
                    Button("Refresh Recents", systemImage: "arrow.clockwise", action: refreshRecentConnections)

                    Button("Clear Recent Sessions",
                           systemImage: "trash",
                           role: .destructive,
                           action: confirmClearRecentConnections)
                        .disabled(store.recentConnections.isEmpty)
                } else {
                    Button("Refresh Machines", systemImage: "arrow.clockwise", action: refreshMachines)
                }

                Divider()
                Button("Settings", systemImage: "gearshape", action: openSettings)
            }
            .confirmationDialog("Clear Recent Sessions?",
                                isPresented: $isClearRecentConnectionsConfirmationPresented,
                                titleVisibility: .visible) {
                Button("Clear All", role: .destructive, action: clearRecentConnections)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This permanently removes all connection history.")
            }
        }
    }

    private var connectDetailView: some View {
        ZStack {
            Color(.systemGroupedBackground)
                .ignoresSafeArea()

            GeometryReader { geometry in
                ScrollViewReader { proxy in
                    ScrollView {
                        detailContentStack(availableWidth: max(1, min(geometry.size.width, 1280) - 40))
                    }
                    .refreshable {
                        await refreshCurrentSection()
                    }
                    .onChange(of: failureScrollTarget) { _, machineID in
                        guard let machineID else { return }
                        withAnimation(.smooth) {
                            proxy.scrollTo(machineID, anchor: .center)
                        }
                        failureScrollTarget = nil
                    }
                }
            }
        }
    }

    private func detailContentStack(availableWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            ConnectHeaderView(section: currentSection)

            switch currentSection {
            case .hosts:
                hostsContent(availableWidth: availableWidth)
            case .recents:
                RecentConnectionsView(entries: filteredRecentConnections,
                                      availableWidth: availableWidth,
                                      isSearching: isSearching,
                                      canReconnectDirectly: canReconnectDirectly(to:),
                                      connect: connect(to:),
                                      delete: deleteRecentConnection(_:))
            case .nearby:
                nearbyContent(availableWidth: availableWidth)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .frame(maxWidth: 1280, alignment: .leading)
    }

    @ViewBuilder
    private func hostsContent(availableWidth: CGFloat) -> some View {
        if filteredMachines.isEmpty && filteredServices.isEmpty {
            if hasUnresolvedServices && !isSearching {
                scanningPanel
            } else {
                unavailableHostsView
            }
        } else {
            hostGrid(availableWidth: availableWidth)
        }

        addMacPanel
    }

    @ViewBuilder
    private func nearbyContent(availableWidth: CGFloat) -> some View {
        if filteredServices.isEmpty {
            if isSearching {
                ContentUnavailableView.search
            } else {
                scanningPanel
            }
        } else {
            nearbyGrid(availableWidth: availableWidth)
        }
    }

    @ViewBuilder
    private func hostGrid(availableWidth: CGFloat) -> some View {
        GlassEffectContainer(spacing: 16) {
            hostGridContent(availableWidth: availableWidth)
        }
    }

    private func hostGridContent(availableWidth: CGFloat) -> some View {
        LazyVGrid(columns: gridColumns(availableWidth: availableWidth), alignment: .leading, spacing: 16) {
            ForEach(filteredMachines) { machine in
                SavedMachineTile(machine: machine,
                                 reachabilityStatus: reachabilityStatus(for: machine),
                                 isWaking: wakingMachineID == machine.id,
                                 isConnecting: glassyConnectTask != nil && connectingMachineID == machine.id,
                                 failure: connectionFailures[machine.id],
                                 connect: { connect(to: machine) },
                                 wakeAndConnect: wakeAction(for: machine),
                                 cancelWake: cancelWakeAttempt,
                                 edit: {
                                     clearConnectionFailure(for: machine)
                                     edit(machine)
                                 },
                                 delete: { confirmDelete(machine) },
                                 dismissFailure: { clearConnectionFailure(for: machine) })
                .id(machine.id)
            }

            ForEach(filteredServices) { service in
                let isGlassyHostDetected = matchingGlassyHost(for: service) != nil

                DiscoveredServiceTile(service: service,
                                      isGlassyHostDetected: isGlassyHostDetected) {
                    addMachine(for: service)
                }
            }
        }
    }

    @ViewBuilder
    private func nearbyGrid(availableWidth: CGFloat) -> some View {
        GlassEffectContainer(spacing: 16) {
            nearbyGridContent(availableWidth: availableWidth)
        }
    }

    private func nearbyGridContent(availableWidth: CGFloat) -> some View {
        LazyVGrid(columns: gridColumns(availableWidth: availableWidth), alignment: .leading, spacing: 16) {
            ForEach(filteredServices) { service in
                let isGlassyHostDetected = matchingGlassyHost(for: service) != nil

                DiscoveredServiceTile(service: service,
                                      isGlassyHostDetected: isGlassyHostDetected) {
                    addMachine(for: service)
                }
            }
        }
    }

    private var scanningPanel: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                ProgressView()

                VStack(alignment: .leading, spacing: 3) {
                    Text("Looking for Macs")
                        .font(.headline)

                    Text("Screen Sharing hosts appear here automatically.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }

            Link(destination: appleScreenSharingHelpURL) {
                Label("Not seeing your Mac?", systemImage: "questionmark.circle")
            }
            .buttonStyle(.glass)
        }
        .padding(20)
        .frame(maxWidth: .infinity, minHeight: 88, alignment: .leading)
        .glassPanel(cornerRadius: 28)
    }

    @ViewBuilder
    private var unavailableHostsView: some View {
        if isSearching {
            ContentUnavailableView.search
        } else {
            ContentUnavailableView("Your Macs Belong Here",
                                   systemImage: "rectangle.connected.to.line.below",
                                   description: Text("Add your Mac to keep your desktop within reach."))
                .padding(24)
                .frame(maxWidth: .infinity)
                .glassPanel(cornerRadius: 28)
        }
    }

    private var addMacPanel: some View {
        Button(action: addMachine) {
            Label("Add Mac", systemImage: "plus")
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 52)
        }
        .buttonStyle(.glassProminent)
        .accessibilityHint("Set up a connection to your Mac.")
        .accessibilityIdentifier("connection.add-mac.primary")
    }

    private func gridColumns(availableWidth: CGFloat) -> [GridItem] {
        if dynamicTypeSize.isAccessibilitySize {
            return [GridItem(.flexible(), alignment: .top)]
        }
        return [GridItem(.adaptive(minimum: min(300, availableWidth)), spacing: 16, alignment: .top)]
    }

    private var filteredMachines: [SavedMachine] {
        guard isSearching else { return store.machines }

        return store.machines.filter { machine in
            machine.displayName.localizedStandardContains(searchQuery) ||
            machine.subtitle.localizedStandardContains(searchQuery)
        }
    }

    private var filteredServices: [DiscoveredService] {
        guard isSearching else { return resolvedServices }

        return resolvedServices.filter { service in
            service.name.localizedStandardContains(searchQuery) ||
            service.host?.localizedStandardContains(searchQuery) == true
        }
    }

    private var filteredRecentConnections: [ConnectionHistoryEntry] {
        guard isSearching else { return store.recentConnections }

        return store.recentConnections.filter { entry in
            entry.displayName.localizedStandardContains(searchQuery) ||
            entry.subtitle.localizedStandardContains(searchQuery) ||
            entry.outcome.title.localizedStandardContains(searchQuery)
        }
    }

    private var resolvedServices: [DiscoveredService] {
        browser.services.filter(\.isResolved)
    }

    private var hasUnresolvedServices: Bool {
        browser.services.contains { !$0.isResolved }
    }

    private func matchingGlassyHost(
        for service: DiscoveredService
    ) -> DiscoveredGlassyHost? {
        guard FeatureFlags.isGlassyStreamEnabled else { return nil }
        return BonjourMachineMatcher.glassyHost(
            matching: service,
            among: glassyHostBrowser.hosts
        )
    }

    private var isSearching: Bool {
        !searchQuery.isEmpty
    }

    private var searchQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var machineReachabilitySignature: String {
        store.machines
            .map { "\($0.id.uuidString)|\(reachabilityEndpointKey(for: $0))" }
            .joined(separator: "\n")
    }

    // MARK: - Actions

    private func addMachine() {
        addMachineRequest = AddMachineRequest(
            machine: SavedMachine(
                name: "", host: "", port: GlassyStreamEndpoint.defaultPort,
                username: "", connectionMode: .glassyStream
            )
        )
    }

    private func addMachine(for service: DiscoveredService) {
        guard let serviceHost = service.host, let servicePort = service.port else {
            AppLog.ui.warning("Ignored unresolved nearby service '\(service.name, privacy: .public)'")
            return
        }

        if let glassyHost = matchingGlassyHost(for: service) {
            let machine = SavedMachine(name: service.name, host: "",
                                       port: GlassyStreamEndpoint.defaultPort, username: "",
                                       connectionMode: .glassyStream)
            let candidate = GlassyStreamEndpoint.candidates(for: machine, discoveredHosts: [glassyHost])
                .first { $0.source == .bonjour }
            addMachineRequest = AddMachineRequest(machine: machine, candidate: candidate)
            return
        }

        addMachineRequest = AddMachineRequest(
            machine: SavedMachine(name: service.name, host: serviceHost,
                                  port: servicePort, username: ""),
            startsWithScreenSharing: true
        )
    }

    private func finishAddingMachine() {
        addMachineRequest = nil
        if preparedGlassySession != nil {
            finishGlassyPairing()
        } else {
            glassySession.disconnect()
            connectPendingMachine()
        }
    }

    private func edit(_ machine: SavedMachine) {
        AppLog.ui.info("Opening Edit Machine sheet for '\(machine.displayName, privacy: .public)'")
        machineEditorRequest = MachineEditorRequest(
            machine: machine,
            password: store.password(for: machine),
            discoveredService: nil
        )
    }

    private func confirmDelete(_ machine: SavedMachine) {
        AppLog.ui.info("Showing delete confirmation for '\(machine.displayName, privacy: .public)'")
        pendingDeletionMachine = machine
        isDeleteConfirmationPresented = true
    }

    private func delete(_ machine: SavedMachine) {
        AppLog.ui.info("Deleting saved machine from card menu; id=\(machine.id.uuidString, privacy: .public) name=\(machine.displayName, privacy: .public)")
        pendingDeletionMachine = nil
        isDeleteConfirmationPresented = false

        guard store.delete(machine) else {
            isDeletionFailurePresented = true
            return
        }

        if machineEditorRequest?.machine.id == machine.id {
            machineEditorRequest = nil
        }

        if pendingConnectionMachine?.id == machine.id {
            pendingConnectionMachine = nil
            pendingConnectionPassword = ""
        }

        if wakingMachineID == machine.id {
            cancelWakeAttempt()
        }

        machineReachabilityStatuses[machine.id] = nil
        machineReachabilityEndpoints[machine.id] = nil
        connectionFailures[machine.id] = nil
    }

    private func refreshMachines() {
        Task {
            await refreshMachineList(reason: "toolbar", marksMachinesChecking: false)
        }
    }

    private func refreshRecentConnections() {
        AppLog.ui.info("Refreshing Recents; beforeCount=\(self.store.recentConnections.count, privacy: .public)")
        store.reload()
        AppLog.ui.info("Finished refreshing Recents; afterCount=\(self.store.recentConnections.count, privacy: .public) filteredCount=\(self.filteredRecentConnections.count, privacy: .public) searchActive=\(self.isSearching, privacy: .public)")
    }

    private func logSectionSelection(_ section: ConnectSection?) {
        let sectionName = section?.rawValue ?? "none"
        AppLog.ui.info("Connect section changed; section=\(sectionName, privacy: .public) recentCount=\(self.store.recentConnections.count, privacy: .public) filteredRecentCount=\(self.filteredRecentConnections.count, privacy: .public) searchActive=\(self.isSearching, privacy: .public)")
    }

    @MainActor
    private func refreshCurrentSection() async {
        if currentSection == .recents {
            refreshRecentConnections()
        } else {
            await refreshMachineList(reason: "pullToRefresh", marksMachinesChecking: false)
        }
    }

    private func confirmClearRecentConnections() {
        isClearRecentConnectionsConfirmationPresented = true
    }

    private func clearRecentConnections() {
        isClearRecentConnectionsConfirmationPresented = false
        store.clearRecentConnections()
    }

    private func deleteRecentConnection(_ entry: ConnectionHistoryEntry) {
        store.deleteRecentConnection(entry)
    }

    private func openSettings() {
        isSettingsPresented = true
    }

    private func dismissSettings() {
        isSettingsPresented = false
    }

    private func presentOnboardingIfNeeded() {
        guard !hasCompletedOnboarding else { return }
        isOnboardingPresented = true
    }

    private func completeOnboarding() {
        hasCompletedOnboarding = true
        isOnboardingPresented = false
        // Onboarding has just covered everything, so this release isn't news.
        ReleaseAnnouncementState().markAnnounced()
        funnelMilestones.record(.onboardingCompleted)
        analytics.track(
            .onboardingCompleted,
            context: AnalyticsEventContext(source: .onboarding, outcome: .success)
        )
    }

    /// Runs only on launch or on returning to the app, never when a session ends,
    /// so the review screen can't follow a dropped connection or a free-session limit.
    /// The short wait lets a widget or Siri request arrive and take priority.
    private func presentReleaseAnnouncementIfDue() async {
        guard !AnalyticsRuntime.isUnitTestHost, !AnalyticsRuntime.isUITestingLaunch else { return }

        try? await Task.sleep(for: .seconds(1))
        // A release is announced only once, so wait rather than treat a paying
        // customer whose subscription hasn't loaded yet as free.
        guard !Task.isCancelled, isIdleForReleaseAnnouncement, subscriptionStore.isAccessStatusKnown else { return }

        let state = ReleaseAnnouncementState()
        let hasUsedApp = !store.machines.isEmpty || !store.recentConnections.isEmpty
        guard let announcement = state.pendingAnnouncement(hasCompletedOnboarding: hasCompletedOnboarding,
                                                           hasUsedApp: hasUsedApp,
                                                           isPayingCustomer: subscriptionStore.isPayingCustomer) else { return }
        state.markAnnounced(announcement.release)
        releaseAnnouncement = announcement
    }

    /// True when nothing is on screen or underway that the announcement would interrupt.
    private var isIdleForReleaseAnnouncement: Bool {
        let isPresentingSomething = isOnboardingPresented
            || isSessionPresented
            || isSettingsPresented
            || machineEditorRequest != nil
            || addMachineRequest != nil
            || glassyPairingRequest != nil
            || isDeleteConfirmationPresented
            || isDeletionFailurePresented
            || isClearRecentConnectionsConfirmationPresented
        let isConnecting = pendingConnectionMachine != nil
            || glassyConnectTask != nil
            || preparedGlassySession != nil
            || wakingMachineID != nil
            || intentRouter.request != nil
        return releaseAnnouncement == nil && !isPresentingSomething && !isConnecting
    }

    private func refreshNearbyMacs() {
        Task {
            await refreshMachineList(reason: "nearby", marksMachinesChecking: false)
        }
    }

    private func queueConnectionAfterEditor(machine: SavedMachine, password: String) {
        AppLog.ui.info("Queued connection after editor dismiss for \(machine.host, privacy: .public):\(machine.port, privacy: .public)")
        pendingConnectionMachine = machine
        pendingConnectionPassword = password
    }

    private func connectPendingMachine() {
        guard let machine = pendingConnectionMachine else { return }

        AppLog.ui.info("Starting pending direct connection to \(machine.host, privacy: .public):\(machine.port, privacy: .public)")
        pendingConnectionMachine = nil
        connectOrWake(to: machine, password: pendingConnectionPassword)
        pendingConnectionPassword = ""
    }

    private func connect(to machine: SavedMachine) {
        AppLog.ui.info("Starting saved machine connection to '\(machine.displayName, privacy: .public)'")
        connectOrWake(to: machine, password: store.password(for: machine))
    }

    private func connect(to entry: ConnectionHistoryEntry) {
        if let machine = reconnectableMachine(for: entry) {
            AppLog.ui.info("Reconnecting from recent session to saved machine '\(machine.displayName, privacy: .public)'")
            connect(to: machine)
            return
        }

        AppLog.ui.info("Opening connection details for recent session '\(entry.displayName, privacy: .public)'")
        machineEditorRequest = MachineEditorRequest(
            machine: SavedMachine(name: entry.displayName,
                                  host: entry.host,
                                  port: entry.port,
                                  username: entry.username),
            password: "",
            discoveredService: nil
        )
    }

    private func canReconnectDirectly(to entry: ConnectionHistoryEntry) -> Bool {
        reconnectableMachine(for: entry) != nil
    }

    private func reconnectableMachine(for entry: ConnectionHistoryEntry) -> SavedMachine? {
        if let machineID = entry.machineID,
           let machine = store.machine(withID: machineID) {
            return machine
        }

        return store.machines.first { machine in
            machine.host.caseInsensitiveCompare(entry.host) == .orderedSame &&
            machine.port == entry.port &&
            machine.username == entry.username
        }
    }

    private func connectFromIntent(machineID: UUID) {
        guard let machine = store.machine(withID: machineID) else {
            AppLog.ui.warning("Ignored App Intent connection request for missing machine id=\(machineID.uuidString, privacy: .public)")
            return
        }

        selectedSection = .hosts
        searchText = ""
        machineEditorRequest = nil
        connect(to: machine)
    }

    private func handleWidgetURL(_ url: URL) {
        guard let deepLink = GlassyDeskWidgetDeepLink(url: url) else {
            AppLog.ui.warning("Ignored malformed Glassy Desk widget URL")
            return
        }

        switch deepLink {
        case .hosts:
            openFromIntent(destination: .hosts)
        case .connect(let machineID):
            connectFromIntent(machineID: machineID)
        }
    }

    private func openFromIntent(destination: DejaViewDestination) {
        selectedSection = connectSection(for: destination)
        searchText = ""
        machineEditorRequest = nil
    }

    private func refreshNearbyFromIntent() {
        openFromIntent(destination: .nearby)
        refreshNearbyMacs()
    }

    private func disconnectFromIntent() {
        AppLog.ui.info("Disconnecting session from App Intent")
        glassyConnectTask?.cancel()
        glassyConnectTask = nil
        glassyPairingRequest = nil
        preparedGlassySession = nil
        glassySession.disconnect()
        session.disconnect()

        if isSessionPresented {
            isSessionPresented = false
        } else {
            glassySession.reset()
            session.reset()
        }
    }

    private func handleSessionStatusChanged(_ status: RemoteSessionStatus) {
        switch status {
        case .connected:
            guard sessionHistoryContext == nil,
                  let sessionMachine else {
                return
            }

            let connectedAt = Date.now
            let historyID = store.startSession(to: sessionMachine,
                                               connectedAt: connectedAt)
            sessionHistoryContext = SessionHistoryContext(id: historyID)
            funnelMilestones.record(.firstRemoteSessionConnected)
            analytics.track(
                .remoteSessionConnected,
                context: AnalyticsEventContext(
                    source: .app,
                    outcome: .success,
                    sessionType: AnalyticsSessionType(connectionMode: sessionMachine.connectionMode)
                )
            )
            AppLog.storage.info("Session history tracking started for '\(sessionMachine.displayName, privacy: .public)'; id=\(historyID.uuidString, privacy: .public) recentCount=\(self.store.recentConnections.count, privacy: .public)")

        case .disconnected(let message):
            finishSessionHistory(outcome: message == nil ? .completed : .interrupted)

        case .idle, .connecting, .reconnecting:
            break
        }
    }

    private func handleSessionDismissed() {
        persistSessionPreferences()
        finishSessionHistory(outcome: .completed)
        glassyConnectTask?.cancel()
        glassyConnectTask = nil
        sessionMachine = nil
        glassySession.reset()
        session.reset()
    }

    private func persistSessionPreferences() {
        guard let sessionMachine,
              store.contains(sessionMachine) else {
            return
        }

        store.setSessionPreferences(sessionPreferences, for: sessionMachine)
    }

    private func finishSessionHistory(outcome: ConnectionHistoryOutcome) {
        guard let sessionHistoryContext else { return }

        store.finishSession(withID: sessionHistoryContext.id,
                            endedAt: .now,
                            outcome: outcome)
        self.sessionHistoryContext = nil
    }

    private func handlePendingIntentRequest() {
        guard let request = intentRouter.request else { return }
        handleIntentRequest(request)
    }

    /// Every window observes the shared router. Only an active scene claims a
    /// request; an inactive one leaves it pending for the next active scene.
    private func handleIntentRequest(_ request: AppIntentRequest) {
        guard scenePhase == .active, intentRouter.claim(request) else { return }

        switch request.action {
        case .connect(let machineID):
            connectFromIntent(machineID: machineID)
        case .open(let destination):
            openFromIntent(destination: destination)
        case .refreshNearby:
            refreshNearbyFromIntent()
        case .reloadMachines:
            Task {
                await refreshMachineList(reason: "appIntentReloadMachines", marksMachinesChecking: false)
            }
        }
    }

    private func connectSection(for destination: DejaViewDestination) -> ConnectSection {
        switch destination {
        case .hosts:
            .hosts
        case .nearby:
            .nearby
        }
    }

    private func presentVNCSession(for machine: SavedMachine, password: String) {
        cancelWakeAttempt(logCancellation: false)
        AppLog.ui.info("Presenting VNC session for \(machine.host, privacy: .public):\(machine.port, privacy: .public)")
        connectionFailures[machine.id] = nil
        let preferences = store.contains(machine)
            ? store.sessionPreferences(for: machine)
            : SessionPreferences.default

        sessionMachine = machine
        sessionPreferences = preferences
        sessionHistoryContext = nil
        session.applyPreferences(preferences)
        session.connect(host: machine.host,
                        port: machine.port,
                        username: machine.username,
                        password: password)

        isSessionPresented = true
    }

    private func presentGlassySession(for machine: SavedMachine) {
        cancelWakeAttempt(logCancellation: false)
        AppLog.ui.info("Presenting authenticated Glassy Stream session for '\(machine.displayName, privacy: .public)'")
        connectionFailures[machine.id] = nil
        let preferences = store.contains(machine)
            ? store.sessionPreferences(for: machine)
            : SessionPreferences.default

        sessionMachine = machine
        sessionPreferences = preferences
        sessionHistoryContext = nil
        glassySession.applyPreferences(preferences)
        isSessionPresented = true

        // Authentication completes before presentation, so the normal status
        // observer may already have seen `.connected` while no machine was active.
        handleSessionStatusChanged(glassySession.status)
    }

    private func connectUsingConfiguredMethod(
        to machine: SavedMachine,
        password: String
    ) {
        switch machine.connectionMode {
        case .vnc:
            glassyConnectTask?.cancel()
            glassyConnectTask = nil
            glassyPairingRequest = nil
            preparedGlassySession = nil
            glassySession.reset()
            presentVNCSession(for: machine, password: password)

        case .glassyStream:
            guard FeatureFlags.isGlassyStreamEnabled else {
                AppLog.ui.notice("Blocked Glassy Stream connection because the feature is disabled")
                recordConnectionFailure(.fastConnectionUnavailable, for: machine)
                return
            }

            session.reset()
            beginGlassyStreamConnection(to: machine, vncPassword: password)
        }
    }

    private func beginGlassyStreamConnection(
        to machine: SavedMachine,
        vncPassword: String
    ) {
        glassyConnectTask?.cancel()
        preparedGlassySession = nil
        glassyPairingRequest = nil
        let preferences = store.contains(machine)
            ? store.sessionPreferences(for: machine)
            : SessionPreferences.default
        glassySession.applyPreferences(preferences)

        let expectedHostIdentifier = expectedGlassyHostIdentifier(for: machine)
        guard expectedHostIdentifier != nil else {
            glassySession.reset()
            glassyPairingRequest = GlassyStreamPairingRequest(
                machine: machine,
                vncPassword: vncPassword
            )
            return
        }

        let candidates = GlassyStreamEndpoint.candidates(
            for: machine,
            discoveredHosts: glassyHostBrowser.hosts
        )
        guard let candidate = candidates.first else {
            glassySession.reset()
            recordConnectionFailure(.noAddress(machineName: machine.displayName), for: machine)
            return
        }

        connectingMachineID = machine.id
        glassyConnectTask = Task { @MainActor in
            guard !Task.isCancelled else { return }
            do {
                let authentication = try await glassySession.connect(
                    endpoint: candidate.endpoint,
                    savedMachineID: machine.id,
                    bootstrapCredential: nil,
                    expectedHostIdentifier: expectedHostIdentifier,
                    desiredQuality: preferences.quality,
                    fallbackEndpoints: candidates.filter { $0.source == .bonjour }.map(\.endpoint)
                        + candidates.flatMap { [$0.endpoint] + $0.fallbackEndpoints }
                )
                guard !Task.isCancelled else {
                    glassySession.disconnect()
                    return
                }
                let authenticatedMachine = try saveGlassyHostBinding(
                    for: machine,
                    authentication: authentication,
                    candidate: candidate,
                    vncPassword: vncPassword,
                    knownAddresses: candidates.flatMap(\.allDirectAddresses)
                )
                glassyConnectTask = nil
                presentGlassySession(for: authenticatedMachine)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                glassyConnectTask = nil
                glassySession.disconnect()

                if shouldPromptForGlassyPairing(after: error) {
                    let pairingCandidate = GlassyStreamEndpointCandidate(
                        id: candidate.id,
                        name: candidate.name,
                        detail: candidate.detail,
                        source: candidate.source,
                        endpoint: candidate.endpoint,
                        directAddress: candidate.directAddress,
                        expectedHostIdentifier: expectedHostIdentifier,
                        alternateAddresses: candidates.flatMap(\.allDirectAddresses)
                    )
                    glassyPairingRequest = GlassyStreamPairingRequest(
                        machine: machine,
                        vncPassword: vncPassword,
                        initialErrorMessage: pairingPromptMessage(for: error),
                        fixedCandidate: pairingCandidate
                    )
                } else {
                    recordConnectionFailure(
                        connectionFailure(for: error, machine: machine, candidates: candidates),
                        for: machine
                    )
                }
            }
        }
    }

    private func pairGlassyStream(
        candidate: GlassyStreamEndpointCandidate,
        bootstrapCredential: GlassyStreamBootstrapCredential,
        request: GlassyStreamPairingRequest
    ) async throws {
        let preferences = store.contains(request.machine)
            ? store.sessionPreferences(for: request.machine)
            : SessionPreferences.default
        glassySession.applyPreferences(preferences)
        let pinnedIdentifier = expectedGlassyHostIdentifier(for: request.machine)
        if let pinnedIdentifier, let invitationIdentifier = candidate.expectedHostIdentifier,
           pinnedIdentifier != invitationIdentifier {
            throw GlassyStreamSessionError.transport(.hostIdentityMismatch)
        }
        let authentication = try await glassySession.connect(
            endpoint: candidate.endpoint,
            savedMachineID: request.machine.id,
            bootstrapCredential: bootstrapCredential,
            expectedHostIdentifier: pinnedIdentifier ?? candidate.expectedHostIdentifier,
            desiredQuality: preferences.quality,
            fallbackEndpoints: candidate.fallbackEndpoints
        )
        try Task.checkCancellation()
        let authenticatedMachine = try saveGlassyHostBinding(
            for: request.machine,
            authentication: authentication,
            candidate: candidate,
            vncPassword: request.vncPassword
        )
        if request.savesNewMachine, !store.contains(authenticatedMachine) {
            var newMachine = authenticatedMachine
            newMachine.name = authenticatedMachine.glassyHostName ?? candidate.name
            store.add(newMachine, password: "")
            preparedGlassySession = PreparedGlassySession(machine: newMachine)
            return
        }

        preparedGlassySession = PreparedGlassySession(
            machine: authenticatedMachine
        )
    }

    private func finishGlassyPairing() {
        glassyPairingRequest = nil

        guard let preparedGlassySession else {
            glassySession.disconnect()
            return
        }

        self.preparedGlassySession = nil
        presentGlassySession(for: preparedGlassySession.machine)
    }

    private func expectedGlassyHostIdentifier(for machine: SavedMachine) -> Data? {
        guard let encodedIdentifier = machine.glassyHostIdentifier,
              let identifier = Data(base64Encoded: encodedIdentifier),
              identifier.count == GlassyStreamWire.identifierLength else {
            return nil
        }
        return identifier
    }

    private func saveGlassyHostBinding(
        for machine: SavedMachine,
        authentication: GlassyStreamAuthentication,
        candidate: GlassyStreamEndpointCandidate,
        vncPassword: String,
        knownAddresses: [GlassyStreamDirectAddress] = []
    ) throws -> SavedMachine {
        let authenticatedMachine = try GlassyStreamHostBinding.applying(
            authentication,
            to: machine,
            via: candidate,
            knownAddresses: knownAddresses
        )

        if store.contains(machine) {
            store.update(authenticatedMachine, password: vncPassword)
        }
        return authenticatedMachine
    }

    private func shouldPromptForGlassyPairing(after error: Error) -> Bool {
        guard let sessionError = error as? GlassyStreamSessionError,
              case let .transport(clientError) = sessionError else {
            return false
        }

        switch clientError {
        case .pairingCodeRequired, .authenticationRejected:
            return true
        default:
            return false
        }
    }

    private func connectionFailure(
        for error: Error,
        machine: SavedMachine,
        candidates: [GlassyStreamEndpointCandidate]
    ) -> MachineConnectionFailure {
        if let sessionError = error as? GlassyStreamSessionError,
           case .transport(.connectionFailed) = sessionError {
            let addresses = candidates
                .flatMap(\.allDirectAddresses)
                .reduce(into: [GlassyStreamDirectAddress]()) { unique, address in
                    if !unique.contains(address) { unique.append(address) }
                }
            var routes = addresses.map(\.displayValue)
            if candidates.contains(where: { $0.source == .bonjour }) {
                routes.insert(String(localized: "its nearby network address"), at: 0)
            }
            return .unresponsive(
                triedRoutes: routes,
                timeoutSeconds: Int(GlassyStreamRouteRace.timeout),
                isMachineReachable: machineReachabilityStatuses[machine.id] == .reachable,
                triedTailscale: addresses.contains(where: \.isRecognizedTailscaleAddress)
            )
        }

        let suggestion = (error as? LocalizedError)?.recoverySuggestion
        return .other(
            description: error.localizedDescription,
            recoverySuggestion: suggestion?.isEmpty == false ? suggestion : nil
        )
    }

    /// Shows a failure on the Mac's own card instead of in an alert, and
    /// brings that card into view if the attempt started somewhere else,
    /// such as Recents, a widget or a Shortcut.
    private func recordConnectionFailure(
        _ failure: MachineConnectionFailure,
        for machine: SavedMachine
    ) {
        AppLog.ui.notice("Connection failed for '\(machine.displayName, privacy: .public)'; kind=\(String(describing: failure.kind), privacy: .public)")
        guard store.contains(machine) else { return }

        connectionFailures[machine.id] = failure

        if currentSection != .hosts {
            selectedSection = .hosts
        }
        if isSearching, !filteredMachines.contains(where: { $0.id == machine.id }) {
            searchText = ""
        }
        failureScrollTarget = machine.id

        AccessibilityNotification.Announcement(
            "\(machine.displayName): \(failure.headline). \(failure.suggestion)"
        ).post()
    }

    private func clearConnectionFailure(for machine: SavedMachine) {
        connectionFailures[machine.id] = nil
    }

    private func pairingPromptMessage(for error: Error?) -> String? {
        guard let error else { return nil }

        if let sessionError = error as? GlassyStreamSessionError,
           case .transport(.pairingCodeRequired) = sessionError {
            return nil
        }
        if let sessionError = error as? GlassyStreamSessionError,
           case .transport(.authenticationRejected) = sessionError {
            return String(localized: "The saved approval was not accepted. Use the current one-time code, or the reusable pairing password configured in Glassy Desk, to pair again.")
        }
        return error.localizedDescription
    }

    // MARK: - Wake on LAN

    private func wakeAction(for machine: SavedMachine) -> (() -> Void)? {
        guard machine.wakeOnLANAddress != nil else { return nil }
        return { wakeAndConnect(to: machine) }
    }

    private func connectOrWake(to machine: SavedMachine, password: String) {
        connectionFailures[machine.id] = nil
        guard machine.wakeOnLANAddress != nil,
              reachabilityStatus(for: machine) != .reachable else {
            connectUsingConfiguredMethod(to: machine, password: password)
            return
        }

        startWakeAndConnect(to: machine, password: password)
    }

    private func wakeAndConnect(to machine: SavedMachine) {
        startWakeAndConnect(to: machine, password: store.password(for: machine))
    }

    private func startWakeAndConnect(to machine: SavedMachine, password: String) {
        connectionFailures[machine.id] = nil
        guard let macAddress = machine.wakeOnLANAddress else {
            connectUsingConfiguredMethod(to: machine, password: password)
            return
        }

        guard wakingMachineID != machine.id else {
            AppLog.wakeOnLAN.debug("Ignored duplicate wake request for machine id=\(machine.id.uuidString, privacy: .public)")
            return
        }

        cancelWakeAttempt(logCancellation: false)

        let requestID = UUID()
        wakeRequestID = requestID
        wakingMachineID = machine.id
        AppLog.wakeOnLAN.info("Starting wake-and-connect for '\(machine.displayName, privacy: .public)'; id=\(machine.id.uuidString, privacy: .public)")

        wakeTask = Task { @MainActor in
            await performWakeAndConnect(to: machine,
                                        password: password,
                                        macAddress: macAddress,
                                        requestID: requestID)
        }
    }

    @MainActor
    private func performWakeAndConnect(to machine: SavedMachine,
                                       password: String,
                                       macAddress: MACAddress,
                                       requestID: UUID) async {
        defer {
            finishWakeAttempt(requestID: requestID)
        }

        do {
            try await wakeOnLANSender.sendMagicPacket(to: macAddress)
        } catch is CancellationError {
            return
        } catch {
            AppLog.wakeOnLAN.error("Wake-on-LAN send failed for id=\(machine.id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            recordConnectionFailure(.wakeNotSent(errorDescription: error.localizedDescription), for: machine)
            return
        }

        for attempt in 1...wakeReachabilityAttemptCount {
            guard !Task.isCancelled,
                  wakeRequestID == requestID else {
                return
            }

            if attempt > 1 {
                do {
                    try await Task.sleep(for: wakeReachabilityPollInterval)
                } catch {
                    return
                }
            }

            let status = await MachineReachabilityProber.status(
                addresses: reachabilityAddresses(for: machine),
                timeout: .seconds(1)
            )
            machineReachabilityStatuses[machine.id] = status
            AppLog.wakeOnLAN.debug("Wake reachability probe completed; id=\(machine.id.uuidString, privacy: .public) attempt=\(attempt, privacy: .public) status=\(status.title, privacy: .public)")

            guard status == .reachable else { continue }
            guard store.contains(machine) else {
                AppLog.wakeOnLAN.info("Stopped wake-and-connect because machine was removed; id=\(machine.id.uuidString, privacy: .public)")
                return
            }

            AppLog.wakeOnLAN.info("Machine became reachable after Wake-on-LAN; id=\(machine.id.uuidString, privacy: .public) attempt=\(attempt, privacy: .public)")
            connectUsingConfiguredMethod(to: machine, password: password)
            return
        }

        AppLog.wakeOnLAN.warning("Machine did not become reachable after Wake-on-LAN; id=\(machine.id.uuidString, privacy: .public) attempts=\(self.wakeReachabilityAttemptCount, privacy: .public)")
        recordConnectionFailure(.didNotWake(machineName: machine.displayName), for: machine)
    }

    private func finishWakeAttempt(requestID: UUID) {
        guard wakeRequestID == requestID else { return }
        wakeTask = nil
        wakeRequestID = nil
        wakingMachineID = nil
    }

    private func cancelWakeAttempt() {
        cancelWakeAttempt(logCancellation: true)
    }

    private func cancelWakeAttempt(logCancellation: Bool) {
        guard wakeTask != nil || wakingMachineID != nil else { return }

        if logCancellation, let wakingMachineID {
            AppLog.wakeOnLAN.info("Cancelled wake-and-connect; id=\(wakingMachineID.uuidString, privacy: .public)")
        }

        wakeTask?.cancel()
        wakeTask = nil
        wakeRequestID = nil
        wakingMachineID = nil
    }

    // MARK: - Reachability

    private func reachabilityStatus(for machine: SavedMachine) -> MachineReachabilityStatus {
        guard machine.connectionMode.isEnabled else { return .unreachable }

        if wakingMachineID == machine.id {
            return .waking
        }

        if machine.connectionMode == .glassyStream {
            let savedName = machine.glassyHostName?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let isNearby = savedName.map { name in
                !name.isEmpty && glassyHostBrowser.hosts.contains(where: {
                    $0.name.caseInsensitiveCompare(name) == .orderedSame
                })
            } ?? false

            if isNearby {
                return .reachable
            }

            if !reachabilityAddresses(for: machine).isEmpty {
                return machineReachabilityStatuses[machine.id] ?? .checking
            }

            guard savedName?.isEmpty == false else { return .checking }
            return glassyHostBrowser.state == .searching ? .checking : .unreachable
        }

        return machineReachabilityStatuses[machine.id] ?? .checking
    }

    @MainActor
    private func monitorSavedMachineReachability() async {
        AppLog.reachability.info("Starting saved machine reachability monitor")
        pruneSavedMachineReachabilityState()

        while !Task.isCancelled {
            AppLog.reachability.debug("Saved machine reachability monitor tick")
            await refreshSavedMachineReachability()

            guard !Task.isCancelled else { break }

            try? await Task.sleep(for: reachabilityRefreshInterval)
        }

        AppLog.reachability.info("Saved machine reachability monitor stopped")
    }

    @MainActor
    private func refreshSavedMachineReachability() async {
        await refreshSavedMachineReachability(showChecking: false)
    }

    @MainActor
    private func refreshSavedMachineReachability(showChecking: Bool) async {
        let machines = store.machines

        guard !machines.isEmpty else {
            AppLog.reachability.info("Skipping saved machine reachability refresh because there are no saved machines")
            machineReachabilityStatuses.removeAll()
            machineReachabilityEndpoints.removeAll()
            if store.hasLoadedMachines {
                widgetSnapshotPublisher.publish(
                    machines: [],
                    reachabilityStatuses: [:],
                    checkedAt: .now
                )
            }
            return
        }

        let previousGeneration = reachabilityProbeGeneration
        AppLog.reachability.info("Starting saved machine reachability refresh; count=\(machines.count, privacy: .public) showChecking=\(showChecking, privacy: .public) previousGeneration=\(previousGeneration, privacy: .public)")
        prepareReachabilityState(for: machines)

        if showChecking {
            AppLog.reachability.debug("Marking saved machines as checking before probe refresh")
            machines.forEach { machineReachabilityStatuses[$0.id] = .checking }
        }

        reachabilityProbeGeneration += 1
        let generation = reachabilityProbeGeneration
        let startedAt = ContinuousClock.now

        await withTaskGroup(of: (UUID, String, MachineReachabilityStatus).self) { group in
            for machine in machines {
                let id = machine.id
                guard machine.connectionMode.isEnabled else {
                    machineReachabilityStatuses[id] = .unreachable
                    continue
                }

                let addresses = reachabilityAddresses(for: machine)
                let probeTimeout: Duration = machine.connectionMode == .glassyStream
                    ? .seconds(5)
                    : .seconds(2)
                let endpointKey = reachabilityEndpointKey(for: machine)

                AppLog.reachability.debug("Queueing saved machine reachability probe; generation=\(generation, privacy: .public) id=\(id.uuidString, privacy: .public) name=\(machine.displayName, privacy: .public) endpoint=\(endpointKey, privacy: .public)")
                group.addTask {
                    await MainActor.run {
                        AppLog.reachability.debug("Launching saved machine reachability probe; generation=\(generation, privacy: .public) id=\(id.uuidString, privacy: .public) endpoint=\(endpointKey, privacy: .public)")
                    }
                    let status = await MachineReachabilityProber.status(
                        addresses: addresses,
                        timeout: probeTimeout
                    )
                    return (id, endpointKey, status)
                }
            }

            for await (id, endpointKey, status) in group {
                guard reachabilityProbeGeneration == generation else {
                    AppLog.reachability.info("Discarding saved machine reachability generation because a newer refresh started; generation=\(generation, privacy: .public) currentGeneration=\(reachabilityProbeGeneration, privacy: .public)")
                    group.cancelAll()
                    return
                }

                if Task.isCancelled {
                    AppLog.reachability.info("Saved machine reachability refresh task is cancelled, applying completed result anyway; generation=\(generation, privacy: .public) id=\(id.uuidString, privacy: .public) endpoint=\(endpointKey, privacy: .public)")
                }

                guard machineReachabilityEndpoints[id] == endpointKey else {
                    let currentEndpoint = machineReachabilityEndpoints[id] ?? "missing"
                    AppLog.reachability.info("Skipping stale saved machine reachability result; generation=\(generation, privacy: .public) id=\(id.uuidString, privacy: .public) resultEndpoint=\(endpointKey, privacy: .public) currentEndpoint=\(currentEndpoint, privacy: .public) status=\(status.title, privacy: .public)")
                    continue
                }

                machineReachabilityStatuses[id] = status
                AppLog.reachability.info("Saved machine reachability result applied; generation=\(generation, privacy: .public) id=\(id.uuidString, privacy: .public) endpoint=\(endpointKey, privacy: .public) status=\(status.title, privacy: .public)")
            }
        }

        let elapsed = String(describing: startedAt.duration(to: .now))
        AppLog.reachability.info("Finished saved machine reachability refresh; generation=\(generation, privacy: .public) elapsed=\(elapsed, privacy: .public) taskCancelled=\(Task.isCancelled, privacy: .public)")

        guard reachabilityProbeGeneration == generation else { return }
        widgetSnapshotPublisher.publish(
            machines: machines,
            reachabilityStatuses: machineReachabilityStatuses,
            checkedAt: .now
        )
    }

    @MainActor
    private func refreshMachineList(reason: String, marksMachinesChecking: Bool) async {
        AppLog.ui.info("Refreshing machine list; reason=\(reason, privacy: .public) marksMachinesChecking=\(marksMachinesChecking, privacy: .public)")
        store.reload()
        restartNearbyMacDiscovery(keepingCurrentServices: true)
        await refreshSavedMachineReachability(showChecking: marksMachinesChecking)
    }

    @MainActor
    private func refreshForNetworkPathChange(_ snapshot: NetworkPathSnapshot) async {
        AppLog.ui.info("Network path changed; \(snapshot.logDescription, privacy: .public)")
        store.reload()

        switch snapshot.status {
        case .satisfied:
            restartNearbyMacDiscovery(keepingCurrentServices: true)
            await refreshSavedMachineReachability(showChecking: true)
        case .requiresConnection, .unsatisfied:
            restartNearbyMacDiscovery(keepingCurrentServices: false)
            setSavedMachineReachabilityStatuses(.unreachable)
        }
    }

    private func prepareReachabilityState(for machines: [SavedMachine]) {
        let activeIDs = Set(machines.map(\.id))
        let previousStatusCount = machineReachabilityStatuses.count
        let previousEndpointCount = machineReachabilityEndpoints.count

        machineReachabilityStatuses = machineReachabilityStatuses.filter { activeIDs.contains($0.key) }
        machineReachabilityEndpoints = machineReachabilityEndpoints.filter { activeIDs.contains($0.key) }

        let prunedStatusCount = previousStatusCount - machineReachabilityStatuses.count
        let prunedEndpointCount = previousEndpointCount - machineReachabilityEndpoints.count
        if prunedStatusCount > 0 || prunedEndpointCount > 0 {
            AppLog.reachability.debug("Pruned saved machine reachability state; statusCount=\(prunedStatusCount, privacy: .public) endpointCount=\(prunedEndpointCount, privacy: .public)")
        }

        for machine in machines {
            let endpointKey = reachabilityEndpointKey(for: machine)

            if machineReachabilityEndpoints[machine.id] != endpointKey {
                let previousEndpoint = machineReachabilityEndpoints[machine.id] ?? "missing"
                AppLog.reachability.debug("Saved machine reachability endpoint changed; id=\(machine.id.uuidString, privacy: .public) name=\(machine.displayName, privacy: .public) previous=\(previousEndpoint, privacy: .public) current=\(endpointKey, privacy: .public)")
                machineReachabilityEndpoints[machine.id] = endpointKey
                machineReachabilityStatuses[machine.id] = .checking
            } else if machineReachabilityStatuses[machine.id] == nil {
                AppLog.reachability.debug("Saved machine reachability status missing; id=\(machine.id.uuidString, privacy: .public) name=\(machine.displayName, privacy: .public) endpoint=\(endpointKey, privacy: .public)")
                machineReachabilityStatuses[machine.id] = .checking
            }
        }
    }

    private func pruneSavedMachineReachabilityState() {
        let activeIDs = Set(store.machines.map(\.id))

        machineReachabilityStatuses = machineReachabilityStatuses.filter { activeIDs.contains($0.key) }
        machineReachabilityEndpoints = machineReachabilityEndpoints.filter { activeIDs.contains($0.key) }
    }

    private func restartNearbyMacDiscovery(keepingCurrentServices: Bool) {
        browser.restart(keepingCurrentServices: keepingCurrentServices)
        glassyHostBrowser.restart(keepingCurrentHosts: keepingCurrentServices)
    }

    private func setSavedMachineReachabilityStatuses(_ status: MachineReachabilityStatus) {
        reachabilityProbeGeneration += 1
        AppLog.reachability.info("Setting all saved machine reachability statuses; status=\(status.title, privacy: .public) generation=\(reachabilityProbeGeneration, privacy: .public) count=\(store.machines.count, privacy: .public)")
        prepareReachabilityState(for: store.machines)

        for machine in store.machines {
            machineReachabilityStatuses[machine.id] = status
        }

        widgetSnapshotPublisher.publish(
            machines: store.machines,
            reachabilityStatuses: machineReachabilityStatuses,
            checkedAt: .now
        )
    }

    private func reachabilityEndpointKey(for machine: SavedMachine) -> String {
        reachabilityAddresses(for: machine).map(\.displayValue).joined(separator: "|")
    }

    private func reachabilityAddresses(for machine: SavedMachine) -> [GlassyStreamDirectAddress] {
        if machine.connectionMode == .glassyStream {
            let candidates = GlassyStreamEndpoint.candidates(for: machine, discoveredHosts: [])
            var seen = Set<GlassyStreamDirectAddress>()
            return Array(candidates.flatMap(\.allDirectAddresses).filter {
                seen.insert($0).inserted
            }.prefix(8))
        }

        return [GlassyStreamDirectAddress(
            host: machine.host.trimmingCharacters(in: .whitespacesAndNewlines),
            port: machine.port
        )]
    }
}

private struct AddMachineRequest: Identifiable {
    let machine: SavedMachine
    var candidate: GlassyStreamEndpointCandidate? = nil
    var startsWithScreenSharing = false

    var id: UUID { machine.id }
}

private struct MachineEditorRequest: Identifiable {
    let machine: SavedMachine
    let password: String
    let discoveredService: DiscoveredService?

    var id: UUID { machine.id }
}

private struct GlassyStreamPairingRequest: Identifiable {
    let machine: SavedMachine
    let vncPassword: String
    var initialErrorMessage: String? = nil
    var fixedCandidate: GlassyStreamEndpointCandidate? = nil
    var startsWithScanner = false
    var savesNewMachine = false

    var id: UUID { machine.id }
}

private struct PreparedGlassySession {
    let machine: SavedMachine
}

extension ContentView where Session == VNCSession,
                            Browser == BonjourBrowser,
                            Store == MachineStore,
                            Router == AppIntentRouter {
    @MainActor
    init() {
        self.init(dependencies: .live)
    }
}

#Preview {
    ContentView()
        .environment(SubscriptionStore())
}
