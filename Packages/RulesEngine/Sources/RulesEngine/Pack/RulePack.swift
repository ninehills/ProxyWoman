import CBodyCodec
import Compression
import Foundation

public enum ZipError: Error, Equatable, Sendable {
    case entryTooLarge, invalidName, notAnArchive, tooLarge, tooManyEntries, expandedTooLarge, entryTooBig(String)
    case unsafeName(String), duplicateName(String), encrypted(String), unsupportedMethod(String)
    case symlinkOrSpecial(String), zip64, corrupt, crcMismatch(String), sizeMismatch(String), overlap
}

enum ZipFormat {
    static let localSignature: UInt32 = 0x0403_4b50, centralSignature: UInt32 = 0x0201_4b50, endSignature: UInt32 = 0x0605_4b50
    static let zip64LocSig: UInt32 = 0x0706_4b50, descSig: UInt32 = 0x0807_4b50
    static let dosTime: UInt16 = 0, dosDate: UInt16 = 0x0021, maxNameBytes = 255

    static func crc32(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return pw_zlib_crc32(0, ptr, raw.count)
        }
    }

    static func validateName(_ name: String) throws {
        let bytes = Array(name.utf8)
        guard !bytes.isEmpty, bytes.count <= maxNameBytes, !name.hasPrefix("/"), !name.contains("\\"),
            !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F || (0x80...0x9F).contains($0.value) }),
            !name.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
        else { throw ZipError.invalidName }
    }

    static func foldedKey(_ name: String) -> [UInt8] { name.utf8.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 } }
}

public struct ZipEntryInput: Sendable {
    public var name: String
    public var data: Data
    public init(name: String, data: Data) { (self.name, self.data) = (name, data) }
}

public enum ZipWriter {
    public static func write(_ entries: [ZipEntryInput]) throws -> Data {
        guard entries.count <= Int(UInt16.max) - 1 else { throw ZipError.entryTooLarge }
        var seen = Set<[UInt8]>()
        for entry in entries {
            try ZipFormat.validateName(entry.name)
            guard seen.insert(ZipFormat.foldedKey(entry.name)).inserted else { throw ZipError.invalidName }
        }
        var out = Data(), central = Data()
        let limit = Int(UInt32.max - 1)
        for entry in entries {
            guard entry.data.count <= limit else { throw ZipError.entryTooLarge }
            let nameBytes = Data(entry.name.utf8), (method, payload) = compress(entry.data), offset = out.count
            guard offset <= limit else { throw ZipError.entryTooLarge }
            let crc = ZipFormat.crc32(entry.data), flags: UInt16 = nameBytes.contains(where: { $0 >= 0x80 }) ? 0x0800 : 0, ver: UInt16 = method == 8 ? 20 : 10
            out.appendLE([ZipFormat.localSignature])
            out.appendLE([ver, flags, method, ZipFormat.dosTime, ZipFormat.dosDate])
            out.appendLE([crc, UInt32(payload.count), UInt32(entry.data.count)])
            out.appendLE([UInt16(nameBytes.count), 0])
            out.append(nameBytes)
            out.append(payload)

            central.appendLE([ZipFormat.centralSignature])
            central.appendLE([ver, ver, flags, method, ZipFormat.dosTime, ZipFormat.dosDate])
            central.appendLE([crc, UInt32(payload.count), UInt32(entry.data.count)])
            central.appendLE([UInt16(nameBytes.count), 0, 0, 0, 0])
            central.appendLE([UInt32(0), UInt32(offset)])
            central.append(nameBytes)
        }
        let dirOffset = out.count
        guard dirOffset + central.count + 22 <= limit else { throw ZipError.entryTooLarge }
        out.append(central)
        out.appendLE([ZipFormat.endSignature])
        out.appendLE([UInt16(0), 0, UInt16(entries.count), UInt16(entries.count)])
        out.appendLE([UInt32(central.count), UInt32(dirOffset)])
        out.appendLE([UInt16(0)])
        return out
    }

    private static func compress(_ data: Data) -> (method: UInt16, payload: Data) {
        guard data.count > 1 else { return (0, data) }
        let cap = data.count - 1
        var buf = [UInt8](repeating: 0, count: cap)
        let written = data.withUnsafeBytes { src in
            guard let base = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return buf.withUnsafeMutableBufferPointer { dst in dst.baseAddress.map { compression_encode_buffer($0, cap, base, data.count, nil, COMPRESSION_ZLIB) } ?? 0 }
        }
        return written > 0 && written < data.count ? (8, Data(buf[0..<written])) : (0, data)
    }
}

extension Data {
    fileprivate mutating func appendLE<T: FixedWidthInteger>(_ values: [T]) {
        for v in values {
            var le = v.littleEndian
            Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
        }
    }
}

public struct ZipArchive: Sendable {
    public struct Entry: Sendable, Equatable {
        public let name: String
        public let compressedSize: Int
        public let size: Int
    }
    private struct Record: Sendable {
        let method: UInt16
        let crc: UInt32
        let dataStart: Int
        let compressedSize: Int
        let size: Int
    }

    public let entries: [Entry]
    private let data: Data
    private let records: [String: Record]
    static let inflateChunk = 64 * 1024, endRecordLength = 22, centralRecordLength = 46, localHeaderLength = 30, maxDeflateRatio = 1032

