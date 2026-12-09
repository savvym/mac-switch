import Foundation
import Darwin
import SystemConfiguration
import IOKit
import CryptoKit

enum MACAddress {
    static func normalize(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let pattern = "^(?:[0-9a-f]{12}|(?:[0-9a-f]{2}:){5}[0-9a-f]{2}|(?:[0-9a-f]{2}-){5}[0-9a-f]{2})$"
        guard text.range(of: pattern, options: .regularExpression) != nil else { return nil }
        let hex = text.replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "-", with: "")
        let chars = Array(hex)
        let pairs = stride(from: 0, to: 12, by: 2).map { String(chars[$0...($0 + 1)]) }
        guard let first = UInt8(pairs[0], radix: 16), first & 1 == 0,
              pairs.contains(where: { $0 != "00" }) else { return nil }
        return pairs.joined(separator: ":")
    }

    static func random() -> String {
        var bytes = (0..<6).map { _ in UInt8.random(in: 0...255) }
        bytes[0] = (bytes[0] | 2) & 0xfe
        return bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    static func validDevice(_ device: String) -> Bool {
        device.range(of: "^en[0-9]+$", options: .regularExpression) != nil
    }
}

struct NetworkDevice: Identifiable, Equatable, Codable, Sendable {
    let name: String
    let title: String
    let kind: String
    let address: String
    let enabled: Bool
    let registryID: UInt64
    var hardwareAddress: String? = nil
    var id: String { "\(name):\(registryID)" }
    var isWiFi: Bool { kind == "IEEE80211" }
    var historyKey: String {
        if let hardwareAddress, let mac = MACAddress.normalize(hardwareAddress) {
            return "hardware:\(kind):\(mac)"
        }
        return "session:\(NetworkInventory.sessionID):\(id)"
    }
    var displayName: String { title.contains("(\(name))") ? title : "\(title) (\(name))" }
}

enum NetworkInventory {
    static let sessionID = UUID().uuidString
    static func read() -> [NetworkDevice] {
        let interfaces = (SCNetworkInterfaceCopyAll() as? [SCNetworkInterface]) ?? []
        let addresses = liveAddresses()
        let identifiers = registryIdentifiers()
        var seen = Set<String>()
        return interfaces.compactMap { interface -> NetworkDevice? in
            guard let name = SCNetworkInterfaceGetBSDName(interface) as String?,
                  MACAddress.validDevice(name), seen.insert(name).inserted,
                  let live = addresses[name],
                  let registryID = identifiers[name] else { return nil }
            let kind = SCNetworkInterfaceGetInterfaceType(interface) as String? ?? "Ethernet"
            let title = SCNetworkInterfaceGetLocalizedDisplayName(interface) as String? ?? name
            return NetworkDevice(name: name, title: title, kind: kind,
                                 address: live.0, enabled: live.1, registryID: registryID,
                                 hardwareAddress: SCNetworkInterfaceGetHardwareAddressString(interface) as String?)
        }.sorted {
            func rank(_ device: NetworkDevice) -> Int {
                if device.title.lowercased().contains("thunderbolt") { return 2 }
                return device.isWiFi ? 1 : 0
            }
            if rank($0) != rank($1) { return rank($0) < rank($1) }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private static func liveAddresses() -> [String: (String, Bool)] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [:] }
        defer { freeifaddrs(head) }
        var result: [String: (String, Bool)] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let pointer = cursor {
            let item = pointer.pointee
            cursor = item.ifa_next
            guard let address = item.ifa_addr, Int32(address.pointee.sa_family) == AF_LINK else { continue }
            let raw = UnsafeRawPointer(address)
            let link = raw.assumingMemoryBound(to: sockaddr_dl.self).pointee
            // sockaddr_dl stores the MAC immediately after its variable-length interface name.
            let offset = MemoryLayout<sockaddr_dl>.offset(of: \sockaddr_dl.sdl_data)! + Int(link.sdl_nlen)
            guard link.sdl_alen == 6, Int(link.sdl_len) >= offset + 6 else { continue }
            let bytes = raw.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
            let mac = (0..<6).map { String(format: "%02x", bytes[$0]) }.joined(separator: ":")
            result[String(cString: item.ifa_name)] = (mac, item.ifa_flags & UInt32(IFF_UP) != 0)
        }
        return result
    }

