import Foundation
import Virtualization
let root = URL(fileURLWithPath: CommandLine.arguments[1])
let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
guard let model = VZMacHardwareModel(dataRepresentation: data), model.isSupported else { fatalError("Need supported test model") }
try data.write(to: root.appendingPathComponent("hardware-model.bin"))
try VZMacMachineIdentifier().dataRepresentation.write(to: root.appendingPathComponent("machine-id.bin"))
_ = try VZMacAuxiliaryStorage(creatingStorageAt: root.appendingPathComponent("aux.img"), hardwareModel: model, options: [])