    public static func open(_ data: Data, limits: RulesLimits, entryLimit: (String) -> Int) throws -> ZipArchive {
        guard data.count <= limits.packFileBytes else { throw ZipError.tooLarge }
        guard data.count >= endRecordLength else { throw ZipError.notAnArchive }
        let (entries, records) = try withoutActuallyEscaping(entryLimit) { limit in
            try data.withUnsafeBytes { try Parser(bytes: $0, limits: limits, entryLimit: limit).parse() }
        }
        return ZipArchive(entries: entries, data: data, records: records)
    }

    public func contents(of name: String) throws -> Data {
        guard let rec = records[name] else { throw ZipError.corrupt }
        let start = try checkedAdd(data.startIndex, rec.dataStart), end = try checkedAdd(start, rec.compressedSize)
        guard start >= data.startIndex, end <= data.endIndex else { throw ZipError.corrupt }
        let payload = data[start..<end], output: Data
        switch rec.method {
        case 0:
            guard payload.count == rec.size else { throw ZipError.sizeMismatch(name) }
            output = Data(payload)
        case 8: output = try Self.inflate(payload, declared: rec.size, name: name)
        default: throw ZipError.unsupportedMethod(name)
        }
        guard ZipFormat.crc32(output) == rec.crc else { throw ZipError.crcMismatch(name) }
        return output
    }

