import Foundation
import ImageIO

/// Ratings, labels and flags shared with other photo apps through XMP: read from a sidecar
/// (`IMG_0001.xmp` or `IMG_0001.CR3.xmp`) or the file itself, and, when asked, written to
/// `IMG_0001.xmp`. Writing merges: whatever other apps keep there (Lightroom's edits too) stays.
/// Pluck's own edit goes along in its own namespace, so it survives losing Pluck's catalogue.
/// Through macOS's own XMP support (ImageIO): no third-party code.
enum PhotoXMP {
    static let namespace = "https://ns.pluck.local/photo/1.0/" as CFString
    static let prefix = "pluck" as CFString

    /// What another app (or Pluck, earlier) wrote about a photo.
    struct Found {
        var rating: Int?
        var label: String?
        var rejected = false
        /// Pluck's own edit, when it wrote one.
        var record: PhotoRecord?
        /// Lightroom's edit in a sidecar (its `crs:` settings), if any.
        var lightroom: [String: String]?
    }

    /// The sidecars a photo may have, the one Pluck writes first. A JPEG beside its RAW has only `IMG_0001.JPG.xmp`:
    /// `IMG_0001.xmp` is the RAW's (Lightroom's too), so rejecting the JPEG never rejects the RAW.
    static func sidecars(for path: String) -> [URL] {
        let url = URL(fileURLWithPath: path), full = url.appendingPathExtension("xmp")
        return hasRawBeside(url) ? [full] : [url.deletingPathExtension().appendingPathExtension("xmp"), full]
    }

    private static let rawLock = NSLock()
    /// The names (no extension, lowercase) of the RAWs in folders looked at a moment ago: a folder's list once, not once a photo.
    nonisolated(unsafe) private static var rawStems: [String: (at: Date, stems: Set<String>)] = [:]

    private static func hasRawBeside(_ url: URL) -> Bool {
        guard !PhotoRender.isRaw(url.path) else { return false }
        let folder = url.deletingLastPathComponent().path, stem = url.deletingPathExtension().lastPathComponent.lowercased()
        rawLock.lock()
        if let known = rawStems[folder], Date.now.timeIntervalSince(known.at) < 5 { rawLock.unlock(); return known.stems.contains(stem) }
        rawLock.unlock()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        let stems = Set(names.filter { PhotoRender.isRaw($0) }.map { ($0 as NSString).deletingPathExtension.lowercased() })
        rawLock.lock()
        if rawStems.count > 50 { rawStems = [:] }
        rawStems[folder] = (.now, stems)
        rawLock.unlock()
        return stems.contains(stem)
    }

