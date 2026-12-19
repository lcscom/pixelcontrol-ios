import Foundation

/// File / config ops:
///   file_list, file_read, file_write, file_delete  - sandboxed to documents / app_group / caches / tmp
///   config_export, config_import                   - pixelagent-config JSON bundle
enum FileOps {

    static let defaultReadLimit = 1_048_576
    static let maxReadLimit = 16_777_216
    static let maxWriteBytes = 16_777_216

    static func handle(_ op: String, _ params: PAObject) throws -> PAObject {
        switch op {
        case "file_list": return fileList(params)
        case "file_read": return fileRead(params)
        case "file_write": return fileWrite(params)
        case "file_delete": return fileDelete(params)
        case "config_export": return configExport(params)
        case "config_import": return configImport(params)
        default: throw PAAgentError("unknown op: \(op)")
        }
    }

    // MARK: - Sandbox paths

    static func baseDirectory(locationRaw: String) -> (url: URL?, name: String) {
        let loc = locationRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let fm = FileManager.default
        switch loc {
        case "", "documents", "docs", "document", "files", "file":
            return (fm.urls(for: .documentDirectory, in: .userDomainMask).first, "documents")
        case "app_group", "appgroup", "group", "shared":
            return (fm.containerURL(forSecurityApplicationGroupIdentifier: AppSettings.appGroupID), "app_group")
        case "caches", "cache":
            return (fm.urls(for: .cachesDirectory, in: .userDomainMask).first, "caches")
        case "tmp", "temp", "temporary":
            return (fm.temporaryDirectory, "tmp")
        default:
            return (nil, loc)
        }
    }

    static func resolveSandboxURL(locationRaw: String, relative: String) -> URL? {
        let (baseOpt, _) = baseDirectory(locationRaw: locationRaw)
        guard let base = baseOpt else { return nil }
        return safeURL(base: base, relative: relative)
    }

    /// Resolves `relative` inside `base`, refusing absolute paths, NUL bytes and any escape
    /// (`..`) out of the sandbox root. Returns the sandbox root for an empty relative path.
    static func safeURL(base: URL, relative: String) -> URL? {
        var rel = relative.trimmingCharacters(in: .whitespacesAndNewlines)
        while rel.hasPrefix("./") { rel.removeFirst(2) }
        if rel.hasPrefix("/") { return nil }
        if rel.contains("\0") { return nil }
        let baseStd = base.standardizedFileURL
        if rel.isEmpty { return baseStd }
        let candidate = baseStd.appendingPathComponent(rel).standardizedFileURL
        let basePath = baseStd.path.hasSuffix("/") ? baseStd.path : baseStd.path + "/"
        if candidate.path == baseStd.path { return nil }
        if !candidate.path.hasPrefix(basePath) { return nil }
        return candidate
    }

    private static func fileSize(_ url: URL) -> Int {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.intValue ?? 0
    }

    private static func mtimeMs(_ url: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        if let d = attrs?[.modificationDate] as? Date {
            return PAHttpUtil.msFromDate(d)
        }
        return 0
    }

    private static func locationError(_ op: String, _ raw: String) -> PAObject {
        return [
            "ok": false,
            "op": op,
            "error": "unknown_location: \(raw) (use documents, app_group, caches or tmp)"
        ]
    }

    // MARK: - file_list

