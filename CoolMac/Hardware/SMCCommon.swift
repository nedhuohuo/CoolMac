import Foundation
import IOKit

/// AppleSMC 用户态/内核态共享错误类型
enum SMCError: Error, LocalizedError {
    case serviceNotFound
    case openFailed(kern_return_t)
    case callFailed(key: String, selector: UInt8, kr: kern_return_t, smcResult: UInt8)
    case invalidKeyLength(String)
    case unsupportedDataType(key: String, type: String, size: UInt32)
    case invalidValue(key: String, detail: String)

    var errorDescription: String? {
        switch self {
        case .serviceNotFound:
            return "未找到 AppleSMC IOService"
        case .openFailed(let kr):
            return "打开 AppleSMC 失败 (kern_return=\(kr))"
        case .callFailed(let key, let selector, let kr, let smcResult):
            return "SMC 调用失败 key=\(key) cmd=\(selector) kr=\(kr) result=\(smcResult)"
        case .invalidKeyLength(let key):
            return "SMC 键名必须为 4 字节 ASCII: \(key)"
        case .unsupportedDataType(let key, let type, let size):
            return "不支持的 SMC 数据类型 key=\(key) type='\(type)' size=\(size)"
        case .invalidValue(let key, let detail):
            return "SMC 键值无效 key=\(key): \(detail)"
        }
    }
}

/// SMC 键元信息（通过 kSMCGetKeyInfo 查询，严禁硬编码猜测类型）
struct SMCKeyInfo {
    let dataSize: UInt32
    let dataType: UInt32
    let dataAttributes: UInt8

    var dataTypeString: String {
        SMCFourCC.decode(dataType)
    }
}

/// 4 字符 SMC 键名与类型编解码
enum SMCFourCC {
    static func encode(_ string: String) throws -> UInt32 {
        let bytes = Array(string.utf8)
        guard bytes.count == 4 else {
            throw SMCError.invalidKeyLength(string)
        }
        return (UInt32(bytes[0]) << 24)
            | (UInt32(bytes[1]) << 16)
            | (UInt32(bytes[2]) << 8)
            | UInt32(bytes[3])
    }

    static func decode(_ value: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        ]
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// AppleSMC 80 字节通信包（使用固定 80 字节缓冲按精确 C ABI 偏移读写，免疫 Swift 结构体字段重排）
///
/// 布局对应内核 SMCKeyData_t (80 bytes):
/// - 0..3   : UInt32 key
/// - 4..11  : SMCKeyData_vers_t (6B + 2B pad)
/// - 12..27 : SMCKeyData_pLimitData_t (16B)
/// - 28..31 : keyInfo.dataSize (UInt32)
/// - 32..35 : keyInfo.dataType (UInt32)
/// - 36     : keyInfo.dataAttributes (UInt8, +3B pad)
/// - 40     : result (UInt8)
/// - 41     : status (UInt8)
/// - 42     : data8 (UInt8, +1B pad)
/// - 44..47 : data32 (UInt32)
/// - 48..79 : bytes[32]
struct SMCKeyDataPacket {
    static let byteCount = 80
    static let bytesOffset = 48
    static let maxPayloadBytes = 32

    private var storage: [UInt8] = Array(repeating: 0, count: SMCKeyDataPacket.byteCount)

    var key: UInt32 {
        get { readUInt32(at: 0) }
        set { writeUInt32(newValue, at: 0) }
    }

    var keyInfoDataSize: UInt32 {
        get { readUInt32(at: 28) }
        set { writeUInt32(newValue, at: 28) }
    }

    var keyInfoDataType: UInt32 {
        get { readUInt32(at: 32) }
        set { writeUInt32(newValue, at: 32) }
    }

    var keyInfoDataAttributes: UInt8 {
        get { storage[36] }
        set { storage[36] = newValue }
    }

    var result: UInt8 {
        get { storage[40] }
        set { storage[40] = newValue }
    }

    var status: UInt8 {
        get { storage[41] }
        set { storage[41] = newValue }
    }

    var data8: UInt8 {
        get { storage[42] }
        set { storage[42] = newValue }
    }

    var data32: UInt32 {
        get { readUInt32(at: 44) }
        set { writeUInt32(newValue, at: 44) }
    }

    func payloadBytes(count: Int) -> [UInt8] {
        let clamped = min(max(count, 0), Self.maxPayloadBytes)
        return Array(storage[Self.bytesOffset..<(Self.bytesOffset + clamped)])
    }

