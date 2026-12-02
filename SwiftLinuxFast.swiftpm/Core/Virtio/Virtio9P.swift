// Virtio9P.swift
// virtio-9p transport with a 9P2000.L file server exporting a host folder.
// Guest: mount -t 9p -o trans=virtio,version=9p2000.L hostshare /mnt/host

import Foundation
#if !os(WASI)

public final class Virtio9P: VirtioBackend {
    public let deviceID: UInt32 = 9
    public weak var transport: VirtioMMIO?
    public let rootPath: String
    public let tag: String
    var msize: Int = 128 * 1024

    final class Fid {
        var path: String          // relative path ("" = root)
        var fd: Int32 = -1
        var dirEntries: [String]? = nil
        init(path: String) { self.path = path }
    }
    var fids: [UInt32: Fid] = [:]

    public init(rootPath: String, tag: String) {
        self.rootPath = rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath
        self.tag = tag
    }

    public var deviceFeatures: UInt64 { return 1 }   // VIRTIO_9P_MOUNT_TAG
    public var queueMaxSizes: [Int] { return [128] }

    public func configRead(_ offset: Int, _ size: Int) -> UInt64 {
        let t = Array(tag.utf8)
        var cfg = [UInt8(t.count & 0xFF), UInt8(t.count >> 8)] + t
        while cfg.count < 64 { cfg.append(0) }
        var v: UInt64 = 0
        for i in 0..<size where offset + i < cfg.count { v |= UInt64(cfg[offset + i]) << (8 * UInt64(i)) }
        return v
    }

    public func reset() {
        for f in fids.values where f.fd >= 0 { close(f.fd) }
        fids.removeAll()
    }

    public func queueNotify(_ qi: Int) {
        guard let t = transport, qi == 0 else { return }
        let q = t.queues[0]
        var any = false
        while let chain = q.pop() {
            let req = q.readAll(chain)
            let resp = handle(req)
            let n = q.write(chain, resp)
            q.push(chain, written: n)
            any = true
        }
        if any { t.notifyUsed(0) }
    }

    // MARK: - Message encoding

    struct Reader {
        let b: [UInt8]
        var i: Int
        mutating func u8() -> UInt8 { defer { i += 1 }; return i < b.count ? b[i] : 0 }
        mutating func u16() -> UInt16 { return UInt16(u8()) | (UInt16(u8()) << 8) }
        mutating func u32() -> UInt32 { return UInt32(u16()) | (UInt32(u16()) << 16) }
        mutating func u64() -> UInt64 { return UInt64(u32()) | (UInt64(u32()) << 32) }
        mutating func str() -> String {
            let n = Int(u16())
            let end = min(i + n, b.count)
            let s = String(decoding: b[min(i, end)..<end], as: UTF8.self)
            i = end
            return s
        }
        mutating func bytes(_ n: Int) -> [UInt8] {
            let end = min(i + n, b.count)
            let r = Array(b[min(i, end)..<end])
            i = end
            return r
        }
    }

    struct Writer {
        var b = [UInt8]()
        mutating func u8(_ v: UInt8) { b.append(v) }
        mutating func u16(_ v: UInt16) { b.append(UInt8(v & 0xFF)); b.append(UInt8(v >> 8)) }
        mutating func u32(_ v: UInt32) { for k in 0..<4 { b.append(UInt8((v >> (8 * UInt32(k))) & 0xFF)) } }
        mutating func u64(_ v: UInt64) { for k in 0..<8 { b.append(UInt8((v >> (8 * UInt64(k))) & 0xFF)) } }
        mutating func str(_ s: String) { let u = Array(s.utf8); u16(UInt16(u.count)); b += u }
        mutating func qid(_ q: (UInt8, UInt32, UInt64)) { u8(q.0); u32(q.1); u64(q.2) }
    }

    func reply(_ type: UInt8, _ tag: UInt16, _ body: [UInt8]) -> [UInt8] {
        var w = Writer()
        w.u32(UInt32(7 + body.count))
        w.u8(type)
        w.u16(tag)
        return w.b + body
    }

    func error(_ tag: UInt16, _ linuxErrno: UInt32) -> [UInt8] {
        var w = Writer()
        w.u32(linuxErrno)
        return reply(7, tag, w.b)
    }