    static func fileList(_ params: PAObject) -> PAObject {
        let locationRaw = PAJSON.stringValue(params["location"], "documents")
        let (baseOpt, locName) = baseDirectory(locationRaw: locationRaw)
        guard let base = baseOpt else { return locationError("file_list", locationRaw) }
        let rel = PAJSON.stringValue(params["path"], "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let target = safeURL(base: base, relative: rel) else {
            return ["ok": false, "op": "file_list", "error": "invalid_path: path escapes the \(locName) sandbox"]
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: target.path, isDirectory: &isDir) else {
            return ["ok": false, "op": "file_list", "location": locName, "path": rel, "error": "not_found: \(rel.isEmpty ? "/" : rel)"]
        }
        if !isDir.boolValue {
            return ["ok": false, "op": "file_list", "location": locName, "path": rel, "error": "not_a_directory: \(rel)"]
        }
        let limit = PAHttpUtil.clampInt(PAJSON.intValue(params["limit"], 500), 1, 5000)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]
        let keySet = Set(keys)
        var urls: [URL]
        do {
            urls = try fm.contentsOfDirectory(at: target, includingPropertiesForKeys: keys, options: [])
        } catch {
            return ["ok": false, "op": "file_list", "location": locName, "path": rel, "error": "file_list_failed: \(error.localizedDescription)"]
        }
        urls.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        let total = urls.count
        var entries: PAArray = []
        for u in urls.prefix(limit) {
            let vals = try? u.resourceValues(forKeys: keySet)
            let isDirectory = vals?.isDirectory ?? false
            let isSymlink = vals?.isSymbolicLink ?? false
            let size = isDirectory ? 0 : (vals?.fileSize ?? 0)
            let mtime = vals?.contentModificationDate.map { PAHttpUtil.msFromDate($0) } ?? 0
            let name = u.lastPathComponent
            let childRel = rel.isEmpty ? name : (rel.hasSuffix("/") ? rel + name : rel + "/" + name)
            var e: PAObject = [
                "name": name,
                "path": childRel,
                "type": isDirectory ? "dir" : "file",
                "is_dir": isDirectory,
                "is_symlink": isSymlink,
                "size": size,
                "mtime_ms": mtime
            ]
            if !isDirectory {
                e["mime"] = PAHttpUtil.mimeType(forPath: name)
            }
            entries.append(e)
        }
        return [
            "ok": true,
            "op": "file_list",
            "location": locName,
            "path": rel,
            "absolute_path": target.path,
            "total": total,
            "count": entries.count,
            "limit": limit,
            "truncated": total > entries.count,
            "entries": entries
        ]
    }

    // MARK: - file_read

    static func fileRead(_ params: PAObject) -> PAObject {
        let locationRaw = PAJSON.stringValue(params["location"], "documents")
        let (baseOpt, locName) = baseDirectory(locationRaw: locationRaw)
        guard let base = baseOpt else { return locationError("file_read", locationRaw) }
        let rel = PAJSON.stringValue(params["path"], "").trimmingCharacters(in: .whitespacesAndNewlines)
        if rel.isEmpty {
            return ["ok": false, "op": "file_read", "error": "missing param: path"]
        }
        guard let target = safeURL(base: base, relative: rel) else {
            return ["ok": false, "op": "file_read", "error": "invalid_path: path escapes the \(locName) sandbox"]
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: target.path, isDirectory: &isDir) else {
            return ["ok": false, "op": "file_read", "location": locName, "path": rel, "error": "not_found: \(rel)"]
        }
        if isDir.boolValue {
            return ["ok": false, "op": "file_read", "location": locName, "path": rel, "error": "is_a_directory: \(rel)"]
        }
        let offset = max(0, PAJSON.intValue(params["offset"], 0))
        let maxBytes = PAHttpUtil.clampInt(PAJSON.intValue(params["max_bytes"], defaultReadLimit), 1, maxReadLimit)
        let encoding = PAJSON.stringValue(params["encoding"], "").trimmingCharacters(in: .whitespaces).lowercased()
        let totalSize = fileSize(target)

        var data = Data()
        do {
            let handle = try FileHandle(forReadingFrom: target)
            defer { try? handle.close() }
            if offset > 0 {
                try handle.seek(toOffset: UInt64(offset))
            }
            data = (try handle.read(upToCount: maxBytes)) ?? Data()
        } catch {
            return ["ok": false, "op": "file_read", "location": locName, "path": rel, "error": "file_read_failed: \(error.localizedDescription)"]
        }
        let truncated = (offset + data.count) < totalSize

        var res: PAObject = [
            "ok": true,
            "op": "file_read",
            "location": locName,
            "path": rel,
            "name": target.lastPathComponent,
            "absolute_path": target.path,
            "mime": PAHttpUtil.mimeType(forPath: target.path),
            "bytes": totalSize,
            "returned_bytes": data.count,
            "offset": offset,
            "max_bytes": maxBytes,
            "truncated": truncated,
            "sha256": PAHttpUtil.sha256Hex(data),
            "mtime_ms": mtimeMs(target)
        ]
        if encoding == "base64" {
            res["encoding"] = "base64"
            res["data_base64"] = PAHttpUtil.base64(data)
        } else if let text = String(data: data, encoding: .utf8) {
            res["encoding"] = "utf8"
            res["text"] = text
        } else {
            res["encoding"] = "base64"
            res["binary"] = true
            res["data_base64"] = PAHttpUtil.base64(data)
            res["note"] = "File is not valid UTF-8; returned base64 data instead of text."
        }
        return res
    }

    // MARK: - file_write

    static func fileWrite(_ params: PAObject) -> PAObject {
        let locationRaw = PAJSON.stringValue(params["location"], "documents")
        let (baseOpt, locName) = baseDirectory(locationRaw: locationRaw)
        guard let base = baseOpt else { return locationError("file_write", locationRaw) }
        let rel = PAJSON.stringValue(params["path"], "").trimmingCharacters(in: .whitespacesAndNewlines)
        if rel.isEmpty {
            return ["ok": false, "op": "file_write", "error": "missing param: path"]
        }
        guard let target = safeURL(base: base, relative: rel) else {
            return ["ok": false, "op": "file_write", "error": "invalid_path: path escapes the \(locName) sandbox"]
        }

        let data: Data
        if let b64 = params["data_base64"] as? String {
            guard let decoded = Data(base64Encoded: b64, options: [.ignoreUnknownCharacters]) else {
                return ["ok": false, "op": "file_write", "error": "invalid_base64: data_base64 could not be decoded"]
            }
            data = decoded
        } else if PAJSON.has(params, "text") || PAJSON.has(params, "content") || PAJSON.has(params, "data") {
            let s = PAJSON.stringValue(params["text"], PAJSON.stringValue(params["content"], PAJSON.stringValue(params["data"], "")))
            data = s.data(using: .utf8) ?? Data()
        } else {
            return ["ok": false, "op": "file_write", "error": "missing param: content (text, content, data or data_base64)"]
        }
        if data.count > maxWriteBytes {
            return ["ok": false, "op": "file_write", "error": "content_too_large: max \(maxWriteBytes) bytes"]
        }

        let fm = FileManager.default
        let parent = target.deletingLastPathComponent()
        if !fm.fileExists(atPath: parent.path) {
            do {
                try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: nil)
            } catch {
                return ["ok": false, "op": "file_write", "error": "file_write_failed: could not create directory: \(error.localizedDescription)"]
            }
        }
        let append = PAJSON.boolValue(params["append"], false)
        do {
            if append {
                if !fm.fileExists(atPath: target.path) {
                    fm.createFile(atPath: target.path, contents: nil, attributes: nil)
                }
                let handle = try FileHandle(forWritingTo: target)
                defer { try? handle.close() }
                _ = try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: target, options: [.atomic])
            }
        } catch {
            return ["ok": false, "op": "file_write", "error": "file_write_failed: \(error.localizedDescription)"]
        }

        let total = fileSize(target)
        return [
            "ok": true,
            "op": "file_write",
            "written": true,
            "location": locName,
            "path": rel,
            "absolute_path": target.path,
            "bytes": data.count,
            "written_bytes": data.count,
            "total_bytes": total,
            "appended": append,
            "sha256": PAHttpUtil.sha256Hex(data),
            "mtime_ms": mtimeMs(target)
        ]
    }

    // MARK: - file_delete

    static func fileDelete(_ params: PAObject) -> PAObject {
        let locationRaw = PAJSON.stringValue(params["location"], "documents")
        let (baseOpt, locName) = baseDirectory(locationRaw: locationRaw)
        guard let base = baseOpt else { return locationError("file_delete", locationRaw) }
        let rel = PAJSON.stringValue(params["path"], "").trimmingCharacters(in: .whitespacesAndNewlines)
        if rel.isEmpty {
            return ["ok": false, "op": "file_delete", "error": "missing param: path (the sandbox root cannot be deleted)"]
        }
        guard let target = safeURL(base: base, relative: rel) else {
            return ["ok": false, "op": "file_delete", "error": "invalid_path: path escapes the \(locName) sandbox"]
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: target.path, isDirectory: &isDir) else {
            return ["ok": false, "op": "file_delete", "location": locName, "path": rel, "existed": false, "error": "not_found: \(rel)"]
        }
        let recursive = PAJSON.boolValue(params["recursive"], false)
        let size = isDir.boolValue ? 0 : fileSize(target)
        if isDir.boolValue && !recursive {
            let contents = (try? fm.contentsOfDirectory(atPath: target.path)) ?? []
            if !contents.isEmpty {
                return [
                    "ok": false,
                    "op": "file_delete",
                    "location": locName,
                    "path": rel,
                    "type": "directory",
                    "error": "directory_not_empty: pass recursive:true to delete a directory with \(contents.count) item(s)"
                ]
            }
        }
        do {
            try fm.removeItem(at: target)
        } catch {
            return ["ok": false, "op": "file_delete", "location": locName, "path": rel, "error": "file_delete_failed: \(error.localizedDescription)"]
        }
        return [
            "ok": true,
            "op": "file_delete",
            "deleted": true,
            "existed": true,
            "location": locName,
            "path": rel,
            "type": isDir.boolValue ? "directory" : "file",
            "recursive": recursive,
            "previous_bytes": size,
            "timestamp_ms": PAHttpUtil.nowMs()
        ]
    }

    // MARK: - config_export / config_import

    static func configExport(_ params: PAObject) -> PAObject {
        let redact = !PAJSON.has(params, "redact_secrets") || PAJSON.boolValue(params["redact_secrets"], true)
        var bundle = AppSettings.shared.exportConfig(redactSecrets: redact)
        bundle["ok"] = true
        bundle["op"] = "config_export"
        bundle["redacted"] = redact
        return bundle
    }

    static func configImport(_ params: PAObject) -> PAObject {
        var bundle: PAObject?
        if let b = params["bundle"] as? PAObject {
            bundle = b
        } else if let b = params["config"] as? PAObject {
            bundle = b
        } else if let s = params["bundle"] as? String, let parsed = PAJSON.parse(s) as? PAObject {
            bundle = parsed
        } else if let s = params["config"] as? String, let parsed = PAJSON.parse(s) as? PAObject {
            bundle = parsed
        } else if PAJSON.has(params, "format") {
            bundle = params
        }
        guard let configBundle = bundle else {
            return ["ok": false, "op": "config_import", "error": "missing param: bundle (pixelagent-config JSON object or string)"]
        }
        var sections: [String]? = nil
        if let arr = params["sections"] as? PAArray {
            sections = arr.map { PAJSON.stringValue($0) }
        }
        var res = AppSettings.shared.importConfig(configBundle, sectionFilter: sections)
        res["op"] = "config_import"
        if PAJSON.boolValue(res["ok"], false) {
            AgentCore.shared.notifyConfigChanged()
        }
        return res
    }
}
