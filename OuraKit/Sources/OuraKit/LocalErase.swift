import Darwin
import Foundation

extension Store {
    /// On upgrade, discard the retired log without reading it.
    public func discardLegacyDiagnostics() throws {
        try Self.removeLocalFile(url.deletingLastPathComponent().appendingPathComponent("diagnostics.log"))
    }

    #if os(iOS)
    /// Only after owner verification and the committed database erase. Use
    /// container URLs supplied by iOS. Never follow a legacy folder bookmark.
    public func finishLocalErase() throws {
        let fm = FileManager.default
        try finishLocalErase(widget: WidgetSnapshot.fileURL,
                             documents: fm.urls(for: .documentDirectory, in: .userDomainMask).first,
                             temporary: fm.temporaryDirectory, eraseKeys: KeyStore.eraseRingKeys)
    }
    #endif

    /// A pending marker survives any failed step, including loss of access to
    /// the widget container. The only callers outside iOS use disposable paths
    /// and a fake key store in tests.
    func finishLocalErase(widget: URL?, documents: URL?, temporary: URL,
                          eraseKeys: () throws -> Void) throws {
        guard !readOnly, try needsEraseRetry(), let widget, let documents else {
            throw OuraError("Unable to verify all local storage for erasure.")
        }
        try Self.removeLocalFile(widget)
        try discardLegacyDiagnostics()
        try Self.removeLocalFile(documents.appendingPathComponent("ring.key"))
        for database in ["import.db", "import-failed.db"] {
            for suffix in ["", "-wal", "-shm", "-journal"] {
                try Self.removeLocalFile(documents.appendingPathComponent(database + suffix))
            }
        }
        let staged = #"^(?:activity|ring-\d{4}-\d{2}-\d{2}|import[^/]*)\.db(?:-wal|-shm|-journal)?\z"#
        for file in try FileManager.default.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil) {
            let name = file.lastPathComponent
            if ["diagnostics.txt", "calibration.json"].contains(name)
                || name.range(of: staged, options: .regularExpression) != nil {
                try Self.removeLocalFile(file)
            }
        }
        // SQLite and Keychain cannot commit atomically. Keys go last and
        // are safe to remove again if the final marker write is interrupted.
        try eraseKeys()
        try setLocal(nil as Bool?, for: "erasePending")
    }

    /// A legacy filename could now be a directory or a symbolic link.
    /// unlink removes a single entry without following a link or descending
    /// into a directory. Missing files are expected during recovery.
    static func removeLocalFile(_ file: URL) throws {
        let removed = file.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return Darwin.unlink(path) == 0 || errno == ENOENT
        }
        guard removed else { throw OuraError("Couldn’t remove a local Ring file.") }
    }
}