    /// Translate a host errno into the Linux value expected by the guest.
    func linuxErrno(_ e: Int32) -> UInt32 {
        switch e {
        case EPERM: return 1
        case ENOENT: return 2
        case EIO: return 5
        case EBADF: return 9
        case EACCES: return 13
        case EEXIST: return 17
        case EXDEV: return 18
        case ENOTDIR: return 20
        case EISDIR: return 21
        case EINVAL: return 22
        case EFBIG: return 27
        case ENOSPC: return 28
        case EROFS: return 30
        case EMLINK: return 31
        case ENAMETOOLONG: return 36
        case ENOTEMPTY: return 39
        case ELOOP: return 40
        default: return 5
        }
    }

    // MARK: - Paths

    func hostPath(_ rel: String) -> String {
        return rel.isEmpty ? rootPath : rootPath + "/" + rel
    }

    func join(_ dir: String, _ name: String) -> String? {
        if name == "." { return dir }
        if name == ".." {
            guard let slash = dir.lastIndex(of: "/") else { return "" }
            return String(dir[..<slash])
        }
        if name.contains("/") || name.isEmpty { return nil }
        return dir.isEmpty ? name : dir + "/" + name
    }

    func lstatPath(_ rel: String) -> stat? {
        var st = stat()
        if lstat(hostPath(rel), &st) != 0 { return nil }
        return st
    }

    func qid(_ st: stat) -> (UInt8, UInt32, UInt64) {
        let mode = UInt32(st.st_mode) & UInt32(S_IFMT)
        var t: UInt8 = 0
        if mode == UInt32(S_IFDIR) { t = 0x80 } else if mode == UInt32(S_IFLNK) { t = 0x02 }
        #if os(Linux)
        let mtime = UInt32(truncatingIfNeeded: st.st_mtim.tv_sec)
        #else
        let mtime = UInt32(truncatingIfNeeded: st.st_mtimespec.tv_sec)
        #endif
        return (t, mtime, UInt64(st.st_ino))
    }

    // MARK: - Request dispatch

