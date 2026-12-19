import Foundation

enum BencodeError: LocalizedError {
    case unexpectedEOF
    case invalidToken(Int)
    case invalidInteger
    case invalidByteStringLength
    case expectedDictionaryKey

    var errorDescription: String? {
        switch self {
        case .unexpectedEOF: return "Unexpected end of bencoded data."
        case .invalidToken(let pos): return "Invalid bencode token at offset \(pos)."
        case .invalidInteger: return "Invalid bencode integer."
        case .invalidByteStringLength: return "Invalid bencode byte string length."
        case .expectedDictionaryKey: return "Expected string key in bencode dictionary."
        }
    }
}

indirect enum BencodeValue: Equatable {
    case integer(Int64)
    case bytes(Data)
    case list([BencodeValue])
    case dictionary([String: BencodeValue])

    var intValue: Int64? {
        if case .integer(let v) = self { return v }
        return nil
    }

    var dataValue: Data? {
        if case .bytes(let d) = self { return d }
        return nil
    }

    var stringValue: String? {
        guard case .bytes(let d) = self else { return nil }
        return String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1)
    }

    var listValue: [BencodeValue]? {
        if case .list(let l) = self { return l }
        return nil
    }

    var dictValue: [String: BencodeValue]? {
        if case .dictionary(let d) = self { return d }
        return nil
    }

    subscript(key: String) -> BencodeValue? {
        dictValue?[key]
    }
}

struct BencodeDecoded {
    let value: BencodeValue
    let nextOffset: Int
    /// Exact raw byte slice of the top-level `"info"` dictionary value, if present.
    let rawInfoBytes: Data?
}

enum Bencode {
    static func decode(_ data: Data) throws -> BencodeDecoded {
        var cursor = 0
        var rawInfo: Data?
        let val = try parseValue(data, cursor: &cursor, captureInfoSlice: true, rawInfo: &rawInfo)
        return BencodeDecoded(value: val, nextOffset: cursor, rawInfoBytes: rawInfo)
    }

    static func encode(_ value: BencodeValue) -> Data {
        var out = Data()
        write(value, into: &out)
        return out
    }

    private static func write(_ value: BencodeValue, into out: inout Data) {
        switch value {
        case .integer(let v):
            out.append(contentsOf: "i\(v)e".utf8)
        case .bytes(let d):
            out.append(contentsOf: "\(d.count):".utf8)
            out.append(d)
        case .list(let items):
            out.append(UInt8(ascii: "l"))
            for item in items {
                write(item, into: &out)
            }
            out.append(UInt8(ascii: "e"))
        case .dictionary(let dict):
            out.append(UInt8(ascii: "d"))
            for key in dict.keys.sorted() {
                let keyData = Data(key.utf8)
                out.append(contentsOf: "\(keyData.count):".utf8)
                out.append(keyData)
                if let v = dict[key] {
                    write(v, into: &out)
                }
            }
            out.append(UInt8(ascii: "e"))
        }
    }

    private static func parseValue(
        _ data: Data,
        cursor: inout Int,
        captureInfoSlice: Bool,
        rawInfo: inout Data?
    ) throws -> BencodeValue {
        guard cursor < data.count else { throw BencodeError.unexpectedEOF }
        let byte = data[data.startIndex + cursor]

        switch byte {
        case UInt8(ascii: "i"):
            cursor += 1
            let start = cursor
            while cursor < data.count && data[data.startIndex + cursor] != UInt8(ascii: "e") {
                cursor += 1
            }
            guard cursor < data.count else { throw BencodeError.unexpectedEOF }
            let slice = data.subdata(in: (data.startIndex + start)..<(data.startIndex + cursor))
            cursor += 1 // skip 'e'
            guard let str = String(data: slice, encoding: .ascii), let intVal = Int64(str) else {
                throw BencodeError.invalidInteger
            }
            return .integer(intVal)

        case UInt8(ascii: "l"):
            cursor += 1
            var items: [BencodeValue] = []
            while cursor < data.count && data[data.startIndex + cursor] != UInt8(ascii: "e") {
                items.append(try parseValue(data, cursor: &cursor, captureInfoSlice: false, rawInfo: &rawInfo))
            }
            guard cursor < data.count else { throw BencodeError.unexpectedEOF }
            cursor += 1 // skip 'e'
            return .list(items)

        case UInt8(ascii: "d"):
            cursor += 1
            var dict: [String: BencodeValue] = [:]
            while cursor < data.count && data[data.startIndex + cursor] != UInt8(ascii: "e") {
                let keyVal = try parseValue(data, cursor: &cursor, captureInfoSlice: false, rawInfo: &rawInfo)
                guard let key = keyVal.stringValue else { throw BencodeError.expectedDictionaryKey }
                let valStart = cursor
                let val = try parseValue(data, cursor: &cursor, captureInfoSlice: false, rawInfo: &rawInfo)
                if captureInfoSlice && key == "info" {
                    rawInfo = data.subdata(in: (data.startIndex + valStart)..<(data.startIndex + cursor))
                }
                dict[key] = val
            }
            guard cursor < data.count else { throw BencodeError.unexpectedEOF }
            cursor += 1 // skip 'e'
            return .dictionary(dict)

        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            let lenStart = cursor
            while cursor < data.count && data[data.startIndex + cursor] != UInt8(ascii: ":") {
                cursor += 1
            }
            guard cursor < data.count else { throw BencodeError.unexpectedEOF }
            let lenSlice = data.subdata(in: (data.startIndex + lenStart)..<(data.startIndex + cursor))
            cursor += 1 // skip ':'
            guard let lenStr = String(data: lenSlice, encoding: .ascii),
                  let length = Int(lenStr),
                  length >= 0,
                  cursor + length <= data.count else {
                throw BencodeError.invalidByteStringLength
            }
            let payload = data.subdata(in: (data.startIndex + cursor)..<(data.startIndex + cursor + length))
            cursor += length
            return .bytes(payload)

        default:
            throw BencodeError.invalidToken(cursor)
        }
    }
}