    private static func registryIdentifiers() -> [String: UInt64] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IONetworkInterface"), &iterator) == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(iterator) }
        var result: [String: UInt64] = [:]
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let name = IORegistryEntryCreateCFProperty(service, "BSD Name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String else { continue }
            var identifier: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(service, &identifier) == KERN_SUCCESS {
                result[name] = identifier
            }
        }
        return result
    }

    static let demo: [NetworkDevice] = [
        .init(name: "en5", title: "USB 10/100/1000 LAN", kind: "Ethernet", address: "02:16:3e:25:7a:90", enabled: true, registryID: 12345, hardwareAddress: "00:16:3e:25:7a:90"),
        .init(name: "en0", title: "Wi-Fi", kind: "IEEE80211", address: "c0:c7:db:12:34:56", enabled: true, registryID: 12346, hardwareAddress: "c0:c7:db:12:34:56")
    ]
}

struct CommandResult: Sendable {
    let status: Int32
    let output: String
}

enum WiFiRestart {
    // The injected command runner permits testing recovery without touching a real interface.
    static func change(device: String, address: String,
                       execute: (String, [String]) -> CommandResult,
                       sameDevice: () -> Bool, pause: () -> Void) -> CommandResult {
        func power() -> Bool? {
            let result = execute("/usr/sbin/networksetup", ["-getairportpower", device])
            guard result.status == 0 else { return nil }
            let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if output.hasSuffix(": On") { return true }
            if output.hasSuffix(": Off") { return false }
            return nil
        }
        func setPower(_ on: Bool) -> CommandResult {
            execute("/usr/sbin/networksetup", ["-setairportpower", device, on ? "on" : "off"])
        }
        func failure(_ tag: String, _ output: String = "") -> CommandResult {
            .init(status: 6, output: "\(tag)\n\(output)")
        }
        func recover(_ result: CommandResult) -> CommandResult {
            guard sameDevice() else { return failure("STALE_DEVICE", result.output) }
            if power() != true {
                let restored = setPower(true)
                if restored.status != 0 || power() != true {
                    return failure("WIFI_RESTORE_FAILED: turn Wi-Fi back on in System Settings.", result.output + "\n" + restored.output)
                }
            }
            return result
        }

        guard sameDevice() else { return failure("STALE_DEVICE") }
        guard let initiallyOn = power() else { return failure("WIFI_STATE_UNAVAILABLE") }
        guard initiallyOn else { return failure("WIFI_IS_OFF: turn Wi-Fi on before retrying.") }
        let off = setPower(false)
        guard off.status == 0, power() == false else { return recover(failure("WIFI_RESTART_FAILED", off.output)) }
        pause()
        guard sameDevice() else { return failure("STALE_DEVICE") }
        let on = setPower(true)
        guard on.status == 0, power() == true else { return recover(failure("WIFI_RESTART_FAILED", on.output)) }
        guard sameDevice() else { return failure("STALE_DEVICE") }
        let result = execute("/sbin/ifconfig", [device, "ether", address])
        return recover(result)
    }
}

enum ChangeCommand {
    static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func appleScript(forShellCommand command: String) -> String {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "do shell script \"\(escaped)\" with administrator privileges"
    }

    static func appleScript(device: String, address: String, registryID: UInt64,
                            expected: String, helperPath: String, restartWiFi: Bool = false) -> String? {
        guard MACAddress.validDevice(device), let mac = MACAddress.normalize(address),
              let before = MACAddress.normalize(expected), registryID > 0,
              helperPath.hasPrefix("/"), !helperPath.contains("\n") else { return nil }
        let command = [helperPath, restartWiFi ? "--apply-wifi" : "--apply", device, mac, String(registryID), before]
            .map(shellQuote).joined(separator: " ")
        return appleScript(forShellCommand: command)
    }

    static func runProcess(_ executable: String, arguments: [String]) -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return .init(status: process.terminationStatus,
                         output: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return .init(status: -1, output: error.localizedDescription)
        }
    }

    static func run(script: String) -> CommandResult {
        runProcess("/usr/bin/osascript", arguments: ["-e", script])
    }

    static func failureMessage(_ output: String) -> String {
        let text = output.lowercased()
        if text.contains("helper_hash_mismatch") {
            return "授权期间应用组件发生变化，已中止安装，请重试。"
        }
        if text.contains("invalid_helper_dir") || text.contains("invalid_sudoers_dir") {
            return "系统授权目录状态异常（检测到符号链接），已中止安装。"
        }
        if text.contains("visudo") || text.contains("syntax error") {
            return "免密规则语法校验未通过，未修改系统配置。"
        }
        if text.contains("a password is required") || text.contains("password is required") {
            return "免密授权未生效或已失效，请重新启用免密授权。"
        }
        if text.contains("wifi_restore_failed") {
            return "未能重新打开 Wi-Fi，请在系统设置中手动打开。"
        }
        if text.contains("wifi_is_off") {
            return "Wi-Fi 当前已关闭，请先打开 Wi-Fi 再重试。"
        }
        if text.contains("wifi_state_unavailable") || text.contains("wifi_restart_failed") {
            return "无法完成 Wi-Fi 重启，已停止改址。请查看详细信息。"
        }
        if text.contains("stale_device") || text.contains("stale_address") {
            return "授权期间网卡或地址发生变化，已停止修改。请刷新后重试。"
        }
        if text.contains("-128") || text.contains("user canceled") || text.contains("user cancelled") {
            return "已取消管理员授权，未执行修改。"
        }
        if text.contains("operation not supported") || text.contains("not supported") {
            return "网卡或驱动不支持修改 MAC 地址。"
        }
        if text.contains("permission denied") || text.contains("operation not permitted") {
            return "系统拒绝修改：权限不足或驱动限制。"
        }
        if text.contains("can't assign requested address") || text.contains("invalid argument") {
            return "网卡拒绝了这个地址，可能是地址限制或当前接口状态不允许。"
        }
        if text.contains("does not exist") || text.contains("no such") {
            return "网卡已断开或接口不存在，请刷新设备列表。"
        }
        return "修改失败，请查看系统返回的详细信息。"
    }
}

