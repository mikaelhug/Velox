import Foundation
@preconcurrency import Virtualization
import VeloxCore

/// Read-only probes the builder tests use to pin what `MachineConfigurationBuilder` built and
/// what `prepareForBoot` wrote. Test-only: nothing in the app reads them.
enum BuilderProbes {
    /// The bundle's Secure Boot state as its NVRAM records it (nil: no NVRAM,
    /// or unreadable). Pins what `prepareForBoot` wrote.
    static func secureBootEnabled(in bundle: MachineBundle) -> Bool? {
        guard FileManager.default.fileExists(atPath: bundle.nvramURL.path) else { return nil }
        return try? VZEFIVariableStore(url: bundle.nvramURL).isSecureBootEnabled
    }

    /// Certificate names enrolled in the NVRAM's allowed-signature database
    /// (db). Empty without NVRAM. Pins `prepareForBoot`'s enrollment.
    static func enrolledCertificateNames(in bundle: MachineBundle) -> [String] {
        guard FileManager.default.fileExists(atPath: bundle.nvramURL.path) else { return [] }
        guard let enrolled = try? VZEFIVariableStore(url: bundle.nvramURL)
            .enrolledSecureBootSignatures else { return [] }
        var names: [String] = []
        for list in enrolled.dbSignatures {
            for signature in list.signatures {
                switch signature {
                case .x509Certificate(let cert):
                    if let name = SecCertificateCopySubjectSummary(cert) as String? { names.append(name) }
                case .sha256: break
                @unknown default: break
                }
            }
        }
        return names
    }

    /// A canonical, line-per-device description of `config`'s hardware, what
    /// restore compares. Two builds from one spec must match.
    static func hardwareSummary(_ config: VZVirtualMachineConfiguration) -> [String] {
        var lines: [String] = ["label \(config.label ?? "-")",
                               "cpu \(config.cpuCount)", "memory \(config.memorySize)"]
        if let mac = config.platform as? VZMacPlatformConfiguration {
            lines.append("platform mac model=\(mac.hardwareModel.dataRepresentation.base64EncodedString()) "
                + "id=\(mac.machineIdentifier.dataRepresentation.base64EncodedString()) "
                + "aux=\(mac.auxiliaryStorage?.url.path ?? "-")")
        } else if let generic = config.platform as? VZGenericPlatformConfiguration {
            lines.append("platform generic id=\(generic.machineIdentifier.dataRepresentation.base64EncodedString()) "
                + "nested=\(generic.isNestedVirtualizationEnabled)")
        }
        if let efi = config.bootLoader as? VZEFIBootLoader {
            lines.append("boot efi nvram=\(efi.variableStore?.url.path ?? "-")")
        } else if config.bootLoader is VZMacOSBootLoader {
            lines.append("boot macos")
        }
        for g in config.graphicsDevices {
            if let mac = g as? VZMacGraphicsDeviceConfiguration {
                for d in mac.displays {
                    lines.append("gpu mac \(d.widthInPixels)x\(d.heightInPixels)@\(d.pixelsPerInch)")
                }
            } else if let virtio = g as? VZVirtioGraphicsDeviceConfiguration {
                for s in virtio.scanouts { lines.append("gpu virtio \(s.widthInPixels)x\(s.heightInPixels)") }
            }
        }
        for k in config.keyboards { lines.append("keyboard \(type(of: k))") }
        for p in config.pointingDevices { lines.append("pointer \(type(of: p))") }
        for s in config.storageDevices {
            let att = (s.attachment as? VZDiskImageStorageDeviceAttachment)
            let id = (s as? VZVirtioBlockDeviceConfiguration)?.blockDeviceIdentifier ?? "-"
            lines.append("disk \(type(of: s)) id=\(id) \(att.map(attachmentText) ?? "-")")
        }
        for c in config.usbControllers {
            lines.append("usb \(type(of: c)) devices=\(c.usbDevices.count)")
            for d in c.usbDevices {
                if let ms = d as? VZUSBMassStorageDeviceConfiguration,
                   let att = ms.attachment as? VZDiskImageStorageDeviceAttachment {
                    lines.append("usb-storage \(attachmentText(att))")
                }
            }
        }
        for n in config.networkDevices {
            lines.append("nic \(n.attachment.map { "\(type(of: $0))" } ?? "-") mac=\(n.macAddress.string)")
        }
        lines.append("entropy \(config.entropyDevices.count) balloon \(config.memoryBalloonDevices.count)")
        for a in config.audioDevices {
            let streams = (a as? VZVirtioSoundDeviceConfiguration)?.streams.map { "\(type(of: $0))" } ?? []
            lines.append("audio \(streams.joined(separator: ","))")
        }
        for d in config.directorySharingDevices {
            guard let fs = d as? VZVirtioFileSystemDeviceConfiguration else { continue }
            var detail = fs.share.map { "\(type(of: $0))" } ?? "-"
            if let multi = fs.share as? VZMultipleDirectoryShare {
                detail = multi.directories.keys.sorted().map { key in
                    let dir = multi.directories[key]!
                    return "\(key)=\(dir.url.path)\(dir.isReadOnly ? "(ro)" : "")"
                }.joined(separator: ",")
            }
            lines.append("share \(fs.tag) \(detail)")
        }
        lines.append("serial \(config.serialPorts.count)")
        for c in config.consoleDevices {
            guard let virtio = c as? VZVirtioConsoleDeviceConfiguration else { continue }
            let port = virtio.ports[0]
            lines.append("console port=\(port?.name ?? "-") \(port?.attachment.map { "\(type(of: $0))" } ?? "-")")
        }
        return lines
    }

    private static func attachmentText(_ a: VZDiskImageStorageDeviceAttachment) -> String {
        "\(a.url.path) ro=\(a.isReadOnly) cache=\(a.cachingMode.rawValue) sync=\(a.synchronizationMode.rawValue)"
    }
}
