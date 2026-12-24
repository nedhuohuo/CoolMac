import CoreFoundation
import Darwin
import IOKit
import Foundation
import CoolMacCore

/// 非特权 IOHID 温度采集结果
struct TemperatureSnapshot: Sendable {
    /// 全部有效 PMU tdie* 传感器峰值（默认核心温度 soc_peak）
    let corePeakC: Double?
    var batteryTempC: Double?
    /// 经过实例去重与范围过滤的全部有效温度传感器列表
    let sensors: [SensorOption]
}

/// 基于私有 IOKit IOHIDEventSystemClient 动态绑定的非特权温度读取器（对齐规格 3.2）
final class IOHIDTemperatureReader {
    private typealias CreateClientFn = @convention(c) (CFAllocator?) -> Unmanaged<AnyObject>?
    private typealias SetMatchingFn = @convention(c) (AnyObject, CFDictionary) -> Void
    private typealias CopyServicesFn = @convention(c) (AnyObject) -> Unmanaged<CFArray>?
    private typealias CopyPropertyFn = @convention(c) (AnyObject, CFString) -> Unmanaged<AnyObject>?
    private typealias GetRegistryIDFn = @convention(c) (AnyObject) -> Unmanaged<AnyObject>?
    private typealias CopyEventFn = @convention(c) (AnyObject, Int64, Int32, Int64) -> Unmanaged<AnyObject>?
    private typealias GetFloatValueFn = @convention(c) (AnyObject, Int32) -> Double

    private static let eventTypeTemperature: Int64 = 15
    /// IOHIDEventFieldBase(kIOHIDEventTypeTemperature) = 15 << 16 (0x000F0000)
    private static let fieldTemperatureLevel: Int32 = 15 << 16
    private static let validTempRange = 5.0...125.0

    private struct CachedSensorService {
        let service: AnyObject
        let id: String
        let displayName: String
        let isDieSensor: Bool
    }

    private let iokitHandle: UnsafeMutableRawPointer?
    private let createClient: CreateClientFn?
    private let setMatching: SetMatchingFn?
    private let copyServices: CopyServicesFn?
    private let copyProperty: CopyPropertyFn?
    private let getRegistryID: GetRegistryIDFn?
    private let copyEvent: CopyEventFn?
    private let getFloatValue: GetFloatValueFn?
    private var eventClient: AnyObject?
    private var cachedServices: [CachedSensorService] = []

    init() {
        let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY)
        self.iokitHandle = handle
        guard let handle else {
            self.createClient = nil
            self.setMatching = nil
            self.copyServices = nil
            self.copyProperty = nil
            self.getRegistryID = nil
            self.copyEvent = nil
            self.getFloatValue = nil
            return
        }

        self.createClient = Self.loadSymbol(handle, "IOHIDEventSystemClientCreate", as: CreateClientFn.self)
        self.setMatching = Self.loadSymbol(handle, "IOHIDEventSystemClientSetMatching", as: SetMatchingFn.self)
        self.copyServices = Self.loadSymbol(handle, "IOHIDEventSystemClientCopyServices", as: CopyServicesFn.self)
        self.copyProperty = Self.loadSymbol(handle, "IOHIDServiceClientCopyProperty", as: CopyPropertyFn.self)
        self.getRegistryID = Self.loadSymbol(handle, "IOHIDServiceClientGetRegistryID", as: GetRegistryIDFn.self)
        self.copyEvent = Self.loadSymbol(handle, "IOHIDServiceClientCopyEvent", as: CopyEventFn.self)
        self.getFloatValue = Self.loadSymbol(handle, "IOHIDEventGetFloatValue", as: GetFloatValueFn.self)