    static func inflate(_ payload: Data, declared: Int, name: String, observe: (Int) -> Void = { _ in }) throws -> Data {
        guard declared >= 0 else { throw ZipError.sizeMismatch(name) }
        let cap = try checkedAdd(declared, 1)
        guard !payload.isEmpty else { throw ZipError.corrupt }
        var status: Int32 = 0
        guard let stream = pw_zlib_create(2, &status) else { throw ZipError.corrupt }
        defer { pw_zlib_destroy(stream) }
        var scratch = [UInt8](repeating: 0, count: inflateChunk)
        return try payload.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { throw ZipError.corrupt }
            var output = Data(), offset = 0, total = 0
            output.reserveCapacity(min(declared, 16 * 1024 * 1024))
            while true {
                let room = min(inflateChunk, cap - total)
                guard room > 0 else { throw ZipError.sizeMismatch(name) }
                var consumed = 0, produced = 0
                let rc = scratch.withUnsafeMutableBufferPointer { pw_zlib_inflate(stream, base.advanced(by: offset), raw.count - offset, &consumed, $0.baseAddress, room, &produced) }
                offset += consumed
                if produced > 0 {
                    total = try checkedAdd(total, produced)
                    observe(total)
                    guard total <= declared else { throw ZipError.sizeMismatch(name) }
                    output.append(contentsOf: scratch[0..<produced])
                }
                if rc == Z_STREAM_END {
                    guard total == declared else { throw ZipError.sizeMismatch(name) }
                    return output
                }
                guard (rc == Z_OK || rc == Z_BUF_ERROR), !(produced == 0 && consumed == 0) else { throw ZipError.corrupt }
            }
        }
    }

    private struct Parser {
        let bytes: UnsafeRawBufferPointer
        let limits: RulesLimits
        let entryLimit: (String) -> Int
        var count: Int { bytes.count }

        func parse() throws -> ([Entry], [String: Record]) {
            let end = count - endRecordLength
            guard end >= 0 else { throw ZipError.notAnArchive }
            var abutting = 0, signatures = 0
            for pos in max(0, end - Int(UInt16.max))...end where try u32(pos) == ZipFormat.endSignature {
                signatures += 1
                if try checkedAdd(Int(try u32(pos + 16)), Int(try u32(pos + 12))) == pos { abutting += 1 }
            }
            guard signatures > 0 else { throw ZipError.notAnArchive }
            guard try u32(end) == ZipFormat.endSignature else { throw ZipError.corrupt }
            let disk = try u16(end + 4), dirDisk = try u16(end + 6), countDisk = try u16(end + 8), total = try u16(end + 10)
            let dirSize = try u32(end + 12), dirOffset = try u32(end + 16), commentLen = try u16(end + 20)
            if disk == .max || dirDisk == .max || countDisk == .max || total == .max || dirSize == .max || dirOffset == .max { throw ZipError.zip64 }
            if end >= 20, try u32(end - 20) == ZipFormat.zip64LocSig { throw ZipError.zip64 }
            guard commentLen == 0, disk == 0, dirDisk == 0, countDisk == total else { throw ZipError.corrupt }
            let entryCount = Int(total)
            guard entryCount <= limits.packEntries else { throw ZipError.tooManyEntries }
            let dirStart = Int(dirOffset), dirEnd = try checkedAdd(dirStart, Int(dirSize))
            guard dirEnd == end, abutting == 1, try checkedMul(entryCount, centralRecordLength) <= Int(dirSize) else { throw ZipError.corrupt }

            var entries: [Entry] = [], records: [String: Record] = [:], seen = Set<String>(), ranges: [(Int, Int)] = []
            var expanded = 0, cursor = dirStart
            for _ in 0..<entryCount {
                let rec = try centralRecord(at: cursor, dirStart: dirStart, dirEnd: dirEnd)
                cursor = rec.next
                guard seen.insert(rec.entry.name.lowercased()).inserted else { throw ZipError.duplicateName(rec.entry.name) }
                expanded = try checkedAdd(expanded, rec.entry.size)
                guard expanded <= limits.packExpandedBytes else { throw ZipError.expandedTooLarge }
                entries.append(rec.entry)
                records[rec.entry.name] = rec.record
                ranges.append(rec.range)
            }
            guard cursor == dirEnd else { throw ZipError.corrupt }
            ranges.sort { $0.0 < $1.0 }
            for i in ranges.indices.dropFirst() where ranges[i].0 < ranges[i - 1].1 { throw ZipError.overlap }
            var expected = 0
            for r in ranges {
                guard r.0 == expected else { throw ZipError.corrupt }
                expected = r.1
            }
            guard expected == dirStart else { throw ZipError.corrupt }
            return (entries, records)
        }

        private func centralRecord(at cursor: Int, dirStart: Int, dirEnd: Int) throws -> (entry: Entry, record: Record, range: (Int, Int), next: Int) {
            guard try checkedAdd(cursor, centralRecordLength) <= dirEnd, try u32(cursor) == ZipFormat.centralSignature else { throw ZipError.corrupt }
            let flags = try u16(cursor + 8), method = try u16(cursor + 10), crc = try u32(cursor + 16)
            let compressed = try u32(cursor + 20), uncompressed = try u32(cursor + 24)
            let nameLen = Int(try u16(cursor + 28)), extraLen = Int(try u16(cursor + 30)), commentLen = Int(try u16(cursor + 32))
            let diskStart = try u16(cursor + 34), external = try u32(cursor + 38), localOffset = try u32(cursor + 42)
            let nameStart = cursor + centralRecordLength, extraStart = try checkedAdd(nameStart, nameLen)
            let next = try checkedAdd(try checkedAdd(extraStart, extraLen), commentLen)
            guard next <= dirEnd else { throw ZipError.corrupt }
            if compressed == .max || uncompressed == .max || localOffset == .max || diskStart == .max { throw ZipError.zip64 }
            let nameBytes = try slice(nameStart, nameLen), name = try decodeName(nameBytes, flags: flags)
            if flags & 0x2041 != 0 { throw ZipError.encrypted(name) }
            guard flags & ~UInt16(0x0002 | 0x0004 | 0x0008 | 0x0800) == 0 else { throw ZipError.corrupt }
            guard method == 0 || method == 8 else { throw ZipError.unsupportedMethod(name) }
            try checkExtra(try slice(extraStart, extraLen), name: name)
            let fileType = (external >> 16) & 0o170000
            if (fileType != 0 && fileType != 0o100000) || external & 0x10 != 0 { throw ZipError.symlinkOrSpecial(name) }
            guard commentLen == 0, diskStart == 0 else { throw ZipError.corrupt }
            let compSize = Int(compressed), size = Int(uncompressed)
            guard size <= max(0, entryLimit(name)) else { throw ZipError.entryTooBig(name) }
            if method == 0 { guard compSize == size else { throw ZipError.sizeMismatch(name) } }
            else { guard size <= (try checkedAdd(try checkedMul(compSize, maxDeflateRatio), maxDeflateRatio)) else { throw ZipError.sizeMismatch(name) } }

            let local = Int(localOffset), headerEnd = try checkedAdd(local, localHeaderLength)
            guard headerEnd <= count else { throw ZipError.corrupt }
            guard headerEnd <= dirStart else { throw ZipError.overlap }
            guard try u32(local) == ZipFormat.localSignature else { throw ZipError.corrupt }
            let localFlags = try u16(local + 6), localMethod = try u16(local + 8)
            let localCRC = try u32(local + 14), localComp = try u32(local + 18), localUncomp = try u32(local + 22)
            let localNameLen = Int(try u16(local + 26)), localExtraLen = Int(try u16(local + 28))
            let localNameEnd = try checkedAdd(headerEnd, localNameLen), dataStart = try checkedAdd(localNameEnd, localExtraLen), dataEnd = try checkedAdd(dataStart, compSize)
            guard dataEnd <= dirStart else { throw ZipError.overlap }
            guard localFlags == flags, localMethod == method, localNameLen == nameLen, try slice(headerEnd, localNameLen).elementsEqual(nameBytes) else { throw ZipError.corrupt }
            try checkExtra(try slice(localNameEnd, localExtraLen), name: name)

            var rangeEnd = dataEnd
            if flags & 0x0008 != 0 {
                let fields = (try checkedAdd(dataEnd, 4) <= dirStart && (try u32(dataEnd)) == ZipFormat.descSig) ? dataEnd + 4 : dataEnd
                rangeEnd = try checkedAdd(fields, 12)
                guard rangeEnd <= dirStart else { throw ZipError.overlap }
                guard try u32(fields) == crc, try u32(fields + 4) == compressed, try u32(fields + 8) == uncompressed,
                    (localCRC == 0 && localComp == 0 && localUncomp == 0) || (localCRC == crc && localComp == compressed && localUncomp == uncompressed)
                else { throw ZipError.corrupt }
            } else {
                guard localCRC == crc, localComp == compressed, localUncomp == uncompressed else { throw ZipError.corrupt }
            }
            return (Entry(name: name, compressedSize: compSize, size: size), Record(method: method, crc: crc, dataStart: dataStart, compressedSize: compSize, size: size), (local, rangeEnd), next)
        }

        private func decodeName(_ raw: UnsafeRawBufferPointer.SubSequence, flags: UInt16) throws -> String {
            let lossy = String(decoding: raw, as: UTF8.self)
            guard raw.allSatisfy({ $0 < 0x80 }) || flags & 0x0800 != 0, let name = String(bytes: raw, encoding: .utf8), Array(name.utf8).elementsEqual(raw) else { throw ZipError.unsafeName(lossy) }
            do { try ZipFormat.validateName(name) } catch { throw ZipError.unsafeName(name) }
            for scalar in name.unicodeScalars where isUnsafeScalar(scalar) { throw ZipError.unsafeName(name) }
            return name
        }

        private func checkExtra(_ extra: UnsafeRawBufferPointer.SubSequence, name: String) throws {
            var offset = extra.startIndex
            while offset < extra.endIndex {
                guard try checkedAdd(offset, 4) <= extra.endIndex else { throw ZipError.corrupt }
                let tag = try u16(offset), next = try checkedAdd(offset + 4, Int(try u16(offset + 2)))
                guard next <= extra.endIndex else { throw ZipError.corrupt }
                if tag == 0x0001 { throw ZipError.zip64 }
                if tag == 0x9901 { throw ZipError.encrypted(name) }
                offset = next
            }
        }

        private func slice(_ offset: Int, _ length: Int) throws -> UnsafeRawBufferPointer.SubSequence {
            let end = try checkedAdd(offset, length)
            guard offset >= 0, length >= 0, end <= count else { throw ZipError.corrupt }
            return bytes[offset..<end]
        }
        private func u16(_ offset: Int) throws -> UInt16 {
            let end = try checkedAdd(offset, 2)
            guard offset >= 0, end <= count else { throw ZipError.corrupt }
            return UInt16(bytes[offset]) | UInt16(bytes[end - 1]) << 8
        }
        private func u32(_ offset: Int) throws -> UInt32 {
            let end = try checkedAdd(offset, 4)
            guard offset >= 0, end <= count else { throw ZipError.corrupt }
            return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[end - 1]) << 24
        }
    }
}

