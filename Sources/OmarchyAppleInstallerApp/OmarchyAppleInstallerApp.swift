import AppKit
import Observation
import OmarchyAppleInstallerTrustCore
import OmarchyInstallerUXCore
import ServiceManagement
import SwiftUI

@MainActor
@Observable
private final class InstallerApplicationDelegate: NSObject, NSApplicationDelegate {
  static var removalInProgress = false
  static weak var session: InstallerSession?
  private(set) var continuationLaunch: RecoveryAccountContinuation.Launch?

  func openInstallerManually() {
    continuationLaunch = .normal
  }

  private var installedApp: Bool {
    RecoveryAccountContinuation.isInstalledApp(
      Bundle.main.bundleURL, home: FileManager.default.homeDirectoryForCurrentUser)
  }

  static var continuation: RecoveryAccountContinuation {
    let service = SMAppService.mainApp
    func stateLocation() throws -> URL {
      try FileManager.default.url(
        for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
      )
      .appendingPathComponent(InstallerProductIdentity.appIdentifier, isDirectory: true)
      .appendingPathComponent("recovery-account-continuation.json")
    }
    return RecoveryAccountContinuation(
      read: {
        do {
          return try JSONDecoder().decode(
            RecoveryAccountContinuation.State.self, from: Data(contentsOf: stateLocation()))
        } catch CocoaError.fileReadNoSuchFile {
          return nil
        }
      },
      write: { state in
        let url = try stateLocation()
        if let state {
          try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
          try JSONEncoder().encode(state).write(to: url, options: .atomic)
        } else {
          try FileManager.default.removeItem(at: url)
        }
      },
      status: {
        switch service.status {
        case .notRegistered: .available
        case .enabled: .enabled
        default: .unavailable
        }
      },
      register: { try service.register() },
      unregister: { try service.unregister() })
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if Self.removalInProgress || Self.session?.isExecutionInProgress == true {
      NSSound.beep()
      return .terminateCancel
    }
    return .terminateNow
  }

  private var instanceLease: InstallerAppInstanceLease?

  func applicationWillFinishLaunching(_ notification: Notification) {
    #if !DEBUG
      if ProcessInfo.processInfo.arguments.contains("--simulate") {
        fputs("Simulation requires a debug build. Refusing to launch the live installer.\n", stderr)
        NSApplication.shared.terminate(nil)
        return
      }
    #endif
    do {
      let lockFile = try InstallerAppInstanceLease.defaultLockFileURL()
      instanceLease = try InstallerAppInstanceLease.acquire(at: lockFile)
    } catch {
      fputs(
        "\(InstallerProductIdentity.appName) refused a duplicate or unsafe launch: \(error)\n",
        stderr)
      NSApplication.shared.terminate(nil)
    }
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    true
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    // The install ends with a shutdown the app itself requests. macOS would
    // otherwise treat it as an app open at shutdown and bring it back at the
    // next login, so someone rebooting from Omarchy into macOS met the
    // installer again. Opt out for good.
    NSApp.disableRelaunchOnLogin()

    guard instanceLease != nil else { return }
    #if DEBUG
      if ProcessInfo.processInfo.arguments.contains("--simulate")
        || InstallerPreviewSelection.scenario(from: ProcessInfo.processInfo.environment) != nil
      {
        continuationLaunch = .normal
      } else {
        continuationLaunch = Self.continuation.consume(installedApp: installedApp)
      }
      // A bare SwiftPM executable has no Info.plist, so Launch Services
      // registers it background-only and the window never appears. Promote
      // unbundled debug runs to a regular, frontmost app; the packaged app
      // is already regular and never enters this branch.
      if Bundle.main.bundleURL.pathExtension != "app" {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
      }
    #else
      continuationLaunch = Self.continuation.consume(installedApp: installedApp)
    #endif
  }
}

@main
struct OmarchyAppleInstallerApp: App {
  @NSApplicationDelegateAdaptor(InstallerApplicationDelegate.self)
  private var applicationDelegate

