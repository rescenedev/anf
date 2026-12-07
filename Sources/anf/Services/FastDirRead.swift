import Darwin
import Foundation

/// One directory entry from a bulk read — name, type, size and dates, all without
/// a per-item `stat`.
struct FastDirEntry: Sendable {
    let name: String
    let isDir: Bool
    let isSymlink: Bool
    let isHidden: Bool
    let size: Int64
    let modified: Date
    let created: Date
}

/// Native bulk directory listing via `getattrlistbulk(2)`: name, object type,
/// size and timestamps for every entry in a handful of syscalls, with **no
/// per-item `stat`**. This is what lets a 27k-entry folder load near-instantly —
/// Foundation's `contentsOfDirectory(includingPropertiesForKeys:)` does the
/// equivalent of a stat per file, which dominates on huge directories.
enum FastDirRead {
    // Common attribute bits (raw UInt32 to dodge Int32/overflow import quirks).
    private static let RETURNED_ATTRS: attrgroup_t = 0x8000_0000
    private static let NAME: attrgroup_t          = 0x0000_0001
    private static let OBJTYPE: attrgroup_t       = 0x0000_0008
    private static let CRTIME: attrgroup_t        = 0x0000_0200
    private static let MODTIME: attrgroup_t       = 0x0000_0400
    // File attribute group.
    private static let FILE_DATALENGTH: attrgroup_t = 0x0000_0200

    // BSD vnode types (sys/vnode.h): VDIR=2, VLNK=5.
    private static let VTYPE_DIR: fsobj_type_t = 2
    private static let VTYPE_LNK: fsobj_type_t = 5

    /// Why a bulk read produced no usable listing. `partial` counts the entries
    /// that HAD been parsed when the read broke — non-zero means the directory
    /// was only half enumerated, which must never be shown (or cached) as if it
    /// were the whole folder.
    struct Failure: Error, Equatable {
        enum Stage: Equatable { case open, read, corrupt }
        let stage: Stage
        let code: Int32
        let partial: Int
    }

    /// Returns nil on any failure so the caller can fall back to FileManager.
    /// A read that breaks part-way is a failure too — never a short listing.
    static func list(path: String) -> [FastDirEntry]? {
        try? read(path: path).get()
    }

    /// The whole directory, or the reason it couldn't be read in full.
    static func read(path: String) -> Result<[FastDirEntry], Failure> {
        let fd = open(path, O_RDONLY | O_DIRECTORY, 0)
        guard fd >= 0 else { return .failure(Failure(stage: .open, code: errno, partial: 0)) }
        defer { close(fd) }

        var attrList = attrlist()
        attrList.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = RETURNED_ATTRS | NAME | OBJTYPE | CRTIME | MODTIME
        attrList.fileattr = FILE_DATALENGTH

        let bufSize = 256 * 1024
        let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 8)
        defer { buf.deallocate() }

        var entries: [FastDirEntry] = []
        entries.reserveCapacity(4096)

        while true {
            let count = getattrlistbulk(fd, &attrList, buf, bufSize, 0)
            if count < 0 {
                let code = errno
                // A signal landing mid-syscall is not a filesystem error: the
                // directory cursor hasn't moved, so just ask again.
                if code == EINTR { continue }
                return .failure(Failure(stage: .read, code: code, partial: entries.count))
            }
            if count == 0 { break }                                   // exhausted
            guard parse(UnsafeRawBufferPointer(start: buf, count: bufSize),
                        count: Int(count), into: &entries) else {
                return .failure(Failure(stage: .corrupt, code: EIO, partial: entries.count))
            }
        }
        return .success(entries)
    }

    /// Fixed part every entry carries: its own length + the returned-attrs set.
    private static let entryHeader = MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size

    /// Decode `count` packed entries from one `getattrlistbulk` buffer. Returns
    /// false if the buffer doesn't hold together. The entry `length` and the
    /// name's `attr_dataoffset` are kernel/filesystem-driver supplied (SMB, NFS
    /// and third-party FUSE volumes included), so each is checked against the
    /// buffer before it is followed — a handful of integer compares per entry,
    /// invisible next to the String/Date construction below.
    static func parse(_ buf: UnsafeRawBufferPointer, count: Int,
                      into entries: inout [FastDirEntry]) -> Bool {
        guard let base = buf.baseAddress else { return false }
        var offset = 0
        for _ in 0..<count {
            guard offset + entryHeader <= buf.count else { return false }
            let entryStart = base + offset
            let length = Int(entryStart.loadUnaligned(as: UInt32.self))
            guard length >= entryHeader, length <= buf.count - offset else { return false }
            var field = MemoryLayout<UInt32>.size       // offset of the next field in the entry

            let returned = (entryStart + field).loadUnaligned(as: attribute_set_t.self)
            field += MemoryLayout<attribute_set_t>.size

            var name = ""
            var objType: fsobj_type_t = 0
            var created = Date.distantPast
            var modified = Date.distantPast
            var size: Int64 = 0

            // Common group, packed in ascending bit order.
            if returned.commonattr & NAME != 0 {
                guard field + MemoryLayout<attrreference_t>.size <= length else { return false }
                let ref = (entryStart + field).loadUnaligned(as: attrreference_t.self)
                // The name must lie inside this entry and be NUL-terminated
                // there, or String(cString:) would scan past the buffer.
                let nameStart = field + Int(ref.attr_dataoffset)
                let nameLen = Int(ref.attr_length)
                guard nameStart >= entryHeader, nameLen >= 1, nameLen <= length - nameStart,
                      (entryStart + nameStart + nameLen - 1).load(as: UInt8.self) == 0
                else { return false }
                name = String(cString: (entryStart + nameStart).assumingMemoryBound(to: CChar.self))
                field += MemoryLayout<attrreference_t>.size
            }
            if returned.commonattr & OBJTYPE != 0 {
                guard field + MemoryLayout<fsobj_type_t>.size <= length else { return false }
                objType = (entryStart + field).loadUnaligned(as: fsobj_type_t.self)
                field += MemoryLayout<fsobj_type_t>.size
            }
            if returned.commonattr & CRTIME != 0 {
                guard field + MemoryLayout<timespec>.size <= length else { return false }
                let ts = (entryStart + field).loadUnaligned(as: timespec.self)
                created = Date(timeIntervalSince1970: Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9)
                field += MemoryLayout<timespec>.size
            }
            if returned.commonattr & MODTIME != 0 {
                guard field + MemoryLayout<timespec>.size <= length else { return false }
                let ts = (entryStart + field).loadUnaligned(as: timespec.self)
                modified = Date(timeIntervalSince1970: Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9)
                field += MemoryLayout<timespec>.size
            }
            // File group (absent for directories).
            if returned.fileattr & FILE_DATALENGTH != 0 {
                guard field + MemoryLayout<off_t>.size <= length else { return false }
                size = (entryStart + field).loadUnaligned(as: off_t.self)
            }

            if name != "." && name != ".." && !name.isEmpty {
                entries.append(FastDirEntry(
                    name: name,
                    isDir: objType == VTYPE_DIR,
                    isSymlink: objType == VTYPE_LNK,
                    isHidden: name.hasPrefix(".") || FileItem.isCustomIconFile(name),
                    size: size, modified: modified, created: created))
            }
            offset += length
        }
        return true
    }
}
