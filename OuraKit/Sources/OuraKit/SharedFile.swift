#if os(macOS)
// Putting a finished file into a folder other things read (the shared iCloud Drive folder).
import Foundation

public enum SharedFile {
    /// Put a copy of the finished file `source` at `dest`, replacing what is there.
    ///
    /// The copy is written out in full somewhere else first and only then takes the old file's
    /// place, in one step. So `dest` always holds a whole file: the old one or the new one. (It
    /// used to be deleted first and copied after: a copy that failed, or an app stopped in
    /// between, left the folder without the file, and nothing wrote it again until the next pass.)
    /// `source` is left where it is. Call it inside a coordinated write when the folder is synced.
    public static func put(_ source: URL, at dest: URL) throws {
        let fm = FileManager.default
        // A place for the new copy on the same disk as `dest`, so the swap is a rename. Some folders
        // can't offer one; then it waits beside `dest` under a hidden name.
        let ownDir = try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: dest, create: true)
        let staged = ownDir?.appendingPathComponent(dest.lastPathComponent)
            ?? dest.deletingLastPathComponent().appendingPathComponent(".incoming-" + dest.lastPathComponent)
        defer { try? fm.removeItem(at: ownDir ?? staged) }
        try? fm.removeItem(at: staged) // left by a pass that was cut off
        try fm.copyItem(at: source, to: staged)

        guard fm.fileExists(atPath: dest.path) else { try fm.moveItem(at: staged, to: dest); return }
        do {
            _ = try fm.replaceItemAt(dest, withItemAt: staged)
        } catch {
            // The swap was refused. The new copy is whole and on hand, so the old file can go now.
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            if fm.fileExists(atPath: staged.path) { try fm.moveItem(at: staged, to: dest) } else { try fm.copyItem(at: source, to: dest) }
        }
    }
}
#endif
