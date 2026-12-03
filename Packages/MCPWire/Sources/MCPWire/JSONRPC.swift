import Foundation

public enum JSONValue: Sendable, Equatable, Hashable, Codable,
    ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
    case null, bool(Bool), int(Int), double(Double), string(String), array([JSONValue]), object([String: JSONValue])
    public static let maxDepth = 64
    public enum ParseError: Error, Sendable, Equatable { case tooDeep }

    public init(nilLiteral: ()) { self = .null }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) { self = .object(Dictionary(uniqueKeysWithValues: elements)) }

    public subscript(key: String) -> JSONValue? { if case .object(let m) = self { m[key] } else { nil } }
    public var stringValue: String? { if case .string(let v) = self { v } else { nil } }
    public var intValue: Int? { if case .int(let v) = self { v } else { nil } }
    public var boolValue: Bool? { if case .bool(let v) = self { v } else { nil } }
    public var arrayValue: [JSONValue]? { if case .array(let v) = self { v } else { nil } }
    public var objectValue: [String: JSONValue]? { if case .object(let v) = self { v } else { nil } }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int.self) { self = .int(v) }
        else if let v = try? c.decode(Double.self) { self = .double(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else if let v = try? c.decode([String: JSONValue].self) { self = .object(v) }
        else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported JSON value") }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    public func encoded() throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try enc.encode(self)
    }

    public static func parse(_ data: Data) throws -> JSONValue {
        guard nestingDepth(of: data) <= maxDepth else { throw ParseError.tooDeep }
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    static func nestingDepth(of data: Data) -> Int {
        var depth = 0, deepest = 0, inStr = false, esc = false
        for b in data {
            if inStr {
                if esc { esc = false } else if b == 0x5C { esc = true } else if b == 0x22 { inStr = false }
            } else if b == 0x22 { inStr = true }
            else if b == 0x5B || b == 0x7B { (depth, deepest) = (depth + 1, max(deepest, depth + 1)) }
            else if b == 0x5D || b == 0x7D { depth = max(0, depth - 1) }
        }
        return deepest
    }
}

public enum JSONRPCID: Sendable, Hashable, Codable {
    case int(Int), string(String)
    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let v = try? c.decode(Int.self) { self = .int(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "Invalid JSON-RPC id") }
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self { case .int(let v): try c.encode(v) case .string(let v): try c.encode(v) }
    }
    var jsonValue: JSONValue { switch self { case .int(let v): .int(v) case .string(let v): .string(v) } }
}

public struct JSONRPCError: Error, Sendable, Equatable {
    public var code: Int, message: String, data: JSONValue?
    public init(code: Int, message: String, data: JSONValue? = nil) { (self.code, self.message, self.data) = (code, message, data) }
    public static func parseError(_ m: String = "Parse error") -> Self { Self(code: -32700, message: m) }
    public static func invalidRequest(_ m: String = "Invalid Request") -> Self { Self(code: -32600, message: m) }
    public static func methodNotFound(_ m: String) -> Self { Self(code: -32601, message: m) }
    public static func invalidParams(_ m: String) -> Self { Self(code: -32602, message: m) }
    public static func internalError(_ m: String) -> Self { Self(code: -32603, message: m) }
    public static func appUnavailable(_ m: String) -> Self { Self(code: -32000, message: m) }
}

public enum JSONRPCInbound: Sendable, Equatable {
    case request(id: JSONRPCID, method: String, params: JSONValue?)
    case notification(method: String, params: JSONValue?)
    case invalid(id: JSONRPCID?, JSONRPCError)
    public static let maxMessageBytes = 1 << 20

    public static func parse(line: Data) -> JSONRPCInbound {
        guard line.count <= maxMessageBytes else { return .invalid(id: nil, .invalidRequest()) }
        let value: JSONValue
        do { value = try JSONValue.parse(line) }
        catch JSONValue.ParseError.tooDeep { return .invalid(id: nil, .invalidRequest()) }
        catch { return .invalid(id: nil, .parseError()) }
        guard case .object(let m) = value else { return .invalid(id: nil, .invalidRequest()) }
        var id: JSONRPCID?
        if let raw = m["id"] {
            switch raw {
            case .int(let v): id = .int(v)
            case .string(let v): id = .string(v)
            default: return .invalid(id: nil, .invalidRequest())
            }
        }
        guard m["jsonrpc"]?.stringValue == "2.0", let method = m["method"]?.stringValue else { return .invalid(id: id, .invalidRequest()) }
        let params = m["params"]
        if let params, params.objectValue == nil && params.arrayValue == nil { return .invalid(id: id, .invalidRequest()) }
        return id.map { .request(id: $0, method: method, params: params) } ?? .notification(method: method, params: params)
    }
}

public enum JSONRPCOutbound {
    public static func result(id: JSONRPCID, _ result: JSONValue) -> Data {
        (try? JSONValue.object(["jsonrpc": "2.0", "id": id.jsonValue, "result": result]).encoded()) ?? error(id: id, .internalError("Result could not be encoded"))
    }
    public static func error(id: JSONRPCID?, _ error: JSONRPCError) -> Data {
        var body: [String: JSONValue] = ["code": .int(error.code), "message": .string(error.message)]
        if let data = error.data { body["data"] = data }
        let idVal = id?.jsonValue ?? .null
        if let data = try? JSONValue.object(["jsonrpc": "2.0", "id": idVal, "error": .object(body)]).encoded() { return data }
        let fb: JSONValue = ["jsonrpc": "2.0", "id": idVal, "error": ["code": -32603, "message": "Error could not be encoded"]]
        return (try? fb.encoded()) ?? Data(#"{"error":{"code":-32603,"message":"Error could not be encoded"},"id":null,"jsonrpc":"2.0"}"#.utf8)
    }
}
