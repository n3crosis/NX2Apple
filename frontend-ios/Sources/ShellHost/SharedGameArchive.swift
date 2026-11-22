import Foundation

/// ZIP/ZIP64 STORE reader for shared game packages. STORE entries only, no encryption,
/// links, multi-disk archives or unlisted content. File data is never buffered
/// as a whole. Central-directory metadata is bounded independently of data size.
enum SharedGameArchive {
    static let maximumBytes: UInt64 = 128 << 30
    static let metadataLimit = 8 << 20
    static let directoryLimit: UInt64 = 32 << 20
    static let chunk = 1 << 20

    struct Entry {
        var path: String
        var bytes: UInt64
        var crc: UInt32
        var start: UInt64
        var executable: Bool
    }

    struct Reader {
        let input: FileHandle
        let size: UInt64
        var entries: [String: Entry] = [:]

        init(_ url: URL) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw SharedGamePackage.PackageError.invalid("must be a regular file")
            }
            size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            guard size >= 22, size <= maximumBytes + directoryLimit + UInt64(metadataLimit) else {
                throw SharedGamePackage.PackageError.invalid("archive size")
            }
            input = try FileHandle(forReadingFrom: url)
            do { try readDirectory() } catch { try? input.close(); throw error }
        }

        func read(_ offset: UInt64, _ count: Int) throws -> Data {
            guard count >= 0, offset <= size, UInt64(count) <= size - offset else {
                throw SharedGamePackage.PackageError.invalid("entry bounds")
            }
            try input.seek(toOffset: offset)
            guard let data = try input.read(upToCount: count), data.count == count else {
                throw SharedGamePackage.PackageError.invalid("truncated file")
            }
            return data
        }

        mutating func readDirectory() throws {
            let tailSize = Int(min(size, 65_557))
            let tail = try read(size - UInt64(tailSize), tailSize)
            var eocd: Int?
            for index in stride(from: tail.count - 22, through: 0, by: -1) {
                if u32(tail, index) == 0x06054b50,
                   index + 22 + Int(u16(tail, index + 20)) == tail.count { eocd = index; break }
            }
            guard let eocd, u16(tail, eocd + 4) == 0, u16(tail, eocd + 6) == 0,
                  u16(tail, eocd + 8) == u16(tail, eocd + 10) else {
                throw SharedGamePackage.PackageError.invalid("ZIP end record")
            }
            var count = UInt64(u16(tail, eocd + 10))
            var length = UInt64(u32(tail, eocd + 12))
            var offset = UInt64(u32(tail, eocd + 16))
            var directoryEnd = size - UInt64(tailSize) + UInt64(eocd)
            if count == 0xffff || length == 0xffffffff || offset == 0xffffffff {
                guard directoryEnd >= 20 else { throw SharedGamePackage.PackageError.invalid("ZIP64 locator") }
                let locator = try read(directoryEnd - 20, 20)
                guard u32(locator, 0) == 0x07064b50, u32(locator, 4) == 0, u32(locator, 16) == 1 else {
                    throw SharedGamePackage.PackageError.invalid("ZIP64 disks")
                }
                let zip64Offset = u64(locator, 8)
                let record = try read(zip64Offset, 56)
                let recordLength = u64(record, 4)
                guard u32(record, 0) == 0x06064b50, recordLength >= 44, recordLength <= 1 << 20,
                      zip64Offset <= directoryEnd - 20,
                      recordLength + 12 == directoryEnd - 20 - zip64Offset,
                      u32(record, 16) == 0, u32(record, 20) == 0,
                      u64(record, 24) == u64(record, 32) else {
                    throw SharedGamePackage.PackageError.invalid("ZIP64 end record")
                }
                count = u64(record, 32); length = u64(record, 40); offset = u64(record, 48)
                directoryEnd = zip64Offset
            }
            guard count > 0, count <= 65_535, length <= directoryLimit,
                  offset <= directoryEnd, length == directoryEnd - offset else {
                throw SharedGamePackage.PackageError.invalid("central directory bounds")
            }
            let central = try read(offset, Int(length))
            var cursor = 0
            var folded = Set<String>()
            var intervals: [(UInt64, UInt64)] = []
            for _ in 0..<count {
                try Task.checkCancellation()
                guard cursor <= central.count - 46, u32(central, cursor) == 0x02014b50 else {
                    throw SharedGamePackage.PackageError.invalid("central record")
                }
                let flags = u16(central, cursor + 8)
                let method = u16(central, cursor + 10)
                let crc = u32(central, cursor + 16)
                let nameLength = Int(u16(central, cursor + 28))
                let extraLength = Int(u16(central, cursor + 30))
                let commentLength = Int(u16(central, cursor + 32))
                let recordLength = 46 + nameLength + extraLength + commentLength
                let mode = u32(central, cursor + 38) >> 16
                guard flags & ~UInt16(0x0800) == 0, method == 0, u16(central, cursor + 34) == 0,
                      mode & 0xf000 == 0 || mode & 0xf000 == 0x8000,
                      recordLength <= central.count - cursor, nameLength > 0,
                      let name = String(data: central[(cursor + 46)..<(cursor + 46 + nameLength)], encoding: .utf8),
                      SharedGamePackage.safePath(name), name == name.precomposedStringWithCanonicalMapping,
                      folded.insert(name.lowercased()).inserted else {
                    throw SharedGamePackage.PackageError.invalid("unsupported ZIP entry")
                }
                var compressed = UInt64(u32(central, cursor + 20))
                var bytes = UInt64(u32(central, cursor + 24))
                var local = UInt64(u32(central, cursor + 42))
                let extra = Data(central[(cursor + 46 + nameLength)..<(cursor + 46 + nameLength + extraLength)])
                try sizes(extra, bytes: &bytes, compressed: &compressed, offset: &local)
                guard bytes == compressed, bytes <= maximumBytes, local < offset else {
                    throw SharedGamePackage.PackageError.invalid("stored entry dimensions")
                }
                let header = try read(local, 30)
                let localNameLength = Int(u16(header, 26))
                let localExtraLength = Int(u16(header, 28))
                guard u32(header, 0) == 0x04034b50, u16(header, 6) == flags, u16(header, 8) == method,
                      localNameLength == nameLength else { throw SharedGamePackage.PackageError.invalid("local header") }
                let localMetadata = try read(local + 30, localNameLength + localExtraLength)
                guard Data(localMetadata.prefix(localNameLength)) == Data(name.utf8) else {
                    throw SharedGamePackage.PackageError.invalid("local filename mismatch")
                }
                var localBytes = UInt64(u32(header, 22))
                var localCompressed = UInt64(u32(header, 18))
                var unused: UInt64 = 0
                let localExtra = Data(localMetadata.dropFirst(localNameLength))
                try sizes(localExtra, bytes: &localBytes, compressed: &localCompressed, offset: &unused)
                guard localBytes == bytes, localCompressed == bytes, u32(header, 14) == crc else {
                    throw SharedGamePackage.PackageError.invalid("local size or CRC mismatch")
                }
                let start = local + 30 + UInt64(localMetadata.count)
                guard start <= offset, bytes <= offset - start else { throw SharedGamePackage.PackageError.invalid("data bounds") }
                let end = start + bytes
                entries[name] = Entry(path: name, bytes: bytes, crc: crc, start: start, executable: mode & 0o111 != 0)
                intervals.append((local, end))
                cursor += recordLength
            }
            guard cursor == central.count else { throw SharedGamePackage.PackageError.invalid("extra central records") }
            intervals.sort { $0.0 < $1.0 }
            var previous: UInt64 = 0
            for interval in intervals {
                guard interval.0 == previous else { throw SharedGamePackage.PackageError.invalid("overlapping or hidden ZIP data") }
                previous = interval.1
            }
            guard previous == offset else { throw SharedGamePackage.PackageError.invalid("trailing hidden ZIP data") }
        }
    }

    static func sizes(_ extra: Data, bytes: inout UInt64, compressed: inout UInt64, offset: inout UInt64) throws {
        let needed = bytes == 0xffffffff || compressed == 0xffffffff || offset == 0xffffffff
        var cursor = 0
        var found = false
        while cursor < extra.count {
            guard extra.count - cursor >= 4 else { throw SharedGamePackage.PackageError.invalid("ZIP extra field") }
            let kind = u16(extra, cursor), length = Int(u16(extra, cursor + 2))
            cursor += 4
            guard length <= extra.count - cursor else { throw SharedGamePackage.PackageError.invalid("ZIP extra length") }
            if kind == 1 {
                guard !found else { throw SharedGamePackage.PackageError.invalid("duplicate ZIP64 field") }
                found = true
                var p = cursor
                func next() throws -> UInt64 {
                    guard p <= cursor + length - 8 else { throw SharedGamePackage.PackageError.invalid("ZIP64 dimensions") }
                    defer { p += 8 }
                    return u64(extra, p)
                }
                if bytes == 0xffffffff { bytes = try next() }
                if compressed == 0xffffffff { compressed = try next() }
                if offset == 0xffffffff { offset = try next() }
            }
            cursor += length
        }
        guard !needed || found else { throw SharedGamePackage.PackageError.invalid("missing ZIP64 dimensions") }
    }

    static func u16(_ data: Data, _ p: Int) -> UInt16 { UInt16(data[p]) | UInt16(data[p + 1]) << 8 }
    static func u32(_ data: Data, _ p: Int) -> UInt32 { UInt32(u16(data, p)) | UInt32(u16(data, p + 2)) << 16 }
    static func u64(_ data: Data, _ p: Int) -> UInt64 { UInt64(u32(data, p)) | UInt64(u32(data, p + 4)) << 32 }
    static let crcTable: [UInt32] = (0..<256).map { value in
        var crc = UInt32(value)
        for _ in 0..<8 { crc = crc & 1 == 0 ? crc >> 1 : 0xedb88320 ^ (crc >> 1) }
        return crc
    }
    static func updateCRC(_ crc: UInt32, _ data: Data) -> UInt32 {
        var value = crc
        for byte in data { value = crcTable[Int((value ^ UInt32(byte)) & 255)] ^ (value >> 8) }
        return value
    }
    static func checksum(_ data: Data) -> UInt32 { updateCRC(0xffffffff, data) ^ 0xffffffff }
}