private func isUnsafeScalar(_ s: Unicode.Scalar) -> Bool {
    switch s.properties.generalCategory {
    case .format, .lineSeparator, .paragraphSeparator, .control, .surrogate, .unassigned, .privateUse: true
    default: false
    }
}
private func checkedAdd(_ a: Int, _ b: Int) throws -> Int {
    let (s, ovf) = a.addingReportingOverflow(b)
    guard !ovf else { throw ZipError.corrupt }
    return s
}
private func checkedMul(_ a: Int, _ b: Int) throws -> Int {
    let (p, ovf) = a.multipliedReportingOverflow(by: b)
    guard !ovf else { throw ZipError.corrupt }
    return p
}

public enum RulePackError: Error, Equatable, Sendable {
    case exportTooLarge, nothingToExport, notAPack, notThisFormat, newerVersion(Int), undecodableContent
    case tooLarge(limit: Int), tooManyEntries, expandedTooLarge, assetTooLarge(limit: Int)
    case unsafeEntry, unexpectedEntry, duplicateEntry, encrypted, unsupportedCompression, symlink, corrupt
    case invalidRule(index: Int), invalidStructure, directoryMapping, missingAsset, assetMismatch
    case tooManyRules(have: Int, limit: Int), saveFailed, readFailed, cancelled, farxUnsupported

    public init(_ zip: ZipError, limits: RulesLimits = RulesLimits()) {
        switch zip {
        case .entryTooLarge: self = .exportTooLarge
        case .invalidName, .unsafeName: self = .unsafeEntry
        case .notAnArchive: self = .notAPack
        case .tooLarge, .zip64: self = .tooLarge(limit: limits.packFileBytes)
        case .tooManyEntries: self = .tooManyEntries
        case .expandedTooLarge: self = .expandedTooLarge
        case .entryTooBig(let name):
            self = name == "manifest.json" ? .tooLarge(limit: limits.packManifestBytes)
                : name == "rules.json" ? .tooLarge(limit: limits.configBytes)
                : RulePackReader.assetEntryID(name) != nil ? .assetTooLarge(limit: limits.packAssetBytes) : .unexpectedEntry
        case .duplicateName: self = .duplicateEntry
        case .encrypted: self = .encrypted
        case .unsupportedMethod: self = .unsupportedCompression
        case .symlinkOrSpecial: self = .symlink
        case .corrupt, .crcMismatch, .sizeMismatch, .overlap: self = .corrupt
        }
    }
}

public struct RulePackManifest: Codable, Sendable, Equatable {
    public static let format = "proxywoman-rules", currentSchema = 1, currentRulesSchema = 4
    public var format: String
    public var schema: Int
    public var rulesSchema: Int
    public var app: String
    public var appVersion: String
    public var exportedAt: String
    public var groupCount: Int
    public var ruleCount: Int
    public var assetCount: Int

