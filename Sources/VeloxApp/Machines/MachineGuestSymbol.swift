import VeloxCore

extension MachineSpec.Guest {
    /// The OS's SF Symbol: the VM table's icon and the New VM sheet's cards.
    var symbol: String {
        switch self {
        case .macOS: return "apple.logo"
        case .linux: return "terminal"
        }
    }
}
