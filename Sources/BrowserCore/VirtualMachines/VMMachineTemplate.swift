import Foundation

/// Only hardware and window preferences cross from a machine to its template.
/// In particular, a future VMProfile field is private until explicitly included.
public struct VMMachineTemplate: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let displayID: String
    public let memoryGB: Int
    public let cores: Int?
    public let soundEnabled: Bool
    public let startsFullScreen: Bool
    public let instantWake: Bool
    public let sleepsScreenWhenHidden: Bool

    public init(name: String, from source: VMProfile) throws {
        id = UUID()
        self.name = try VMProfile.validatedName(name)
        displayID = source.displayID
        memoryGB = source.memoryGB
        cores = source.cores
        soundEnabled = source.soundEnabled
        startsFullScreen = source.startsFullScreen
        instantWake = source.instantWake
        sleepsScreenWhenHidden = source.sleepsScreenWhenHidden
    }

    public func machine(named name: String) -> VMProfile {
        let display = VMDisplay.preset(displayID)
        return VMProfile(name: name, displayID: display.id, memoryGB: memoryGB, cores: cores,
                         soundEnabled: soundEnabled, accent: VMAccent.random().rawValue,
                         scrollBars: VMScrollBars.standard(for: display)?.rawValue,
                         startsFullScreen: startsFullScreen, keyboard: VMKeyboardLayout.automatic,
                         instantWake: instantWake, sleepsScreenWhenHidden: sleepsScreenWhenHidden)
    }
}

/// Separate from the machine list, so an unreadable template never blocks a launch.
public struct VMMachineTemplates: Codable, Equatable, Sendable {
    public enum Problem: Error { case duplicate, changed }
    private var format = 1
    public private(set) var items: [VMMachineTemplate] = []

    private static func file(_ vault: UnlockedVault) throws -> EncryptedDocumentFile<Self> {
        EncryptedDocumentFile(url: vault.root.appendingPathComponent("vm-templates.bin"), key: try vault.virtualMachinesKey,
                              aad: "vm-templates:v1:\(vault.vaultID.uuidString)", supportedFormat: 1)
    }

    public static func load(from vault: UnlockedVault) throws -> Self {
        let value = try file(vault).load() ?? Self()
        guard Set(value.items.map(\.id)).count == value.items.count else { throw Problem.changed }
        return value
    }

    public mutating func add(_ template: VMMachineTemplate, in vault: UnlockedVault) throws {
        guard !items.contains(where: { $0.id == template.id || $0.name.caseInsensitiveCompare(template.name) == .orderedSame })
        else { throw Problem.duplicate }
        try template.machine(named: template.name).validate()
        var copy = self
        copy.items.append(template)
        try replace(with: copy, in: vault)
    }

    public mutating func remove(_ template: VMMachineTemplate, in vault: UnlockedVault) throws {
        guard let index = items.firstIndex(of: template) else { throw Problem.changed }
        var copy = self
        copy.items.remove(at: index)
        try replace(with: copy, in: vault)
    }

    private mutating func replace(with next: Self, in vault: UnlockedVault) throws {
        guard try Self.load(from: vault) == self else { throw Problem.changed }
        try Self.file(vault).save(next)
        self = next
    }
}