enum PasswordlessStatus: Equatable, Sendable {
    case notInstalled
    case active
    case needsUpdate
}

enum PasswordlessAuth {
    static let helperDirectory = "/Library/PrivilegedHelperTools"
    static let installedHelperPath = "/Library/PrivilegedHelperTools/local.savi.mac-switch.helper"
    static let sudoersDirectory = "/private/etc/sudoers.d"
    static let sudoersPath = "/private/etc/sudoers.d/mac-switch"

    static func validUsername(_ username: String) -> Bool {
        guard (1...64).contains(username.count), username != "ALL" else { return false }
        return username.range(of: "^[A-Za-z0-9_][A-Za-z0-9._-]*$", options: .regularExpression) != nil
    }

    static func validSHA256(_ digest: String) -> Bool {
        digest.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
    }

    static func sha256(fileAtPath path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = (try? handle.read(upToCount: 65536)) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func sudoersContent(username: String, sha256: String) -> String? {
        guard validUsername(username), validSHA256(sha256) else { return nil }
        return [
            "# Managed by MAC Switch (local.savi.mac-switch)",
            "Defaults!\(installedHelperPath) !requiretty",
            "\(username) ALL=(root) NOPASSWD: sha256:\(sha256) \(installedHelperPath)"
        ].joined(separator: "\n") + "\n"
    }

    static func installShellScript(bundledHelperPath: String, username: String, expectedSHA256: String) -> String? {
        guard bundledHelperPath.hasPrefix("/"), !bundledHelperPath.contains("\n"),
              let sudoers = sudoersContent(username: username, sha256: expectedSHA256) else { return nil }
        let lines = sudoers.split(separator: "\n", omittingEmptySubsequences: true)
            .map { ChangeCommand.shellQuote(String($0)) }
            .joined(separator: " ")
        let qSrc = ChangeCommand.shellQuote(bundledHelperPath)
        let qHash = ChangeCommand.shellQuote(expectedSHA256)
        let qDir = ChangeCommand.shellQuote(helperDirectory)
        let qDst = ChangeCommand.shellQuote(installedHelperPath)
        let qSudoDir = ChangeCommand.shellQuote(sudoersDirectory)
        let qSudoDst = ChangeCommand.shellQuote(sudoersPath)
        return [
            "set -eu",
            "umask 077",
            "HELPER_DIR=\(qDir)",
            "HELPER_DST=\(qDst)",
            "SUDOERS_DIR=\(qSudoDir)",
            "SUDOERS_DST=\(qSudoDst)",
            "TMP_HELPER=\"$HELPER_DIR/.local.savi.mac-switch.helper.$$\"",
            "TMP_SUDOERS=\"$SUDOERS_DIR/.mac-switch.$$\"",
            "cleanup() { /bin/rm -f \"$TMP_HELPER\" \"$TMP_SUDOERS\"; }",
            "trap cleanup EXIT",
            "if [ -L \"$HELPER_DIR\" ]; then echo 'INVALID_HELPER_DIR: Helper directory cannot be a symlink.' >&2; exit 10; fi",
            "if [ ! -d \"$HELPER_DIR\" ]; then /usr/bin/install -d -o root -g wheel -m 1755 \"$HELPER_DIR\"; fi",
            "if [ -L \"$SUDOERS_DIR\" ]; then echo 'INVALID_SUDOERS_DIR: sudoers.d cannot be a symlink.' >&2; exit 11; fi",
            "if [ ! -d \"$SUDOERS_DIR\" ]; then /usr/bin/install -d -o root -g wheel -m 0755 \"$SUDOERS_DIR\"; fi",
            "/bin/rm -f \"$TMP_HELPER\" \"$TMP_SUDOERS\"",
            "/usr/bin/install -o root -g wheel -m 0755 \(qSrc) \"$TMP_HELPER\"",
            "ACTUAL_HASH=$(/usr/bin/shasum -a 256 \"$TMP_HELPER\" | /usr/bin/awk '{print $1}')",
            "if [ \"$ACTUAL_HASH\" != \(qHash) ]; then echo 'HELPER_HASH_MISMATCH: Helper binary changed during authorization.' >&2; exit 12; fi",
            "/bin/mv -f \"$TMP_HELPER\" \"$HELPER_DST\"",
            "/usr/bin/printf '%s\\n' \(lines) > \"$TMP_SUDOERS\"",
            "/usr/sbin/chown root:wheel \"$TMP_SUDOERS\"",
            "/bin/chmod 0440 \"$TMP_SUDOERS\"",
            "/usr/sbin/visudo -cf \"$TMP_SUDOERS\" >/dev/null",
            "/bin/mv -f \"$TMP_SUDOERS\" \"$SUDOERS_DST\""
        ].joined(separator: "; ")
    }

    static func installAppleScript(bundledHelperPath: String, username: String, expectedSHA256: String) -> String? {
        guard let shell = installShellScript(bundledHelperPath: bundledHelperPath,
                                             username: username,
                                             expectedSHA256: expectedSHA256) else { return nil }
        return ChangeCommand.appleScript(forShellCommand: shell)
    }

    static func uninstallShellScript() -> String {
        "set -eu; /bin/rm -f \(ChangeCommand.shellQuote(sudoersPath)) \(ChangeCommand.shellQuote(installedHelperPath))"
    }

    static func uninstallAppleScript() -> String {
        ChangeCommand.appleScript(forShellCommand: uninstallShellScript())
    }

    private static func lstatInfo(_ path: String) -> stat? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return info
    }

