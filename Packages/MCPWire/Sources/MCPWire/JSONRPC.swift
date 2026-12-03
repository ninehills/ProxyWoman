import Foundation

public enum JSONValue: Sendable, Equatable, Hashable, Codable,
  ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
  case null, bool(Bool), int(Int), double(Double), string(String), array([Self]), object([String: Self])
  public static let maxDepth = 64
  public enum ParseError: Error, Sendable, Equatable { case tooDeep }
}
public extension JSONValue {
  init(nilLiteral: ()) { self = .null }
  init(booleanLiteral v: Bool) { self = .bool(v) }
  init(integerLiteral v: Int) { self = .int(v) }
  init(floatLiteral v: Double) { self = .double(v) }
  init(stringLiteral v: String) { self = .string(v) }
  init(arrayLiteral e: Self...) { self = .array(e) }
  init(dictionaryLiteral e: (String, Self)...) { self = .object(.init(uniqueKeysWithValues: e)) }
  subscript(k: String) -> Self? { if case .object(let m) = self { m[k] } else { nil } }
  var stringValue: String? { if case .string(let v) = self { v } else { nil } }
  var intValue: Int? { if case .int(let v) = self { v } else { nil } }
  var boolValue: Bool? { if case .bool(let v) = self { v } else { nil } }
  var arrayValue: [Self]? { if case .array(let v) = self { v } else { nil } }
  var objectValue: [String: Self]? { if case .object(let v) = self { v } else { nil } }
  init(from d: any Decoder) throws {
    let c = try d.singleValueContainer()
    if c.decodeNil() { self = .null }
    else if let v = try? c.decode(Bool.self) { self = .bool(v) }
    else if let v = try? c.decode(Int.self) { self = .int(v) }
    else if let v = try? c.decode(Double.self) { self = .double(v) }
    else if let v = try? c.decode(String.self) { self = .string(v) }
    else if let v = try? c.decode([Self].self) { self = .array(v) }
    else if let v = try? c.decode([String: Self].self) { self = .object(v) }
    else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "JSON") }
  }
  func encode(to e: any Encoder) throws {
    var c = e.singleValueContainer()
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
  func encoded() throws -> Data {
    let e = JSONEncoder()
    e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try e.encode(self)
  }
  static func parse(_ data: Data) throws -> Self {
    var d = 0, deep = 0, str = false, esc = false
    for b in data {
      if str { (esc, str) = esc ? (false, true) : (b == 0x5C, b != 0x22) }
      else if b == 0x22 { str = true }
      else if b == 0x5B || b == 0x7B { (d, deep) = (d + 1, max(deep, d + 1)) }
      else if b == 0x5D || b == 0x7D { d = max(0, d - 1) }
    }
    guard deep <= maxDepth else { throw ParseError.tooDeep }
    return try JSONDecoder().decode(Self.self, from: data)
  }
}

public enum JSONRPCID: Sendable, Hashable, Codable {
  case int(Int), string(String)
  public init(from d: any Decoder) throws {
    let c = try d.singleValueContainer()
    if let v = try? c.decode(Int.self) { self = .int(v) }
    else if let v = try? c.decode(String.self) { self = .string(v) }
    else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "id") }
  }
  public func encode(to e: any Encoder) throws {
    var c = e.singleValueContainer()
    switch self { case .int(let v): try c.encode(v) case .string(let v): try c.encode(v) }
  }
  var jv: JSONValue { switch self { case .int(let v): .int(v) case .string(let v): .string(v) } }
  static func from(_ v: JSONValue?) -> Self? { switch v { case .int(let n): .int(n) case .string(let s): .string(s) default: nil } }
}

public struct JSONRPCError: Error, Sendable, Equatable {
  public var code: Int, message: String, data: JSONValue?
  public init(code: Int, message: String, data: JSONValue? = nil) { (self.code, self.message, self.data) = (code, message, data) }
}
public extension JSONRPCError {
  static func parseError(_ m: String = "Parse error") -> Self { .init(code: -32700, message: m) }
  static func invalidRequest(_ m: String = "Invalid Request") -> Self { .init(code: -32600, message: m) }
  static func methodNotFound(_ m: String) -> Self { .init(code: -32601, message: m) }
  static func invalidParams(_ m: String) -> Self { .init(code: -32602, message: m) }
  static func internalError(_ m: String) -> Self { .init(code: -32603, message: m) }
  static func appUnavailable(_ m: String) -> Self { .init(code: -32000, message: m) }
}

public enum JSONRPCInbound: Sendable, Equatable {
  case request(id: JSONRPCID, method: String, params: JSONValue?), notification(method: String, params: JSONValue?), invalid(id: JSONRPCID?, JSONRPCError)
  public static let maxMessageBytes = 1 << 20
  public static func parse(line: Data) -> Self {
    func inv(_ e: JSONRPCError = .invalidRequest(), _ id: JSONRPCID? = nil) -> Self { .invalid(id: id, e) }
    guard line.count <= maxMessageBytes else { return inv() }
    let v: JSONValue
    do { v = try JSONValue.parse(line) }
    catch JSONValue.ParseError.tooDeep { return inv() }
    catch { return inv(.parseError()) }
    guard case .object(let m) = v else { return inv() }
    let id = m["id"].flatMap(JSONRPCID.from)
    if m["id"] != nil && id == nil { return inv() }
    guard m["jsonrpc"]?.stringValue == "2.0", let meth = m["method"]?.stringValue else { return inv(.invalidRequest(), id) }
    let p = m["params"]
    guard p == nil || p?.objectValue != nil || p?.arrayValue != nil else { return inv(.invalidRequest(), id) }
    return id.map { .request(id: $0, method: meth, params: p) } ?? .notification(method: meth, params: p)
  }
}

private func rpc(_ id: JSONValue, _ k: String, _ v: JSONValue) -> Data? { try? JSONValue.object(["jsonrpc": "2.0", "id": id, k: v]).encoded() }
public enum JSONRPCOutbound {
  public static func result(id: JSONRPCID, _ r: JSONValue) -> Data { rpc(id.jv, "result", r) ?? error(id: id, .internalError("Encode")) }
  public static func error(id: JSONRPCID?, _ e: JSONRPCError) -> Data {
    let b: [String: JSONValue] = ["code": .int(e.code), "message": .string(e.message), "data": e.data].compactMapValues { $0 }, i = id?.jv ?? .null
    return rpc(i, "error", .object(b)) ?? rpc(i, "error", ["code": -32603, "message": "Encode"]) ?? Data(#"{"error":{"code":-32603,"message":"Encode"},"id":null,"jsonrpc":"2.0"}"#.utf8)
  }
}