    public init(
        format: String = RulePackManifest.format, schema: Int = RulePackManifest.currentSchema,
        rulesSchema: Int = RulePackManifest.currentRulesSchema, app: String = "ProxyWoman", appVersion: String,
        exportedAt: String, groupCount: Int, ruleCount: Int, assetCount: Int
    ) {
        (self.format, self.schema, self.rulesSchema, self.app, self.appVersion, self.exportedAt, self.groupCount, self.ruleCount, self.assetCount) = (
            format, schema, rulesSchema, app, appVersion, exportedAt, groupCount, ruleCount, assetCount)
    }
}

struct RulePackContent: Codable, Equatable {
    struct AssetRecord: Codable, Equatable {
        var id: UUID
        var displayName: String
        var size: Int64
    }
    var groups: [RuleGroup]
    var rules: [Rule]
    var assets: [AssetRecord]
}

public struct RulePackPreview: Sendable {
    public struct AssetEntry: Sendable, Equatable {
        public var id: UUID
        public var displayName: String
        public var size: Int64
        public var entryName: String
    }
    public var manifest: RulePackManifest
    public var groups: [RuleGroup]
    public var rules: [Rule]
    public var assets: [AssetEntry]
    public var ignoredAssetCount: Int
    private let archive: ZipArchive?
    public var totalAssetBytes: Int64 { assets.reduce(0) { $0 + $1.size } }

    init(manifest: RulePackManifest, groups: [RuleGroup], rules: [Rule], assets: [AssetEntry], ignoredAssetCount: Int, archive: ZipArchive?) {
        (self.manifest, self.groups, self.rules, self.assets, self.ignoredAssetCount, self.archive) = (manifest, groups, rules, assets, ignoredAssetCount, archive)
    }

    public func assetData(_ entry: AssetEntry) throws -> Data {
        guard let archive else { throw RulePackError.missingAsset }
        let data = try mapZipError { try archive.contents(of: entry.entryName) }
        guard Int64(data.count) == entry.size else { throw RulePackError.assetMismatch }
        return data
    }
}

private func mapZipError<T>(limits: RulesLimits = RulesLimits(), _ body: () throws -> T) throws -> T {
    do { return try body() } catch let e as ZipError { throw RulePackError(e, limits: limits) }
}

public enum RulePackReader {
    private static let manifestName = "manifest.json", rulesName = "rules.json", assetPrefix = "assets/"
    private struct VersionProbe: Decodable {
        var format: String
        var schema: Int
        var rulesSchema: Int
    }

    public static func inspect(_ data: Data, limits: RulesLimits) throws -> RulePackPreview {
        let archive = try mapZipError(limits: limits) {
            try ZipArchive.open(data, limits: limits) { $0 == manifestName ? limits.packManifestBytes : $0 == rulesName ? limits.configBytes : assetEntryID($0) != nil ? limits.packAssetBytes : 0 }
        }
        var names = Set<String>()
        for entry in archive.entries {
            guard entry.name == manifestName || entry.name == rulesName || assetEntryID(entry.name) != nil else { throw RulePackError.unexpectedEntry }
            guard names.insert(entry.name).inserted else { throw RulePackError.duplicateEntry }
        }
        guard names.contains(manifestName), names.contains(rulesName) else { throw RulePackError.notThisFormat }

        let manifest = try decodeManifest(try mapZipError(limits: limits) { try archive.contents(of: manifestName) })
        let contentData = try mapZipError(limits: limits) { try archive.contents(of: rulesName) }
        guard let content = try? JSONDecoder().decode(RulePackContent.self, from: contentData) else { throw RulePackError.undecodableContent }
        guard content.rules.count <= limits.ruleCount else { throw RulePackError.tooManyRules(have: content.rules.count, limit: limits.ruleCount) }
        for (i, rule) in content.rules.enumerated() {
            guard (try? rule.validate(limits: limits)) != nil, (rule.note?.utf8.count ?? 0) <= limits.fieldBytes else { throw RulePackError.invalidRule(index: i) }
        }
        guard content.groups.allSatisfy({ $0.name.utf8.count <= limits.fieldBytes }), content.groups.count <= limits.packGroups else { throw RulePackError.invalidStructure }
        var structural = limits
        structural.groupDepth = .max
        guard (try? RuleSnapshot(revision: 0, groups: content.groups, rules: content.rules).validateStructure(limits: structural, enforcingRuleCount: false)) != nil else {
            throw RulePackError.invalidStructure
        }

        var referenced = Set<UUID>()
        for action in content.rules.flatMap(\.actions) {
            if case .returnDirectory = action.kind { throw RulePackError.directoryMapping }
            if case .returnFile(let file) = action.kind { referenced.insert(file.assetID) }
        }
        var records: [UUID: RulePackContent.AssetRecord] = [:]
        for record in content.assets { guard records.updateValue(record, forKey: record.id) == nil else { throw RulePackError.invalidStructure } }
        let entrySizes = Dictionary(uniqueKeysWithValues: archive.entries.map { ($0.name, $0.size) })
        for name in names where assetEntryID(name).map({ records[$0] == nil }) ?? false { throw RulePackError.unexpectedEntry }
        let assets: [RulePackPreview.AssetEntry] = try referenced.sorted(by: { $0.uuidString < $1.uuidString }).map { id in
            let name = assetPrefix + id.uuidString.lowercased()
            guard let record = records[id], let size = entrySizes[name] else { throw RulePackError.missingAsset }
            guard record.size == Int64(size) else { throw RulePackError.assetMismatch }
            guard size <= limits.packAssetBytes else { throw RulePackError.assetTooLarge(limit: limits.packAssetBytes) }
            return .init(id: id, displayName: sanitizedDisplayName(record.displayName, limits: limits), size: record.size, entryName: name)
        }
        return RulePackPreview(manifest: manifest, groups: content.groups, rules: content.rules, assets: assets, ignoredAssetCount: records.keys.filter { !referenced.contains($0) }.count, archive: archive)
    }