    mutating func setPayloadBytes(_ bytes: [UInt8]) {
        for index in 0..<Self.maxPayloadBytes {
            storage[Self.bytesOffset + index] = index < bytes.count ? bytes[index] : 0
        }
    }

    func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try storage.withUnsafeBytes(body)
    }

    mutating func withUnsafeMutableBytes<R>(_ body: (UnsafeMutableRawBufferPointer) throws -> R) rethrows -> R {
        try storage.withUnsafeMutableBytes(body)
    }

    private func readUInt32(at offset: Int) -> UInt32 {
        storage.withUnsafeBytes { raw in
            raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
        }
    }

    private mutating func writeUInt32(_ value: UInt32, at offset: Int) {
        storage.withUnsafeMutableBytes { dst in
            dst.storeBytes(of: value, toByteOffset: offset, as: UInt32.self)
        }
    }
}

/// SMC 数据类型编解码（按硬件 kSMCGetKeyInfo 报告的真实类型处理）
enum SMCValueCodec {
    static func decodeDouble(key: String, info: SMCKeyInfo, bytes: [UInt8]) throws -> Double {
        let type = info.dataTypeString
        switch type {
        case "flt ":
            guard info.dataSize == 4, bytes.count >= 4 else {
                throw SMCError.unsupportedDataType(key: key, type: type, size: info.dataSize)
            }
            // Apple Silicon SMC 的 flt 为小端 IEEE 754 单精度浮点
            let bits = UInt32(bytes[0])
                | (UInt32(bytes[1]) << 8)
                | (UInt32(bytes[2]) << 16)
                | (UInt32(bytes[3]) << 24)
            let decoded = Double(Float(bitPattern: bits))
            guard decoded.isFinite else {
                throw SMCError.invalidValue(key: key, detail: "SMC 返回非有限浮点值")
            }
            return decoded

        case "fpe2":
            guard info.dataSize == 2, bytes.count >= 2 else {
                throw SMCError.unsupportedDataType(key: key, type: type, size: info.dataSize)
            }
            let raw = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
            return Double(raw) / 4.0

        case "sp78":
            guard info.dataSize == 2, bytes.count >= 2 else {
                throw SMCError.unsupportedDataType(key: key, type: type, size: info.dataSize)
            }
            let raw = Int16(bitPattern: (UInt16(bytes[0]) << 8) | UInt16(bytes[1]))
            return Double(raw) / 256.0

        case "ui8 ":
            guard info.dataSize == 1, bytes.count >= 1 else {
                throw SMCError.unsupportedDataType(key: key, type: type, size: info.dataSize)
            }
            return Double(bytes[0])

        case "ui16":
            guard info.dataSize == 2, bytes.count >= 2 else {
                throw SMCError.unsupportedDataType(key: key, type: type, size: info.dataSize)
            }
            let raw = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
            return Double(raw)

        case "ui32":
            guard info.dataSize == 4, bytes.count >= 4 else {
                throw SMCError.unsupportedDataType(key: key, type: type, size: info.dataSize)
            }
            let raw = (UInt32(bytes[0]) << 24)
                | (UInt32(bytes[1]) << 16)
                | (UInt32(bytes[2]) << 8)
                | UInt32(bytes[3])
            return Double(raw)

        default:
            throw SMCError.unsupportedDataType(key: key, type: type, size: info.dataSize)
        }
    }

    static func encodeDouble(_ value: Double, key: String, info: SMCKeyInfo) throws -> [UInt8] {
        guard value.isFinite else {
            throw SMCError.invalidValue(key: key, detail: "非有限浮点数 \(value)")
        }
        let type = info.dataTypeString
        switch type {
        case "flt ":
            guard info.dataSize == 4 else {
                throw SMCError.unsupportedDataType(key: key, type: type, size: info.dataSize)
            }
            let bits = Float(value).bitPattern
            return [
                UInt8(bits & 0xFF),
                UInt8((bits >> 8) & 0xFF),
                UInt8((bits >> 16) & 0xFF),
                UInt8((bits >> 24) & 0xFF)
            ]

        case "fpe2":
            guard info.dataSize == 2 else {
                throw SMCError.unsupportedDataType(key: key, type: type, size: info.dataSize)
            }
            let scaled = max(0.0, min(Double(UInt16.max), (value * 4.0).rounded()))
            let raw = UInt16(scaled)
            return [UInt8((raw >> 8) & 0xFF), UInt8(raw & 0xFF)]

        case "ui8 ":
            guard info.dataSize == 1 else {
                throw SMCError.unsupportedDataType(key: key, type: type, size: info.dataSize)
            }
            let clamped = max(0.0, min(Double(UInt8.max), value.rounded()))
            return [UInt8(clamped)]

        case "ui16":
            guard info.dataSize == 2 else {
                throw SMCError.unsupportedDataType(key: key, type: type, size: info.dataSize)
            }
            let clamped = max(0.0, min(Double(UInt16.max), value.rounded()))
            let raw = UInt16(clamped)
            return [UInt8((raw >> 8) & 0xFF), UInt8(raw & 0xFF)]

        default:
            throw SMCError.unsupportedDataType(key: key, type: type, size: info.dataSize)
        }
    }
}

