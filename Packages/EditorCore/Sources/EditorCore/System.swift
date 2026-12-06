import Darwin

public enum MemoryStats {
    /// `phys_footprint` of this process in bytes (what Activity Monitor and `footprint` report), PLAN 7.
    public static func physFootprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint) : -1
    }
}

public enum FileClone {
    /// APFS-clones `source` to `destination` (PLAN 3.2). Instant and space-free on the same APFS volume;
    /// throws EXDEV/ENOTSUP otherwise, and the caller falls back to mapping the original.
    public static func clone(_ source: String, to destination: String) throws(SystemError) {
        guard clonefile(source, destination, UInt32(CLONE_NOFOLLOW)) == 0 else { throw SystemError.current }
    }
}
