import Foundation
import ObjectiveC
import Darwin

/// Safe read-only SetupKit compatibility probe for iOS 16+.
/// Never initializes Bluetooth, never connects to a device, and never sends commands.
enum SKDiagnostics {

    static let frameworkPath = "/System/Library/PrivateFrameworks/SetupKit.framework/SetupKit"

    static func runCompatibilityProbe(instantiate: Bool = true) -> String {
        var lines: [String] = []
        lines.append("=== HUNGHOHO RECOVERY iOS — KIỂM TRA TƯƠNG THÍCH ===")

        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        lines.append("iOS Runtime: \(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)")

        /* 1. Deterministic offline C/Obj-C self-tests */
        if let err = HHRecoveryEngine.runOfflineSelfTests() {
            lines.append("✗ Offline Self-Test THẤT BẠI: \(err)")
        } else {
            lines.append("✓ Offline Self-Test ĐẠT (BLE TLV parser + BasicConfig + whitelist + XOA/PIN guards)")
        }

        /* 2. Dynamic SetupKit dlopen probe */
        guard dlopen(frameworkPath, RTLD_NOW | RTLD_LOCAL) != nil else {
            let err = dlerror().map { String(cString: $0) } ?? "không rõ nguyên nhân"
            lines.append("✗ dlopen SetupKit thất bại: \(err)")
            saveReport(lines.joined(separator: "\n"))
            return lines.joined(separator: "\n")
        }
        lines.append("✓ dlopen SetupKit.framework thành công")

        let classes = [
            "SKSetupBase",
            "SKSetupClient",
            "SKDevice",
            "SKEventBasicConfigUpdated",
            "SKStepBasicConfigClient",
            "SKConnection",
            "CUPairingStream"
        ]

        for clsName in classes {
            guard let cls = NSClassFromString(clsName) else {
                lines.append("  ✗ Thiếu lớp \(clsName)")
                continue
            }
            var count: UInt32 = 0
            let total = class_copyMethodList(cls, &count).map { list -> Int in
                free(list)
                return Int(count)
            } ?? 0
            lines.append("  ✓ \(clsName) (\(total) phương thức)")

            if clsName == "SKSetupClient" {
                let selectors = [
                    "setPeerDevice:",
                    "setDispatchQueue:",
                    "setSetupType:",
                    "setPasswordType:",
                    "setControlFlags:",
                    "setSkipWifi:",
                    "setClientConfig:",
                    "setEventHandler:",
                    "setAuthPromptHandler:",
                    "setAuthCompletionHandler:",
                    "setOverallCompletionHandler:",
                    "registerEventID:options:eventHandler:completionHandler:",
                    "sendEventID:eventMessage:options:completionHandler:",
                    "_prepareSteps",
                    "_addStep:",
                    "_activateBLEWithCompletion:",
                    "activateWithCompletion:",
                    "tryPassword:",
                    "invalidate"
                ]
                for selName in selectors {
                    let sel = NSSelectorFromString(selName)
                    if let m = class_getInstanceMethod(cls, sel) {
                        let enc = method_getTypeEncoding(m).map { String(cString: $0) } ?? "?"
                        lines.append("      ✓ \(selName)  [\(enc)]")
                    } else {
                        lines.append("      · \(selName)  [không có]")
                    }
                }
            }
        }

        if instantiate, let clientType = NSClassFromString("SKSetupClient") as? NSObject.Type {
            let instance = clientType.init()
            lines.append("✓ Khởi tạo thử SKSetupClient thành công: \(type(of: instance))")
        }

        let report = lines.joined(separator: "\n")
        saveReport(report)
        return report
    }

    private static func saveReport(_ text: String) {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let logsDir = docs.appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let url = logsDir.appendingPathComponent("compatibility_probe.txt")
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }
}