  /// Testers switch to a pre-release channel here. The choice only picks among
  /// the URLs already signed into this build; changing it restarts the check so
  /// nothing planned against one channel is installed from the other.
  @State private var liveSession: InstallerSession?
  @State private var showsRemoval = false
  @State private var removalInProgress = false
  @State private var removalNeedsReview = false
  #if DEBUG
    @State private var simulation = SimulationControls()
  #endif
  @State private var generation = UUID()

  private var isSimulation: Bool {
    #if DEBUG
      return ProcessInfo.processInfo.arguments.contains("--simulate")
    #else
      return false
    #endif
  }

  @ViewBuilder
  private var installerContent: some View {
    #if DEBUG
      if isSimulation {
        SimulationDashboard(controls: simulation, onSessionAvailable: rememberSession)
      } else {
        liveContent
      }
    #else
      if ProcessInfo.processInfo.arguments.contains("--simulate") {
        ContentUnavailableView(
          "Simulation is available in debug builds only.", systemImage: "lock.shield")
      } else {
        liveContent
      }
    #endif
  }

  @ViewBuilder
  private var liveContent: some View {
    switch applicationDelegate.continuationLaunch {
    case nil:
      ProgressView()
    case .normal?:
      OnePageInstallerView(
        environment: InstallerEnvironmentFactory.make(), channel: channel,
        continuation: InstallerApplicationDelegate.continuation,
        onSessionAvailable: rememberSession)
    case .finish(let target)?:
      OnePageInstallerView(
        environment: InstallerEnvironmentFactory.make(), channel: channel,
        continuationTarget: target)
    case .manualInstructions?:
      ContentUnavailableView {
        Label("Open the installer manually", systemImage: "arrow.clockwise")
      } description: {
        Text(OnePageInstallerView.continuationInstructions)
      } actions: {
        Button("Open Installer", action: applicationDelegate.openInstallerManually)
      }
    }
  }

  private func rememberSession(_ session: InstallerSession) {
    liveSession = session
    InstallerApplicationDelegate.session = session
  }

  @State private var channel = ReleaseChannelPreference().resolveFromMainBundle()