    /// What the sidecar (or else the photo itself) says; nil when nothing.
    static func read(_ path: String) -> Found? {
        for sidecar in sidecars(for: path) {
            guard let data = try? Data(contentsOf: sidecar) else { continue }
            let crs = LightroomPresets.settings(fromXMP: data).filter { $0.key != "Version" && $0.key != "ProcessVersion" }
            var found = CGImageMetadataCreateFromXMPData(data as CFData).flatMap { found(in: $0) }
            if !crs.isEmpty {
                if found == nil { found = Found() }
                found?.lightroom = crs
            }
            if let found { return found }
        }
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil) else { return nil }
        return found(in: metadata)
    }

    private static func found(in metadata: CGImageMetadata) -> Found? {
        var found = Found()
        if let text = CGImageMetadataCopyStringValueWithPath(metadata, nil, "xmp:Rating" as CFString) as String?, let value = Int(text) {
            if value < 0 { found.rejected = true } else { found.rating = min(value, 5) }
        }
        if let text = CGImageMetadataCopyStringValueWithPath(metadata, nil, "xmp:Label" as CFString) as String? {
            found.label = label(fromXMP: text)
        }
        if let recipe = recipeTag(in: metadata), let data = Data(base64Encoded: recipe),
           let record = try? JSONDecoder().decode(PhotoRecord.self, from: data) {
            found.record = record
        }
        return found.rating == nil && found.label == nil && !found.rejected && found.record == nil ? nil : found
    }

    /// Pluck's edit, found by its namespace (whatever prefix the file gives it).
    private static func recipeTag(in metadata: CGImageMetadata) -> String? {
        guard let tags = CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag] else { return nil }
        for tag in tags where (CGImageMetadataTagCopyNamespace(tag) as String?) == namespace as String
            && (CGImageMetadataTagCopyName(tag) as String?) == "Recipe" {
            return CGImageMetadataTagCopyValue(tag) as? String
        }
        return nil
    }

    enum Problem: LocalizedError {
        case unreadable
        var errorDescription: String? { String(localized: "The sidecar there can’t be read.") }
    }

    /// When the rating (or flag) and the label were last given in Pluck, while they still have to go into the sidecar.
    struct Given: Codable, Equatable {
        var rating: Date?
        var label: Date?
    }

    /// Whether another photo with this name (a RAW and its JPEG) writes the same sidecar.
    private static func sharesSidecar(_ path: String) -> Bool {
        let file = URL(fileURLWithPath: PhotoCatalog.file(of: path)), stem = file.deletingPathExtension().lastPathComponent
        let names = (try? FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)) ?? []
        return names.contains { name in
            let other = file.deletingLastPathComponent().appendingPathComponent(name)
            return name != file.lastPathComponent && other.deletingPathExtension().lastPathComponent == stem && PhotoCatalog.isPhoto(other)
        }
    }

    /// The sidecar there now, to change; a new one when there's none. One that's there but can't be read or understood is
    /// never replaced (another app's edits are in it): that's an error.
    private static func current(_ sidecar: URL) throws -> (metadata: CGMutableImageMetadata, data: Data?) {
        let data: Data
        do { data = try Data(contentsOf: sidecar) } catch CocoaError.fileReadNoSuchFile { return (CGImageMetadataCreateMutable(), nil) }
        if data.isEmpty { return (CGImageMetadataCreateMutable(), nil) }
        guard let existing = CGImageMetadataCreateFromXMPData(data as CFData), let copy = CGImageMetadataCreateMutableCopy(existing) else {
            throw Problem.unreadable
        }
        return (copy, data)
    }

    /// Writes the rating, label and flag (reject is a rating of -1, as Lightroom does) and Pluck's
    /// edit into the photo's sidecar, keeping everything else in it. Atomic.
    ///
    /// A rating or label another app gave since Pluck last wrote one stays in the file, unless it was given in Pluck later
    /// still (`given`). What the photo now has: its record, with the other app's value where Pluck had none newer.
    @discardableResult
    static func write(_ path: String, record: PhotoRecord, given: Given = Given()) throws -> PhotoRecord {
        let sidecar = sidecars(for: path)[0]
        let (metadata, before) = try current(sidecar)
        CGImageMetadataRegisterNamespaceForPrefix(metadata, namespace, prefix, nil)
        func value(_ tag: String) -> String? { CGImageMetadataCopyStringValueWithPath(metadata, nil, tag as CFString) as String? }
        // What Pluck wrote last time (its recipe), so a field taken away here goes there too.
        let previous = recipeTag(in: metadata).flatMap { Data(base64Encoded: $0) }.flatMap { try? JSONDecoder().decode(PhotoRecord.self, from: $0) }
        let changed = before == nil ? nil : (try? FileManager.default.attributesOfItem(atPath: sidecar.path)[.modificationDate] as? Date)
        var record = record

        // `none`: what no value looks like in the file. True: Pluck's value goes in; else `adopt` says whether Pluck takes the file's.
        func merge(ours: String, last: String?, none: String, _ tag: String, _ date: Date?) -> (write: Bool, adopt: Bool) {
            let there = value(tag) ?? none
            if there == ours { return (true, false) }
            if let date, changed.map({ $0 <= date }) ?? true { return (true, false) }
            if there == (last ?? none) { return (true, false) }
            // (Not known what Pluck wrote, and another photo has this sidecar too, a RAW's JPEG: whose it is can't be told.)
            if last == nil, sharesSidecar(path) { return (false, false) }
            return (false, ours == (last ?? none))
        }
        let rating = record.flag == .reject ? "-1" : "\(record.rating)"
        let lastRating = value("pluck:WroteRating") ?? previous.map { $0.flag == .reject ? "-1" : "\($0.rating)" }
        let rated = merge(ours: rating, last: lastRating, none: "0", "xmp:Rating", given.rating)
        if rated.write {
            CGImageMetadataSetValueWithPath(metadata, nil, "xmp:Rating" as CFString, rating as CFString)
            CGImageMetadataSetValueWithPath(metadata, nil, "pluck:WroteRating" as CFString, rating as CFString)
        } else if rated.adopt, case let there = value("xmp:Rating") ?? "0", let stars = Int(there) {
            if stars < 0 { record.flag = .reject } else {
                record.rating = min(stars, 5)
                if record.flag == .reject { record.flag = .none }
            }
            CGImageMetadataSetValueWithPath(metadata, nil, "pluck:WroteRating" as CFString, there as CFString)
        }
        // ("-": no label. A label Pluck has no colour for, one named in another language, isn't taken over but stays.)
        let label = record.label.map(xmpLabel) ?? "-"
        let labelled = merge(ours: label, last: value("pluck:WroteLabel") ?? previous.map { $0.label.map(xmpLabel) ?? "-" }, none: "-", "xmp:Label", given.label)
        if labelled.write {
            if label == "-" { CGImageMetadataRemoveTagWithPath(metadata, nil, "xmp:Label" as CFString) }
            else { CGImageMetadataSetValueWithPath(metadata, nil, "xmp:Label" as CFString, label as CFString) }
            CGImageMetadataSetValueWithPath(metadata, nil, "pluck:WroteLabel" as CFString, label as CFString)
        } else if labelled.adopt {
            let there = value("xmp:Label")
            record.label = there.flatMap(Self.label(fromXMP:))
            if there == nil || record.label != nil { CGImageMetadataSetValueWithPath(metadata, nil, "pluck:WroteLabel" as CFString, (there ?? "-") as CFString) }
        }

        if record.isEdited || record.flag == .pick || record.meta != nil, let data = try? JSONEncoder().encode(record) {
            CGImageMetadataSetValueWithPath(metadata, nil, "pluck:Recipe" as CFString, data.base64EncodedString() as CFString)
        } else {
            CGImageMetadataRemoveTagWithPath(metadata, nil, "pluck:Recipe" as CFString)
        }
        if record.meta != nil || previous?.meta != nil { (record.meta ?? PhotoMeta()).write(into: metadata, previous: previous?.meta) }
        guard let xmp = CGImageMetadataCreateXMPData(metadata, nil) as Data? else {
            throw NSError(domain: "Pluck", code: 20, userInfo: [NSLocalizedDescriptionKey: "The XMP couldn’t be made."])
        }
        if xmp != before { try xmp.write(to: sidecar, options: .atomic) }
        return record
    }

    /// A photo's date (and how far its camera's clock was shifted) into the sidecar, keeping everything else
    /// in it. Only ever the sidecar of a copy: the original file is never changed. Atomic.
    static func writeDate(_ path: String, taken: String, offset: TimeInterval) throws {
        let list = sidecars(for: path)
        let sidecar = list.first { FileManager.default.fileExists(atPath: $0.path) } ?? list[0]
        let metadata = try current(sidecar).metadata
        CGImageMetadataRegisterNamespaceForPrefix(metadata, namespace, prefix, nil)
        CGImageMetadataSetValueWithPath(metadata, nil, "exif:DateTimeOriginal" as CFString, taken as CFString)
        CGImageMetadataSetValueWithPath(metadata, nil, "xmp:CreateDate" as CFString, taken as CFString)
        CGImageMetadataSetValueWithPath(metadata, nil, "pluck:ClockOffset" as CFString, "\(Int(offset.rounded()))" as CFString)
        guard let xmp = CGImageMetadataCreateXMPData(metadata, nil) as Data? else {
            throw NSError(domain: "Pluck", code: 20, userInfo: [NSLocalizedDescriptionKey: "The XMP couldn’t be made."])
        }
        try xmp.write(to: sidecar, options: .atomic)
    }

    /// Lightroom's label names (it has no orange).
    private static func xmpLabel(_ label: String) -> String {
        ["red": "Red", "orange": "Orange", "yellow": "Yellow", "green": "Green", "blue": "Blue", "purple": "Purple"][label] ?? label.capitalized
    }

    private static func label(fromXMP text: String) -> String? {
        let name = text.lowercased()
        return ["red", "orange", "yellow", "green", "blue", "purple"].contains(name) ? name : nil
    }
}