        if let createClient, let setMatching, let client = createClient(kCFAllocatorDefault)?.takeRetainedValue() {
            // 仅匹配 Apple Silicon 温度传感器服务（PrimaryUsagePage 0xFF00, PrimaryUsage 5）
            let matching: [String: Any] = [
                "PrimaryUsagePage": 0xFF00,
                "PrimaryUsage": 5
            ]
            setMatching(client, matching as CFDictionary)
            self.eventClient = client
        }
    }

    deinit {
        eventClient = nil
        if let iokitHandle {
            dlclose(iokitHandle)
        }
    }

    /// 休眠唤醒或异常时清空 HID 服务缓存，确保下次采样重新枚举最新服务实例
    func invalidateServiceCache() {
        cachedServices.removeAll()
    }

    /// 采样温度传感器；dieOnly=true 时仅采样 PMU tdie* 传感器以降低折叠态 CPU 开销
    func readTemperatures(dieOnly: Bool = false) -> TemperatureSnapshot {
        // 主传感器不可用或菜单折叠时也独立采集电池。
        var snapshot = readHIDTemperatures(dieOnly: dieOnly)
        snapshot.batteryTempC = readBatteryTemperature()
        return snapshot
    }

    private func readBatteryTemperature() -> Double? {
        let battery = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard battery != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(battery) }
        guard let raw = IORegistryEntryCreateCFProperty(
            battery, "Temperature" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? NSNumber else { return nil }
        // AppleSmartBattery 顶层 Temperature 以百分之一摄氏度记录。
        let celsius = raw.doubleValue / 100
        return FanControlEngine.validTemperatureRange.contains(celsius) ? celsius : nil
    }

    private func readHIDTemperatures(dieOnly: Bool) -> TemperatureSnapshot {
        guard let copyEvent, let getFloatValue else {
            return TemperatureSnapshot(corePeakC: nil, sensors: [])
        }
        if cachedServices.isEmpty {
            rebuildServiceCache()
        }
        guard !cachedServices.isEmpty else {
            return TemperatureSnapshot(corePeakC: nil, sensors: [])
        }

        var snapshot = sampleCachedServices(dieOnly: dieOnly, copyEvent: copyEvent, getFloatValue: getFloatValue)
        // 若缓存服务全部读取失败（如服务句柄重建），清空并重建缓存重试一次
        if snapshot.sensors.isEmpty {
            rebuildServiceCache()
            if !cachedServices.isEmpty {
                snapshot = sampleCachedServices(dieOnly: dieOnly, copyEvent: copyEvent, getFloatValue: getFloatValue)
            }
        }
        return snapshot
    }

    private func sampleCachedServices(
        dieOnly: Bool,
        copyEvent: CopyEventFn,
        getFloatValue: GetFloatValueFn
    ) -> TemperatureSnapshot {
        var sensors: [SensorOption] = []
        sensors.reserveCapacity(cachedServices.count)
        var diePeakC: Double?

        for item in cachedServices {
            if dieOnly && !item.isDieSensor { continue }
            guard let event = copyEvent(item.service, Self.eventTypeTemperature, 0, 0)?.takeRetainedValue() else {
                continue
            }
            let tempC = getFloatValue(event, Self.fieldTemperatureLevel)
            guard tempC.isFinite, Self.validTempRange.contains(tempC) else {
                continue
            }

            if item.isDieSensor {
                diePeakC = max(diePeakC ?? tempC, tempC)
            }
            sensors.append(
                SensorOption(
                    id: item.id,
                    displayName: item.displayName,
                    temperatureC: tempC,
                    isDieSensor: item.isDieSensor
                )
            )
        }
        return TemperatureSnapshot(corePeakC: diePeakC, sensors: sensors)
    }

    /// 一次性发现并缓存 HID 温度服务；按 (product, registryID) 稳定排序后生成跨重启不变的 hid:<product>#<occurrence> ID
    private func rebuildServiceCache() {
        guard
            let eventClient,
            let copyServices,
            let copyProperty,
            let services = copyServices(eventClient)?.takeRetainedValue() as? [AnyObject]
        else {
            cachedServices = []
            return
        }

        var rawEntries: [(service: AnyObject, product: String, registryID: UInt64, originalOrder: Int)] = []
        for (idx, service) in services.enumerated() {
            guard let productObj = copyProperty(service, "Product" as CFString)?.takeRetainedValue() as? String else {
                continue
            }
            let product = productObj.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !product.isEmpty, !product.localizedCaseInsensitiveContains("tcal") else {
                continue
            }
            let regID = (getRegistryID?(service)?.takeUnretainedValue() as? NSNumber)?.uint64Value ?? UInt64.max
            rawEntries.append((service: service, product: product, registryID: regID, originalOrder: idx))
        }

        // 先按 Product 与硬件树 RegistryID 稳定排序，再赋予确定性同名序号，不把易变 RegistryID 编进持久化 sensorId
        rawEntries.sort { lhs, rhs in
            if lhs.product != rhs.product { return lhs.product < rhs.product }
            if lhs.registryID != rhs.registryID { return lhs.registryID < rhs.registryID }
            return lhs.originalOrder < rhs.originalOrder
        }

        var totalByProduct: [String: Int] = [:]
        for entry in rawEntries {
            totalByProduct[entry.product, default: 0] += 1
        }

        var seenByProduct: [String: Int] = [:]
        cachedServices = rawEntries.map { entry in
            let occurrence = (seenByProduct[entry.product] ?? 0) + 1
            seenByProduct[entry.product] = occurrence
            let duplicateCount = totalByProduct[entry.product] ?? 1

            let sensorId = "hid:\(entry.product)#\(occurrence)"
            let displayName = duplicateCount > 1 ? "\(entry.product) #\(occurrence)" : entry.product
            let isDie = entry.product.lowercased().contains("tdie")
            return CachedSensorService(
                service: entry.service,
                id: sensorId,
                displayName: displayName,
                isDieSensor: isDie
            )
        }
    }

    private static func loadSymbol<T>(_ handle: UnsafeMutableRawPointer, _ name: String, as type: T.Type) -> T? {
        guard let sym = dlsym(handle, name) else { return nil }
        return unsafeBitCast(sym, to: type)
    }
}