  var body: some Scene {
    Window(PlainLanguage.windowTitle, id: "installer") {
      Group {
        if removalNeedsReview {
          VStack {
            ContentUnavailableView(
              "Removal needs review", systemImage: "externaldrive.badge.exclamationmark",
              description: Text(
                "Check the removal record and disk layout before changing any disks."))

          }
        } else {
          installerContent
        }
      }
      .id(generation)
      .onReceive(
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
      ) { _ in
        liveSession?.cancelPrefetchOnQuit()
      }
      .disabled(showsRemoval)
      .windowDismissBehavior(
        removalInProgress || liveSession?.isExecutionInProgress == true ? .disabled : .enabled
      )
      .sheet(isPresented: $showsRemoval, onDismiss: { generation = UUID() }) {
        OmarchyRemovalSheet(
          isSimulation: isSimulation,
          onBusyChanged: { busy in
            removalInProgress = busy
            InstallerApplicationDelegate.removalInProgress = busy
            for window in NSApp.windows where window.sheetParent == nil {
              window.standardWindowButton(.closeButton)?.isEnabled = !busy
            }
          }, onClose: { showsRemoval = false }, onRequiresReview: { removalNeedsReview = true },
          simulationScenario: previewRemovalScenario)
      }
      #if DEBUG
        .task {
          guard isSimulation,
            ProcessInfo.processInfo.arguments.contains("--simulate-removal")
          else { return }
          try? await Task.sleep(for: .milliseconds(350))
          showsRemoval = true
        }
      #endif
      .preferredColorScheme(previewColorScheme)
      .frame(minWidth: 700, maxWidth: .infinity, minHeight: 450, maxHeight: .infinity)
      .ignoresSafeArea(.container, edges: .top)
      .omarchyTypography()
      .tint(OmarchyTheme.accent)
      // The window itself takes the theme colour, title bar included, so the
      // translucent system title bar never tints from the wallpaper behind.
      .containerBackground(OmarchyTheme.window, for: .window)
    }
    .defaultSize(width: 760, height: 500)
    .restorationBehavior(.disabled)
    .windowResizability(.contentMinSize)
    .windowStyle(.hiddenTitleBar)
    .commands {
      #if DEBUG
        if isSimulation {
          CommandMenu("Simulation") {
            Picker("Scenario", selection: $simulation.scenario) {
              ForEach(InstallerSimulationScenario.allCases) { item in
                Text(item.title).tag(item)
              }
            }
            Picker("Test Channel", selection: $simulation.channel) {
              ForEach(ReleaseChannel.allCases, id: \.self) { item in
                Text(PlainLanguage.badge(for: item)).tag(item)
              }
            }.disabled(!simulation.canChangeChannel)
            Toggle("Slow Playback", isOn: $simulation.slow)
            Toggle("Dark Appearance", isOn: $simulation.dark)
            Divider()
            Picker("Removal Scenario", selection: $simulation.removalScenario) {
              ForEach(RemovalPreviewScenario.allCases, id: \.self) { item in
                Text(item.rawValue).tag(item)
              }
            }.disabled(removalInProgress)
            Divider()
            Button("Reset Simulation") {
              guard !removalInProgress else { return }
              showsRemoval = false
              removalNeedsReview = false
              simulation.reset()
              generation = UUID()
            }.disabled(removalInProgress)
            Button("Scenario Guidance…") { simulation.showGuidance() }
          }
        }
      #endif
      CommandMenu("Installation") {
        Button("Remove Omarchy…") { showsRemoval = true }
          .disabled(removalNeedsReview || showsRemoval || liveSession?.canOpenRemoval != true)
        if liveSession?.recoveryAccountDeferred == true {
          Button(
            liveSession?.recoveryAccountStarted == true
              ? PlainLanguage.finishRecoveryAccount : PlainLanguage.setUpRecoveryAccount
          ) { liveSession?.setUpRecoveryAccount() }
          .disabled(
            removalNeedsReview || showsRemoval || liveSession?.canSetUpRecoveryAccount != true)
        }
      }
      if InstallerBuildProfile.current.showsReleaseChannels {
        CommandMenu(PlainLanguage.channelMenuTitle) {
          // One toggle per channel rather than an inline picker, so a channel
          // with nothing for this Mac can be shown but not chosen.
          ForEach(ReleaseChannel.allCases, id: \.self) { option in
            let availability = liveSession?.channelAvailability[option]
            Toggle(
              PlainLanguage.channelMenuItem(option, availability: availability),
              isOn: channelBinding(option)
            )
            .disabled(
              !PlainLanguage.channelMenuItemEnabled(
                option, selected: channel, availability: availability))
          }
          .disabled(
            removalNeedsReview || showsRemoval || liveSession?.canChangeChannel != true
              || isSimulation || channel == nil)
          Divider()
          Button(PlainLanguage.channelMenuCheckAgain) {
            Task { await liveSession?.refreshChannelAvailability() }
          }
          .disabled(
            removalNeedsReview || showsRemoval || liveSession?.canChangeChannel != true
              || isSimulation || channel == nil)
        }
      }
    }
  }

  private var previewColorScheme: ColorScheme? {
    #if DEBUG
      if isSimulation { return simulation.dark ? .dark : .light }
    #endif
    return nil
  }

  private var previewRemovalScenario: String? {
    #if DEBUG
      if isSimulation { return simulation.removalScenario.rawValue }
    #endif
    return nil
  }

  private func channelBinding(_ option: ReleaseChannel) -> Binding<Bool> {
    Binding(
      get: { channel == option },
      set: { isOn in
        guard isOn, option != channel,
          liveSession?.canChangeChannel == true && !isSimulation,
          PlainLanguage.channelMenuItemEnabled(
            option, selected: channel,
            availability: liveSession?.channelAvailability[option])
        else {
          return
        }
        ReleaseChannelPreference().select(option)
        channel = option
      }
    )
  }
}