    public static func inspect(fileAt url: URL, limits: RulesLimits) throws -> RulePackPreview {
        if url.pathExtension.lowercased() == "farx" { throw RulePackError.farxUnsupported }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
            attrs[.type] as? FileAttributeType == .typeRegular, let size = attrs[.size] as? NSNumber else { throw RulePackError.readFailed }
        guard size.int64Value <= Int64(limits.packFileBytes) else { throw RulePackError.tooLarge(limit: limits.packFileBytes) }
        guard let data = try? Data(contentsOf: url) else { throw RulePackError.readFailed }
        return try inspect(data, limits: limits)
    }

    private static func decodeManifest(_ data: Data) throws -> RulePackManifest {
        guard let probe = try? JSONDecoder().decode(VersionProbe.self, from: data), probe.format == RulePackManifest.format else { throw RulePackError.notThisFormat }
        if probe.schema > RulePackManifest.currentSchema { throw RulePackError.newerVersion(probe.schema) }
        if probe.rulesSchema > RulePackManifest.currentRulesSchema { throw RulePackError.newerVersion(probe.rulesSchema) }
        guard probe.schema >= RulePackManifest.currentSchema, probe.rulesSchema >= RulePackManifest.currentRulesSchema,
            let manifest = try? JSONDecoder().decode(RulePackManifest.self, from: data) else { throw RulePackError.notThisFormat }
        return manifest
    }

    static func assetEntryID(_ name: String) -> UUID? {
        guard name.hasPrefix(assetPrefix), let id = UUID(uuidString: String(name.dropFirst(assetPrefix.count))),
            assetPrefix + id.uuidString.lowercased() == name else { return nil }
        return id
    }

    static func sanitizedDisplayName(_ name: String, limits: RulesLimits) -> String {
        var result = String.UnicodeScalarView(), bytes = 0
        for scalar in name.unicodeScalars where !isUnsafeScalar(scalar) && scalar != "/" && scalar != "\\" {
            let width = String(scalar).utf8.count
            guard bytes + width <= limits.fieldBytes else { break }
            result.append(scalar)
            bytes += width
        }
        return String(result).trimmingCharacters(in: .whitespaces)
    }
}

public struct SkippedRule: Sendable, Equatable {
    public enum Reason: Sendable, Equatable { case directoryMapping, assetUnavailable, assetTooLarge, noteTooLong }
    public var ruleID: UUID
    public var name: String
    public var reason: Reason
    public init(ruleID: UUID, name: String, reason: Reason) { (self.ruleID, self.name, self.reason) = (ruleID, name, reason) }
}

public struct RulePackExport: Sendable {
    public var data: Data
    public var skipped: [SkippedRule]
    public var ruleCount: Int
    public var groupCount: Int
}

public enum RulePackExporter {
    public static func export(groups: [RuleGroup], rules: [Rule], selection: Set<UUID>?, assets: ManagedAssetStore, limits: RulesLimits, appVersion: String, now: Date) async throws -> RulePackExport {
        let (chosenGroups, chosenRules) = choose(groups: groups, rules: rules, selection: selection)
        let exportedGroupIDs = Set(chosenGroups.map(\.id))
        guard chosenGroups.allSatisfy({ $0.name.utf8.count <= limits.fieldBytes }) else { throw RulePackError.exportTooLarge }
        var skipped: [SkippedRule] = [], keptRules: [Rule] = [], records: [UUID: RulePackContent.AssetRecord] = [:], payloads: [UUID: Data] = [:], expanded = 0
        for var rule in chosenRules {
            try Task.checkCancellation()
            if rule.actions.contains(where: { if case .returnDirectory = $0.kind { true } else { false } }) {
                skipped.append(.init(ruleID: rule.id, name: rule.name, reason: .directoryMapping))
                continue
            }
            if (rule.note?.utf8.count ?? 0) > limits.fieldBytes {
                skipped.append(.init(ruleID: rule.id, name: rule.name, reason: .noteTooLong))
                continue
            }
            var failure: SkippedRule.Reason?
            for id in referencedAssets(rule) where payloads[id] == nil {
                switch try await load(id, assets: assets, limits: limits, expanded: expanded) {
                case .ok(let name, let data):
                    (records[id], payloads[id]) = (.init(id: id, displayName: name, size: Int64(data.count)), data)
                    expanded += data.count
                case .fail(let reason): failure = reason
                }
                if failure != nil { break }
            }
            if let failure {
                skipped.append(.init(ruleID: rule.id, name: rule.name, reason: failure))
                continue
            }
            if let gid = rule.groupID, !exportedGroupIDs.contains(gid) { rule.groupID = nil }
            keptRules.append(rule)
        }
        let used = Set(keptRules.flatMap(referencedAssets))
        for id in payloads.keys where !used.contains(id) {
            expanded -= payloads[id]?.count ?? 0
            (payloads[id], records[id]) = (nil, nil)
        }
        guard !chosenGroups.isEmpty || !keptRules.isEmpty else { throw RulePackError.nothingToExport }
        let sortedIDs = used.sorted { "assets/" + $0.uuidString.lowercased() < "assets/" + $1.uuidString.lowercased() }
        guard 2 + sortedIDs.count <= limits.packEntries else { throw RulePackError.exportTooLarge }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let formatter = ISO8601DateFormatter()
        (formatter.formatOptions, formatter.timeZone) = ([.withInternetDateTime], TimeZone(identifier: "UTC") ?? .gmt)
        let manifestData = try encoder.encode(RulePackManifest(rulesSchema: RuleStorage.currentSchema, appVersion: appVersion, exportedAt: formatter.string(from: now), groupCount: chosenGroups.count, ruleCount: keptRules.count, assetCount: sortedIDs.count))
        let contentData = try encoder.encode(RulePackContent(groups: chosenGroups, rules: keptRules, assets: sortedIDs.compactMap { records[$0] }))
        expanded += manifestData.count + contentData.count
        guard expanded <= limits.packExpandedBytes else { throw RulePackError.exportTooLarge }
        let entries = [ZipEntryInput(name: "manifest.json", data: manifestData), ZipEntryInput(name: "rules.json", data: contentData)]
            + sortedIDs.compactMap { id in payloads[id].map { ZipEntryInput(name: "assets/" + id.uuidString.lowercased(), data: $0) } }
        let data = try mapZipError(limits: limits) { try ZipWriter.write(entries) }
        guard data.count <= limits.packFileBytes else { throw RulePackError.exportTooLarge }
        return RulePackExport(data: data, skipped: skipped, ruleCount: keptRules.count, groupCount: chosenGroups.count)
    }

