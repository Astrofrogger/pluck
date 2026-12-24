import CryptoKit
import Foundation

/// ASC MHL (version 2.0): an `ascmhl` folder in each copy with one hash list per generation and a chain file that
/// lists them with each one's C4 ID. A copy that already has a chain (a shuttle drive's folder) gets the next generation.
/// shortcut: written from the spec's examples, not checked with the ascmhl tool yet; run `ascmhl verify` on a real copy.
enum AscMHL {
    struct Entry {
        var path: String
        var size: Int64
        var modified: Date
        var hash: String
        var hashed: Date
        /// Checked against a hash it came with (a shuttle's MHL): "verified", else "original".
        var verified: Bool
    }

    /// Two offloads into one folder at once: the chain is read and written again one at a time.
    private static let writing = NSLock()

    static func write(into folder: String, entries: [Entry], tool: String, version: String, process: String = "transfer") throws {
        writing.lock()
        defer { writing.unlock() }
        let base = URL(fileURLWithPath: folder)
        let directory = base.appendingPathComponent("ascmhl", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let chainURL = directory.appendingPathComponent("ascmhl_chain.xml")
        var chain = (try? String(contentsOf: chainURL, encoding: .utf8)).map(generations) ?? []
        let number = (chain.map(\.number).max() ?? 0) + 1
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.timeZone = TimeZone(identifier: "UTC")
        stamp.dateFormat = "yyyy-MM-dd_HHmmss"
        let name = String(format: "%04d", number) + "_" + safe(base.lastPathComponent) + "_" + stamp.string(from: .now) + "Z.mhl"
        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hashlist version="2.0" xmlns="urn:ASC:MHL:v2.0">
          <creatorinfo>
            <creationdate>\(iso.string(from: .now))</creationdate>
            <hostname>\(escaped(ProcessInfo.processInfo.hostName))</hostname>
            <tool version="\(escaped(version))">\(escaped(tool))</tool>
          </creatorinfo>
          <processinfo>
            <process>\(process)</process>
            <ignore>
              <pattern>.DS_Store</pattern>
              <pattern>ascmhl</pattern>
              <pattern>ascmhl/</pattern>
            </ignore>
          </processinfo>
          <hashes>

        """
        for entry in entries {
            xml += """
                <hash>
                  <path size="\(entry.size)" lastmodificationdate="\(iso.string(from: entry.modified))">\(escaped(entry.path))</path>
                  <xxh64 action="\(entry.verified ? "verified" : "original")" hashdate="\(iso.string(from: entry.hashed))">\(entry.hash)</xxh64>
                </hash>

            """
        }
        xml += "  </hashes>\n</hashlist>\n"
        let data = Data(xml.utf8)
        try data.write(to: directory.appendingPathComponent(name), options: .atomic)
        chain.append((number, name, c4(data)))
        var out = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<ascmhldirectory xmlns=\"urn:ASC:MHL:DIRECTORY:v2.0\">\n"
        for link in chain.sorted(by: { $0.number < $1.number }) {
            out += "  <hashlist sequencenr=\"\(link.number)\">\n    <path>\(escaped(link.path))</path>\n    <c4>\(link.c4)</c4>\n  </hashlist>\n"
        }
        out += "</ascmhldirectory>\n"
        try out.write(to: chainURL, atomically: true, encoding: .utf8)
    }

    /// The generations a chain file lists (sequence number, file, C4 ID).
    static func generations(_ xml: String) -> [(number: Int, path: String, c4: String)] {
        let pattern = #"<hashlist[^>]*sequencenr="(\d+)"[^>]*>\s*<path>([^<]*)</path>\s*<c4>([^<]*)</c4>"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let text = xml as NSString
        return regex.matches(in: xml, range: NSRange(location: 0, length: text.length)).compactMap { match in
            guard let number = Int(text.substring(with: match.range(at: 1))) else { return nil }
            return (number, text.substring(with: match.range(at: 2)), text.substring(with: match.range(at: 3)))
        }
    }

    /// A C4 ID: "c4" and the SHA-512 in base 58, padded to 88 characters with "1".
    static func c4(_ data: Data) -> String { c4(digest: Array(SHA512.hash(data: data))) }

    static func c4(digest: [UInt8]) -> String {
        let alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz")
        var number = digest, digits: [Character] = []
        while number.contains(where: { $0 != 0 }) {
            var remainder = 0
            for i in number.indices {
                let value = remainder * 256 + Int(number[i])
                number[i] = UInt8(value / 58)
                remainder = value % 58
            }
            digits.append(alphabet[remainder])
        }
        let body = String(digits.reversed())
        return "c4" + String(repeating: "1", count: max(88 - body.count, 0)) + body
    }

    private static func safe(_ name: String) -> String {
        name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    }

    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}
