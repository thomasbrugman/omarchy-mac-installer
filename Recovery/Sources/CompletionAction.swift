import AppKit

/// The finished screen's primary action. An optional account that was never
/// started is offered only while Shift is held.
enum CompletionAction: Equatable {
  case restart
  case createRecoveryAccount
  case openStartupDisk

  static func current(
    modifiers: NSEvent.ModifierFlags, accountAvailable: Bool, needsAuthorization: Bool = false
  ) -> CompletionAction {
    if needsAuthorization { return .openStartupDisk }
    // Caps Lock, Fn and the like don't count; Shift with Command, Option or
    // Control is a shortcut in progress, not a request for the account.
    let held = modifiers.intersection([.shift, .control, .option, .command])
    return accountAvailable && held == .shift ? .createRecoveryAccount : .restart
  }

  var title: String {
    switch self {
    case .restart: return "Restart"
    case .createRecoveryAccount: return "Create Recovery Account"
    case .openStartupDisk: return "Open Startup Disk"
    }
  }

  static func startupDiskSteps(volumeName: String) -> [String] {
    [
      "Select “\(volumeName)”, click “Restart…”, then “Authorize Users…”. Use your macOS and recovery account credentials when asked.",
      "Startup Disk restarts your Mac. If Omarchy starts, shut down, hold the power button until Startup Options appears, and select your macOS disk.",
      "Sign in to macOS. If Omarchy Installer doesn’t open automatically, open it yourself. Choose “Finish Recovery Account” and enter your recovery account password.",
      "After setup finishes, follow the installer’s instructions to return to Omarchy’s paired Recovery.",
    ]
  }
}