extension NXBArchive {
    struct Source {
        let path: String
        let url: URL
        let bytes: UInt64
        let executable: Bool
    }

    /// Write only stored regular files in ZIP64. Seek back to fill the CRC after each streamed file.
    static func write(_ sources: [Source], to url: URL) throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: url.path), fm.createFile(atPath: url.path, contents: nil) else {
            throw SharedGamePackage.PackageError.invalid("The export destination already exists")
        }
        do {
            let output = try FileHandle(forWritingTo: url)
            defer { try? output.close() }
            var central = Data()
            func words(_ values: [(UInt64, Int)]) -> Data {
                Data(values.flatMap { value, count in (0..<count).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } })
            }
            func emit(_ data: Data) throws { try output.write(contentsOf: data) }

            for source in sources {
                try Task.checkCancellation()
                let name = Data(source.path.utf8)
                let offset = try output.offset()
                let bytes = source.bytes
                let extra = words([(1, 2), (16, 2), (bytes, 8), (bytes, 8)])
                try emit(words([(0x04034b50, 4), (45, 2), (0x800, 2), (0, 2), (0, 2), (0x21, 2),
                                (0, 4), (0xffffffff, 4), (0xffffffff, 4),
                                (UInt64(name.count), 2), (UInt64(extra.count), 2)]))
                try emit(name)
                try emit(extra)

                let input = try FileHandle(forReadingFrom: source.url)
                defer { try? input.close() }
                var crc: UInt32 = 0xffffffff
                var remaining = bytes
                while remaining > 0 {
                    try Task.checkCancellation()
                    guard let data = try input.read(upToCount: Int(min(remaining, UInt64(chunk)))), !data.isEmpty else {
                        throw SharedGamePackage.PackageError.invalid("A source file changed while exporting")
                    }
                    crc = updateCRC(crc, data)
                    try emit(data)
                    remaining -= UInt64(data.count)
                }
                guard try (input.read(upToCount: 1) ?? Data()).isEmpty else {
                    throw SharedGamePackage.PackageError.invalid("A source file changed while exporting")
                }
                crc ^= 0xffffffff
                let end = try output.offset()
                try output.seek(toOffset: offset + 14) // Local header CRC field.
                try emit(words([(UInt64(crc), 4)]))
                try output.seek(toOffset: end)

                let centralExtra = words([(1, 2), (24, 2), (bytes, 8), (bytes, 8), (offset, 8)])
                central.append(words([(0x02014b50, 4), (0x32d, 2), (45, 2), (0x800, 2), (0, 2), (0, 2),
                                      (0x21, 2), (UInt64(crc), 4), (0xffffffff, 4), (0xffffffff, 4),
                                      (UInt64(name.count), 2), (UInt64(centralExtra.count), 2),
                                      (0, 2), (0, 2), (0, 2), (source.executable ? 0x81ed0000 : 0x81a40000, 4),
                                      (0xffffffff, 4)]))
                central.append(name)
                central.append(centralExtra)
                guard central.count <= Int(directoryLimit) else {
                    throw SharedGamePackage.PackageError.invalid("Too many files in the sharing package")
                }
            }
            let directoryOffset = try output.offset()
            try emit(central)
            let endOffset = try output.offset()
            let count = UInt64(sources.count)
            try emit(words([(0x06064b50, 4), (44, 8), (45, 2), (45, 2), (0, 4), (0, 4),
                            (count, 8), (count, 8), (UInt64(central.count), 8), (directoryOffset, 8)]))
            try emit(words([(0x07064b50, 4), (0, 4), (endOffset, 8), (1, 4)]))
            try emit(words([(0x06054b50, 4), (0, 2), (0, 2), (0xffff, 2), (0xffff, 2),
                            (0xffffffff, 4), (0xffffffff, 4), (0, 2)]))
            try output.synchronize()
        } catch {
            try? fm.removeItem(at: url)
            throw error
        }
    }

    static func copy(_ entry: Entry, from reader: Reader, to destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard !fm.fileExists(atPath: destination.path),
              fm.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: entry.executable ? 0o755 : 0o644]) else {
            throw SharedGamePackage.PackageError.invalid("Could not stage a package file")
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var crc: UInt32 = 0xffffffff
        var offset: UInt64 = 0
        while offset < entry.bytes {
            try Task.checkCancellation()
            let data = try reader.read(entry.start + offset, Int(min(entry.bytes - offset, UInt64(chunk))))
            crc = updateCRC(crc, data)
            try output.write(contentsOf: data)
            offset += UInt64(data.count)
        }
        guard (crc ^ 0xffffffff) == entry.crc else {
            throw SharedGamePackage.PackageError.invalid("A package file failed its checksum")
        }
    }
}