    func handle(_ req: [UInt8]) -> [UInt8] {
        var r = Reader(b: req, i: 4)
        let type = r.u8()
        let tag = r.u16()
        switch type {
        case 100: // Tversion
            let ms = Int(r.u32())
            let ver = r.str()
            msize = min(ms, 512 * 1024)
            for f in fids.values where f.fd >= 0 { close(f.fd) }
            fids.removeAll()
            var w = Writer()
            w.u32(UInt32(msize))
            w.str(ver.hasPrefix("9P2000.L") ? "9P2000.L" : "unknown")
            return reply(101, tag, w.b)
        case 104: // Tattach
            let fid = r.u32()
            guard let st = lstatPath("") else { return error(tag, 2) }
            fids[fid] = Fid(path: "")
            var w = Writer(); w.qid(qid(st))
            return reply(105, tag, w.b)
        case 102: // Tauth
            return error(tag, 95)
        case 108: // Tflush
            return reply(109, tag, [])
        case 110: // Twalk
            let fid = r.u32(), newfid = r.u32()
            let n = Int(r.u16())
            guard let f = fids[fid] else { return error(tag, 9) }
            var path = f.path
            var qids = [(UInt8, UInt32, UInt64)]()
            for i in 0..<n {
                let name = r.str()
                guard let p = join(path, name), let st = lstatPath(p) else {
                    if i == 0 { return error(tag, 2) }
                    break
                }
                path = p
                qids.append(qid(st))
            }
            if qids.count == n {
                if newfid != fid, let old = fids[newfid], old.fd >= 0 { close(old.fd) }
                fids[newfid] = Fid(path: path)
            }
            var w = Writer()
            w.u16(UInt16(qids.count))
            for q in qids { w.qid(q) }
            return reply(111, tag, w.b)
        case 12: // Tlopen
            let fid = r.u32(), flags = r.u32()
            guard let f = fids[fid], let st = lstatPath(f.path) else { return error(tag, 9) }
            if (UInt32(st.st_mode) & UInt32(S_IFMT)) == UInt32(S_IFDIR) {
                f.dirEntries = nil
            } else {
                let fd = open(hostPath(f.path), hostOpenFlags(flags))
                if fd < 0 { return error(tag, linuxErrno(errno)) }
                if f.fd >= 0 { close(f.fd) }
                f.fd = fd
            }
            var w = Writer(); w.qid(qid(st)); w.u32(UInt32(msize - 24))
            return reply(13, tag, w.b)
        case 14: // Tlcreate
            let fid = r.u32(); let name = r.str(); let flags = r.u32(); let mode = r.u32(); _ = r.u32()
            guard let f = fids[fid], let p = join(f.path, name) else { return error(tag, 9) }
            let fd = open(hostPath(p), hostOpenFlags(flags) | O_CREAT, mode_t(mode & 0o7777))
            if fd < 0 { return error(tag, linuxErrno(errno)) }
            guard let st = lstatPath(p) else { close(fd); return error(tag, 5) }
            if f.fd >= 0 { close(f.fd) }
            f.path = p
            f.fd = fd
            var w = Writer(); w.qid(qid(st)); w.u32(UInt32(msize - 24))
            return reply(15, tag, w.b)
        case 16: // Tsymlink
            let fid = r.u32(); let name = r.str(); let target = r.str()
            guard let f = fids[fid], let p = join(f.path, name) else { return error(tag, 9) }
            if symlink(target, hostPath(p)) != 0 { return error(tag, linuxErrno(errno)) }
            guard let st = lstatPath(p) else { return error(tag, 5) }
            var w = Writer(); w.qid(qid(st))
            return reply(17, tag, w.b)
        case 18: // Tmknod (regular files only)
            let fid = r.u32(); let name = r.str(); let mode = r.u32()
            guard let f = fids[fid], let p = join(f.path, name) else { return error(tag, 9) }
            let fd = open(hostPath(p), O_CREAT | O_EXCL | O_WRONLY, mode_t(mode & 0o7777))
            if fd < 0 { return error(tag, linuxErrno(errno)) }
            close(fd)
            guard let st = lstatPath(p) else { return error(tag, 5) }
            var w = Writer(); w.qid(qid(st))
            return reply(19, tag, w.b)
        case 20: // Trename
            let fid = r.u32(), dfid = r.u32(); let name = r.str()
            guard let f = fids[fid], let d = fids[dfid], let np = join(d.path, name) else { return error(tag, 9) }
            if rename(hostPath(f.path), hostPath(np)) != 0 { return error(tag, linuxErrno(errno)) }
            f.path = np
            return reply(21, tag, [])
        case 22: // Treadlink
            let fid = r.u32()
            guard let f = fids[fid] else { return error(tag, 9) }
            var buf = [Int8](repeating: 0, count: 4096)
            let n = readlink(hostPath(f.path), &buf, 4095)
            if n < 0 { return error(tag, linuxErrno(errno)) }
            let s = String(decoding: buf[0..<n].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            var w = Writer(); w.str(s)
            return reply(23, tag, w.b)
        case 24: // Tgetattr
            let fid = r.u32()
            guard let f = fids[fid], let st = lstatPath(f.path) else { return error(tag, 2) }
            return reply(25, tag, getattr(st))
        case 26: // Tsetattr
            let fid = r.u32(); let valid = r.u32(); let mode = r.u32(); _ = r.u32(); _ = r.u32()
            let size = r.u64()
            let atimeS = r.u64(), atimeNs = r.u64(), mtimeS = r.u64(), mtimeNs = r.u64()
            guard let f = fids[fid] else { return error(tag, 9) }
            let hp = hostPath(f.path)
            if (valid & 1) != 0 { if chmod(hp, mode_t(mode & 0o7777)) != 0 { return error(tag, linuxErrno(errno)) } }
            if (valid & 8) != 0 { if truncate(hp, off_t(size)) != 0 { return error(tag, linuxErrno(errno)) } }
            if (valid & (16 | 32)) != 0 {
                var ts = [timespec(), timespec()]
                let now = Int(Date().timeIntervalSince1970)
                ts[0].tv_sec = (valid & 128) != 0 ? Int(atimeS) : now
                ts[0].tv_nsec = (valid & 128) != 0 ? Int(atimeNs) : 0
                ts[1].tv_sec = (valid & 256) != 0 ? Int(mtimeS) : now
                ts[1].tv_nsec = (valid & 256) != 0 ? Int(mtimeNs) : 0
                #if os(Linux)
                let omit = (1 << 30) - 2
                #else
                let omit = -2
                #endif
                if (valid & 16) == 0 { ts[0].tv_nsec = omit }
                if (valid & 32) == 0 { ts[1].tv_nsec = omit }
                _ = utimensat(AT_FDCWD, hp, ts, AT_SYMLINK_NOFOLLOW)
            }
            return reply(27, tag, [])
        case 30, 32: // Txattrwalk / Txattrcreate
            return error(tag, 61)   // ENODATA
        case 40: // Treaddir
            let fid = r.u32(); let offset = r.u64(); let count = Int(r.u32())
            guard let f = fids[fid] else { return error(tag, 9) }
            if f.dirEntries == nil || offset == 0 {
                let names = (try? FileManager.default.contentsOfDirectory(atPath: hostPath(f.path))) ?? []
                f.dirEntries = [".", ".."] + names.sorted()
            }
            let entries = f.dirEntries!
            var w = Writer()
            var i = Int(offset)
            while i < entries.count {
                let name = entries[i]
                let p = name == "." ? f.path : (name == ".." ? (join(f.path, "..") ?? "") : (join(f.path, name) ?? f.path))
                guard let st = lstatPath(p) else { i += 1; continue }
                var e = Writer()
                e.qid(qid(st))
                e.u64(UInt64(i + 1))
                let q = qid(st)
                e.u8(q.0 == 0x80 ? 4 : (q.0 == 0x02 ? 10 : 8))   // DT_DIR / DT_LNK / DT_REG
                e.str(name)
                if w.b.count + e.b.count > count { break }
                w.b += e.b
                i += 1
            }
            var out = Writer()
            out.u32(UInt32(w.b.count))
            return reply(41, tag, out.b + w.b)
        case 50: // Tfsync
            let fid = r.u32()
            if let f = fids[fid], f.fd >= 0 { fsync(f.fd) }
            return reply(51, tag, [])
        case 52: // Tlock
            var w = Writer(); w.u8(0)
            return reply(53, tag, w.b)
        case 54: // Tgetlock
            _ = r.u32(); _ = r.u8()
            let start = r.u64(), length = r.u64(), pid = r.u32(); let client = r.str()
            var w = Writer(); w.u8(2); w.u64(start); w.u64(length); w.u32(pid); w.str(client)
            return reply(55, tag, w.b)
        case 70: // Tlink
            let dfid = r.u32(), fid = r.u32(); let name = r.str()
            guard let d = fids[dfid], let f = fids[fid], let p = join(d.path, name) else { return error(tag, 9) }
            if link(hostPath(f.path), hostPath(p)) != 0 { return error(tag, linuxErrno(errno)) }
            return reply(71, tag, [])
        case 72: // Tmkdir
            let dfid = r.u32(); let name = r.str(); let mode = r.u32()
            guard let d = fids[dfid], let p = join(d.path, name) else { return error(tag, 9) }
            if mkdir(hostPath(p), mode_t(mode & 0o7777)) != 0 { return error(tag, linuxErrno(errno)) }
            guard let st = lstatPath(p) else { return error(tag, 5) }
            var w = Writer(); w.qid(qid(st))
            return reply(73, tag, w.b)
        case 74: // Trenameat
            let ofid = r.u32(); let oname = r.str(); let nfid = r.u32(); let nname = r.str()
            guard let o = fids[ofid], let n = fids[nfid], let op = join(o.path, oname), let np = join(n.path, nname) else {
                return error(tag, 9)
            }
            if rename(hostPath(op), hostPath(np)) != 0 { return error(tag, linuxErrno(errno)) }
            return reply(75, tag, [])
        case 76: // Tunlinkat
            let dfid = r.u32(); let name = r.str(); let flags = r.u32()
            guard let d = fids[dfid], let p = join(d.path, name) else { return error(tag, 9) }
            let rc = (flags & 0x200) != 0 ? rmdir(hostPath(p)) : unlink(hostPath(p))
            if rc != 0 { return error(tag, linuxErrno(errno)) }
            return reply(77, tag, [])
        case 8: // Tstatfs
            var sv = statvfs()
            if statvfs(rootPath, &sv) != 0 { return error(tag, linuxErrno(errno)) }
            var w = Writer()
            w.u32(0x0102_1997)
            w.u32(UInt32(sv.f_bsize))
            w.u64(UInt64(sv.f_blocks)); w.u64(UInt64(sv.f_bfree)); w.u64(UInt64(sv.f_bavail))
            w.u64(UInt64(sv.f_files)); w.u64(UInt64(sv.f_ffree)); w.u64(0); w.u32(255)
            _ = w
            return reply(9, tag, w.b)
        case 116: // Tread
            let fid = r.u32(); let offset = r.u64(); let count = Int(r.u32())
            guard let f = fids[fid], f.fd >= 0 else { return error(tag, 9) }
            let n = min(count, msize - 11)
            var buf = [UInt8](repeating: 0, count: n)
            let got = buf.withUnsafeMutableBytes { pread(f.fd, $0.baseAddress, n, off_t(offset)) }
            if got < 0 { return error(tag, linuxErrno(errno)) }
            var w = Writer(); w.u32(UInt32(got))
            return reply(117, tag, w.b + buf[0..<got])
        case 118: // Twrite
            let fid = r.u32(); let offset = r.u64(); let count = Int(r.u32())
            let data = r.bytes(count)
            guard let f = fids[fid], f.fd >= 0 else { return error(tag, 9) }
            let n = data.withUnsafeBytes { pwrite(f.fd, $0.baseAddress, data.count, off_t(offset)) }
            if n < 0 { return error(tag, linuxErrno(errno)) }
            var w = Writer(); w.u32(UInt32(n))
            return reply(119, tag, w.b)
        case 120: // Tclunk
            let fid = r.u32()
            if let f = fids.removeValue(forKey: fid), f.fd >= 0 { close(f.fd) }
            return reply(121, tag, [])
        case 122: // Tremove
            let fid = r.u32()
            guard let f = fids.removeValue(forKey: fid) else { return error(tag, 9) }
            if f.fd >= 0 { close(f.fd) }
            let hp = hostPath(f.path)
            var st = stat()
            let isDir = lstat(hp, &st) == 0 && (UInt32(st.st_mode) & UInt32(S_IFMT)) == UInt32(S_IFDIR)
            if (isDir ? rmdir(hp) : unlink(hp)) != 0 { return error(tag, linuxErrno(errno)) }
            return reply(123, tag, [])
        default:
            return error(tag, 95)   // EOPNOTSUPP
        }
    }

    /// Linux open flags -> host open flags.
    func hostOpenFlags(_ l: UInt32) -> Int32 {
        var f: Int32
        switch l & 3 {
        case 1: f = O_WRONLY
        case 2: f = O_RDWR
        default: f = O_RDONLY
        }
        if (l & 0o100) != 0 { f |= O_CREAT }
        if (l & 0o200) != 0 { f |= O_EXCL }
        if (l & 0o1000) != 0 { f |= O_TRUNC }
        if (l & 0o2000) != 0 { f |= O_APPEND }
        return f
    }

    func getattr(_ st: stat) -> [UInt8] {
        var w = Writer()
        w.u64(0x7FF)   // valid: basic stats
        w.qid(qid(st))
        w.u32(UInt32(st.st_mode))
        w.u32(0); w.u32(0)                // uid/gid: present everything as root-owned
        w.u64(UInt64(st.st_nlink))
        w.u64(UInt64(bitPattern: Int64(st.st_rdev)))
        w.u64(UInt64(bitPattern: Int64(st.st_size)))
        w.u64(UInt64(bitPattern: Int64(st.st_blksize)))
        w.u64(UInt64(bitPattern: Int64(st.st_blocks)))
        #if os(Linux)
        let at = st.st_atim, mt = st.st_mtim, ct = st.st_ctim
        #else
        let at = st.st_atimespec, mt = st.st_mtimespec, ct = st.st_ctimespec
        #endif
        w.u64(UInt64(bitPattern: Int64(at.tv_sec))); w.u64(UInt64(bitPattern: Int64(at.tv_nsec)))
        w.u64(UInt64(bitPattern: Int64(mt.tv_sec))); w.u64(UInt64(bitPattern: Int64(mt.tv_nsec)))
        w.u64(UInt64(bitPattern: Int64(ct.tv_sec))); w.u64(UInt64(bitPattern: Int64(ct.tv_nsec)))
        w.u64(0); w.u64(0); w.u64(0); w.u64(0)
        return w.b
    }
}

#endif // !os(WASI)
