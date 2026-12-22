import Foundation
import IOKit
import IOKit.ps

/// 免 sudo 直接读取 AppleSMC 硬件传感器（整机实时功耗 PSTR + 双风扇转速 F0Ac/F1Ac）
/// 并结合 AppleSmartBattery 获取电池电量、供电状态及功耗回退值
final class SMCReader {
    private var conn: io_connect_t = 0
    private var isOpen: Bool = false

    // 缓存风扇静态参数（数量与最小/最大转速），避免每次采样重复查询
    private var cachedFanCount: Int?
    private var cachedFanLimits: [(min: Double, max: Double)] = []

    init() {
        openConnection()
    }

    deinit {
        if isOpen {
            IOServiceClose(conn)
        }
    }

    private func openConnection() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }

        if IOServiceOpen(service, mach_task_self_, 0, &conn) == kIOReturnSuccess {
            isOpen = true
        }
    }

    private func fourCC(_ s: String) -> UInt32 {
        var res: UInt32 = 0
        for b in s.utf8 {
            res = (res << 8) | UInt32(b)
        }
        return res
    }

    private func fourCCStr(_ v: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((v >> 24) & 0xff),
            UInt8((v >> 16) & 0xff),
            UInt8((v >> 8) & 0xff),
            UInt8(v & 0xff)
        ]
        return String(bytes: bytes, encoding: .ascii) ?? "????"
    }

    /// 精确匹配 64 位 macOS AppleSMC 80 字节 C 结构体布局
    private func readKey(_ key: String) -> (type: String, bytes: [UInt8])? {
        if !isOpen { openConnection() }
        guard isOpen else { return nil }

        var inp = [UInt8](repeating: 0, count: 80)
        var out = [UInt8](repeating: 0, count: 80)
        var k = fourCC(key)
        withUnsafeBytes(of: &k) { inp.replaceSubrange(0..<4, with: $0) }
        inp[42] = 9 // kSMCGetKeyInfo

        var outSize = 80
        let r1 = IOConnectCallStructMethod(conn, 2, &inp, 80, &out, &outSize)
        guard r1 == kIOReturnSuccess else { return nil }

        let dataSize = out.withUnsafeBytes { $0.load(fromByteOffset: 28, as: UInt32.self) }
        let dataType = out.withUnsafeBytes { $0.load(fromByteOffset: 32, as: UInt32.self) }
        guard dataSize > 0 else { return nil }

        inp.replaceSubrange(28..<32, with: out[28..<32])
        inp[42] = 5 // kSMCReadKey
        out = [UInt8](repeating: 0, count: 80)
        outSize = 80

        let r2 = IOConnectCallStructMethod(conn, 2, &inp, 80, &out, &outSize)
        guard r2 == kIOReturnSuccess else { return nil }

        let count = Int(min(dataSize, 32))
        return (fourCCStr(dataType), Array(out[48..<(48 + count)]))
    }

    private func decodeDouble(_ key: String) -> Double? {
        guard let (dtype, bytes) = readKey(key) else { return nil }
        switch dtype {
        case "flt ":
            guard bytes.count >= 4 else { return nil }
            let val = bytes.withUnsafeBytes { $0.load(as: Float.self) }
            return Double(val)
        case "ui8 ":
            guard bytes.count >= 1 else { return nil }
            return Double(bytes[0])
        case "ui16":
            guard bytes.count >= 2 else { return nil }
            return Double((UInt16(bytes[0]) << 8) | UInt16(bytes[1]))
        case "fpe2":
            guard bytes.count >= 2 else { return nil }
            return Double((Int(bytes[0]) << 6) + (Int(bytes[1]) >> 2))
        case "sp78":
            guard bytes.count >= 2 else { return nil }
            let raw = (Int16(bytes[0]) << 8) | Int16(bytes[1])
            return Double(raw) / 256.0
        default:
            return nil
        }
    }

    private func readFans() -> [FanReading] {
        let count: Int
        if let cached = cachedFanCount {
            count = cached
        } else {
            let detected = Int(decodeDouble("FNum") ?? 0)
            cachedFanCount = detected
            cachedFanLimits = (0..<detected).map { idx in
                let mn = decodeDouble("F\(idx)Mn") ?? 1200
                let mx = decodeDouble("F\(idx)Mx") ?? 5500
                return (mn, mx)
            }
            count = detected
        }

        guard count > 0 else { return [] }
        var readings: [FanReading] = []
        for idx in 0..<count {
            let rpm = max(0, decodeDouble("F\(idx)Ac") ?? 0)
            let limits: (min: Double, max: Double) = idx < cachedFanLimits.count
                ? cachedFanLimits[idx]
                : (min: 1200.0, max: 5500.0)
            let label: String
            if count == 2 {
                label = idx == 0 ? "左风扇" : "右风扇"
            } else {
                label = "风扇 \(idx + 1)"
            }
            readings.append(FanReading(
                id: idx,
                name: label,
                currentRPM: rpm,
                minRPM: limits.min,
                maxRPM: limits.max
            ))
        }
        return readings
    }

    private struct BatteryInfo {
        let isOnAC: Bool
        let isCharging: Bool
        let percent: Int
        let telemetrySystemWatts: Double?
    }

    private func readBatteryInfo() -> BatteryInfo {
        var isOnAC = false
        var isCharging = false
        var percent = 0
        var telemetryWatts: Double? = nil

        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        if service != 0 {
            defer { IOObjectRelease(service) }
            var propsRef: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == kIOReturnSuccess,
               let dict = propsRef?.takeRetainedValue() as? [String: Any] {
                if let ext = dict["ExternalConnected"] as? Bool {
                    isOnAC = ext
                }
                if let chg = dict["IsCharging"] as? Bool {
                    isCharging = chg
                }
                if let cur = dict["CurrentCapacity"] as? Int,
                   let maxC = dict["MaxCapacity"] as? Int, maxC > 0 {
                    percent = min(max(Int(round(Double(cur) / Double(maxC) * 100.0)), 0), 100)
                }
                if let telemetry = dict["PowerTelemetryData"] as? [String: Any],
                   let sysLoadMW = telemetry["SystemLoad"] as? NSNumber {
                    let mw = sysLoadMW.doubleValue
                    if mw > 0 && mw < 300_000 {
                        telemetryWatts = mw / 1000.0
                    }
                }
                if telemetryWatts == nil,
                   let voltageMV = dict["Voltage"] as? NSNumber,
                   let ampRaw = dict["InstantAmperage"] as? NSNumber {
                    let signedAmp = Int64(bitPattern: ampRaw.uint64Value)
                    let watts = abs(Double(signedAmp) * voltageMV.doubleValue) / 1_000_000.0
                    if watts > 0.1 && watts < 300 {
                        telemetryWatts = watts
                    }
                }
            }
        }

        return BatteryInfo(
            isOnAC: isOnAC,
            isCharging: isCharging,
            percent: percent,
            telemetrySystemWatts: telemetryWatts
        )
    }

    /// 采样整机实时功耗与风扇快照
    func sample() -> SystemPowerSnapshot {
        let fans = readFans()
        let battery = readBatteryInfo()

        // 优先使用 AppleSMC PSTR（整机总功率，插电与电池下均精准实时）
        var watts = 0.0
        var source = "--"
        if let pstr = decodeDouble("PSTR"), pstr >= 0.1 && pstr < 300.0 {
            watts = pstr
            source = "SMC"
        } else if let fallback = battery.telemetrySystemWatts {
            watts = fallback
            source = "Battery"
        }

        return SystemPowerSnapshot(
            systemWatts: watts,
            sourceLabel: source,
            fans: fans,
            isOnACPower: battery.isOnAC,
            batteryPercent: battery.percent,
            isCharging: battery.isCharging,
            timestamp: Date()
        )
    }
}