    static func isSecureInstalledHelper(at path: String = installedHelperPath,
                                        directory: String = helperDirectory) -> Bool {
        guard let dirInfo = lstatInfo(directory),
              (dirInfo.st_mode & S_IFMT) == S_IFDIR,
              dirInfo.st_uid == 0,
              (dirInfo.st_mode & 0o022) == 0 else { return false }
        guard let fileInfo = lstatInfo(path),
              (fileInfo.st_mode & S_IFMT) == S_IFREG,
              fileInfo.st_uid == 0,
              fileInfo.st_gid == 0,
              (fileInfo.st_mode & 0o022) == 0,
              (fileInfo.st_mode & 0o111) != 0 else { return false }
        return true
    }

    static func installedHelperMatches(bundledHelperPath: String,
                                       installedPath: String = installedHelperPath,
                                       directory: String = helperDirectory) -> Bool {
        guard isSecureInstalledHelper(at: installedPath, directory: directory),
              let expected = sha256(fileAtPath: bundledHelperPath),
              let actual = sha256(fileAtPath: installedPath) else { return false }
        return expected == actual
    }

    static func checkAuthorization() -> CommandResult {
        ChangeCommand.runProcess("/usr/bin/sudo", arguments: ["-k", "-n", "--", installedHelperPath, "--check-auth"])
    }

    static func status(bundledHelperPath: String) -> PasswordlessStatus {
        let helperExists = lstatInfo(installedHelperPath) != nil
        let sudoersExists = lstatInfo(sudoersPath) != nil
        guard helperExists || sudoersExists else { return .notInstalled }
        guard installedHelperMatches(bundledHelperPath: bundledHelperPath) else { return .needsUpdate }
        let check = checkAuthorization()
        if check.status == 0 && check.output.contains("AUTHORIZED") {
            return .active
        }
        return .needsUpdate
    }

    static func sudoApplyArguments(device: String, address: String, registryID: UInt64,
                                   expected: String, restartWiFi: Bool = false) -> [String]? {
        guard MACAddress.validDevice(device), let mac = MACAddress.normalize(address),
              let before = MACAddress.normalize(expected), registryID > 0 else { return nil }
        return ["-k", "-n", "--", installedHelperPath,
                restartWiFi ? "--apply-wifi" : "--apply",
                device, mac, String(registryID), before]
    }

    static func runPasswordlessApply(device: String, address: String, registryID: UInt64,
                                     expected: String, restartWiFi: Bool = false) -> CommandResult? {
        guard let arguments = sudoApplyArguments(device: device, address: address, registryID: registryID,
                                                 expected: expected, restartWiFi: restartWiFi) else { return nil }
        return ChangeCommand.runProcess("/usr/bin/sudo", arguments: arguments)
    }

    static func requiresPasswordFallback(_ result: CommandResult) -> Bool {
        guard result.status != 0 else { return false }
        let text = result.output.lowercased()
        return text.contains("a password is required") || text.contains("password is required")
    }
}