    private static func choose(groups: [RuleGroup], rules: [Rule], selection: Set<UUID>?) -> ([RuleGroup], [Rule]) {
        func detach(_ known: Set<UUID>) -> (RuleGroup) -> RuleGroup {
            { g in
                var c = g
                if let p = c.parentID, !known.contains(p) { c.parentID = nil }
                return c
            }
        }
        guard let selection else { return (groups.map(detach(Set(groups.map(\.id)))), rules) }
        var children: [UUID: [UUID]] = [:], included = Set<UUID>(), stack = groups.map(\.id).filter(selection.contains)
        for g in groups { if let p = g.parentID { children[p, default: []].append(g.id) } }
        while let id = stack.popLast() { if included.insert(id).inserted { stack.append(contentsOf: children[id] ?? []) } }
        return (groups.filter { included.contains($0.id) }.map(detach(included)), rules.filter { selection.contains($0.id) || ($0.groupID.map(included.contains) ?? false) })
    }

    private enum Loaded { case ok(String, Data), fail(SkippedRule.Reason) }
    private static func load(_ id: UUID, assets: ManagedAssetStore, limits: RulesLimits, expanded: Int) async throws -> Loaded {
        guard let asset = await assets.asset(id) else { return .fail(.assetUnavailable) }
        guard asset.size >= 0, asset.size <= Int64(limits.packAssetBytes) else { return .fail(.assetTooLarge) }
        guard expanded + Int(asset.size) <= limits.packExpandedBytes else { throw RulePackError.exportTooLarge }
        let lease: OwnedFileLease
        do { lease = try await assets.lease(id) } catch { return .fail(.assetUnavailable) }
        defer { lease.cancel() }
        guard lease.size == asset.size else { return .fail(.assetUnavailable) }
        var data = Data()
        data.reserveCapacity(Int(asset.size))
        do {
            while Int64(data.count) < asset.size {
                try Task.checkCancellation()
                let chunk = try await lease.read(offset: Int64(data.count), maxBytes: limits.ioChunkBytes)
                guard !chunk.isEmpty else { return .fail(.assetUnavailable) }
                data.append(chunk)
            }
        } catch is CancellationError { throw CancellationError() }
        catch { return .fail(.assetUnavailable) }
        return Int64(data.count) == asset.size ? .ok(asset.displayName, data) : .fail(.assetUnavailable)
    }

    private static func referencedAssets(_ rule: Rule) -> [UUID] {
        var ids: [UUID] = []
        for a in rule.actions { if case .returnFile(let f) = a.kind, !ids.contains(f.assetID) { ids.append(f.assetID) } }
        return ids
    }
}

public struct RulePackImportPlan: Sendable, Equatable {
    public struct PlannedAsset: Sendable, Equatable {
        public var newID: UUID
        public var oldID: UUID
        public var displayName: String
        public var size: Int64
        public var entryName: String
    }
    public var wrapper: RuleGroup
    public var groups: [RuleGroup]
    public var rules: [Rule]
    public var assets: [PlannedAsset]
    public var importedRuleCount: Int
    public var importedGroupCount: Int
    public var liftedGroupCount: Int
    public var breakpointRuleCount: Int
    public var ignoredAssetCount: Int
}

public enum RulePackTransform {
    public static func plan(_ preview: RulePackPreview, into existing: RuleSnapshot, wrapperName: String, limits: RulesLimits, breakpointsLive: Bool) throws -> RulePackImportPlan {
        try plan(preview, into: existing, wrapperName: wrapperName, limits: limits, breakpointsLive: breakpointsLive, idGenerator: UUID.init)
    }