/// AppleSMC IOKit 连接封装（非线程安全，调用方需在单一线程/串行队列持有）
final class SMCConnection {
    private static let handleYPCEventSelector: UInt32 = 2
    private static let cmdReadBytes: UInt8 = 5
    private static let cmdWriteBytes: UInt8 = 6
    private static let cmdGetKeyInfo: UInt8 = 9

    private var connection: io_connect_t = 0
    private var keyInfoCache: [String: SMCKeyInfo] = [:]

    init() throws {
        let matching = IOServiceMatching("AppleSMC")
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else {
            throw SMCError.serviceNotFound
        }
        defer { IOObjectRelease(service) }

        var conn: io_connect_t = 0
        let kr = IOServiceOpen(service, mach_task_self_, 0, &conn)
        guard kr == kIOReturnSuccess else {
            throw SMCError.openFailed(kr)
        }
        self.connection = conn
    }

    deinit {
        if connection != 0 {
            IOServiceClose(connection)
            connection = 0
        }
    }

    func getKeyInfo(_ key: String) throws -> SMCKeyInfo {
        if let cached = keyInfoCache[key] {
            return cached
        }
        var input = SMCKeyDataPacket()
        input.key = try SMCFourCC.encode(key)
        input.data8 = Self.cmdGetKeyInfo

        let output = try call(key: key, input: input)
        let info = SMCKeyInfo(
            dataSize: output.keyInfoDataSize,
            dataType: output.keyInfoDataType,
            dataAttributes: output.keyInfoDataAttributes
        )
        keyInfoCache[key] = info
        return info
    }

    func readBytes(_ key: String) throws -> (info: SMCKeyInfo, bytes: [UInt8]) {
        let info = try getKeyInfo(key)
        var input = SMCKeyDataPacket()
        input.key = try SMCFourCC.encode(key)
        input.keyInfoDataSize = info.dataSize
        input.data8 = Self.cmdReadBytes

        let output = try call(key: key, input: input)
        return (info, output.payloadBytes(count: Int(info.dataSize)))
    }

    func readDouble(_ key: String) throws -> Double {
        let (info, bytes) = try readBytes(key)
        return try SMCValueCodec.decodeDouble(key: key, info: info, bytes: bytes)
    }

    func writeDouble(_ key: String, value: Double) throws {
        let info = try getKeyInfo(key)
        let encoded = try SMCValueCodec.encodeDouble(value, key: key, info: info)
        var input = SMCKeyDataPacket()
        input.key = try SMCFourCC.encode(key)
        input.keyInfoDataSize = info.dataSize
        input.data8 = Self.cmdWriteBytes
        input.setPayloadBytes(encoded)

        _ = try call(key: key, input: input)
    }

    private func call(key: String, input: SMCKeyDataPacket) throws -> SMCKeyDataPacket {
        var output = SMCKeyDataPacket()
        var outputSize = SMCKeyDataPacket.byteCount
        let kr: kern_return_t = input.withUnsafeBytes { inputRaw in
            output.withUnsafeMutableBytes { outputRaw in
                guard let inPtr = inputRaw.baseAddress, let outPtr = outputRaw.baseAddress else {
                    return kIOReturnBadArgument
                }
                return IOConnectCallStructMethod(
                    connection,
                    Self.handleYPCEventSelector,
                    inPtr,
                    SMCKeyDataPacket.byteCount,
                    outPtr,
                    &outputSize
                )
            }
        }
        guard kr == kIOReturnSuccess, output.result == 0 else {
            throw SMCError.callFailed(key: key, selector: input.data8, kr: kr, smcResult: output.result)
        }
        return output
    }
}