    static func plan(_ preview: RulePackPreview, into existing: RuleSnapshot, wrapperName: String, limits: RulesLimits, breakpointsLive: Bool, idGenerator: () -> UUID) throws -> RulePackImportPlan {
        let have = existing.rules.count + preview.rules.count
        if have > max(limits.ruleCount, existing.rules.count) { throw RulePackError.tooManyRules(have: have, limit: limits.ruleCount) }
        var taken = Set(existing.groups.map(\.id)).union(existing.rules.map(\.id))
        func freshID() -> UUID {
            while true {
                let id = idGenerator()
                if taken.insert(id).inserted { return id }
            }
        }
        let wrapperID = freshID(), groupMap = Dictionary(uniqueKeysWithValues: preview.groups.map { ($0.id, freshID()) }), ruleIDs = preview.rules.map { _ in freshID() }
        var assetMap: [UUID: UUID] = [:]
        let assets: [RulePackImportPlan.PlannedAsset] = preview.assets.map { e in
            let newID = freshID()
            assetMap[e.id] = newID
            return .init(newID: newID, oldID: e.id, displayName: e.displayName, size: e.size, entryName: e.entryName)
        }
        let maxPackDepth = limits.groupDepth - 1
        if maxPackDepth < 1, !preview.groups.isEmpty { throw RulePackError.invalidStructure }
        let oldByID = Dictionary(preview.groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var effectiveParent: [UUID: UUID?] = [:], effectiveDepth: [UUID: Int] = [:], lifted = 0
        func resolve(_ id: UUID, _ trail: Set<UUID>) throws {
            if effectiveDepth[id] != nil { return }
            guard let group = oldByID[id], !trail.contains(id) else { throw RulePackError.invalidStructure }
            var parent = group.parentID
            if let p = parent { try resolve(p, trail.union([id])) }
            let original = parent
            while let p = parent, effectiveDepth[p]! >= maxPackDepth { parent = effectiveParent[p]! }
            if parent != original { lifted += 1 }
            (effectiveParent[id], effectiveDepth[id]) = (parent, (parent.map { effectiveDepth[$0]! } ?? 0) + 1)
        }
        for g in preview.groups { try resolve(g.id, []) }

        var children: [UUID?: [(order: Int, isGroup: Bool, index: Int)]] = [:]
        for (i, g) in preview.groups.enumerated() { children[effectiveParent[g.id]!, default: []].append((g.order, true, i)) }
        for (i, r) in preview.rules.enumerated() {
            if let g = r.groupID, oldByID[g] == nil { throw RulePackError.invalidStructure }
            children[r.groupID, default: []].append((r.order, false, i))
        }
        var newOrder: [Bool: [Int: Int]] = [true: [:], false: [:]]
        for list in children.values {
            let sorted = list.sorted { $0.order != $1.order ? $0.order < $1.order : ($0.index != $1.index ? $0.index < $1.index : (!$0.isGroup && $1.isGroup)) }
            for (pos, child) in sorted.enumerated() { newOrder[child.isGroup]![child.index] = pos }
        }

        let importedGroups = preview.groups.enumerated().map { i, g -> RuleGroup in
            var c = g
            (c.id, c.parentID, c.order) = (groupMap[g.id]!, effectiveParent[g.id]!.map { groupMap[$0]! } ?? wrapperID, newOrder[true]![i]!)
            return c
        }
        var breakpointRules = 0
        let importedRules = try preview.rules.enumerated().map { i, r -> Rule in
            var c = r
            (c.id, c.groupID, c.order) = (ruleIDs[i], r.groupID.map { groupMap[$0]! } ?? wrapperID, newOrder[false]![i]!)
            for (idx, a) in c.actions.enumerated() {
                if case .returnFile(var file) = a.kind {
                    guard let mapped = assetMap[file.assetID] else { throw RulePackError.missingAsset }
                    file.assetID = mapped
                    c.actions[idx].kind = .returnFile(file)
                }
            }
            if !breakpointsLive, c.enabled, c.actions.contains(where: { if case .breakpoint = $0.kind { true } else { false } }) {
                (c.enabled, breakpointRules) = (false, breakpointRules + 1)
            }
            return c
        }
        let wrapper = RuleGroup(id: wrapperID, name: wrapperName, enabled: false, parentID: nil, order: 0)
        let groups = existing.groups.map { g in
            var c = g
            if c.parentID == nil { c.order += 1 }
            return c
        } + [wrapper] + importedGroups
        let rules = existing.rules.map { r in
            var c = r
            if c.groupID == nil { c.order += 1 }
            return c
        } + importedRules
        guard (try? RuleSnapshot(revision: existing.revision, groups: groups, rules: rules).validateStructure(limits: limits, enforcingRuleCount: false)) != nil else {
            throw RulePackError.invalidStructure
        }
        return RulePackImportPlan(
            wrapper: wrapper, groups: groups, rules: rules, assets: assets,
            importedRuleCount: preview.rules.count, importedGroupCount: preview.groups.count,
            liftedGroupCount: lifted, breakpointRuleCount: breakpointRules, ignoredAssetCount: preview.ignoredAssetCount)
    }
}
