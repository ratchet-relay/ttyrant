// Stands in for macOS's module of that name on Linux, so that the SQL Server driver and its
// tests build there unchanged. What Glibc declares with another type is declared here as macOS does.
@_exported import Glibc

public let SOCK_STREAM = Int32(Glibc.SOCK_STREAM.rawValue)
public let SHUT_RDWR = Int32(Glibc.SHUT_RDWR)
public let MSG_WAITALL = Int32(Glibc.MSG_WAITALL)

public func clock_gettime_nsec_np(_ clock: clockid_t) -> UInt64 {
    var time = timespec()
    clock_gettime(clock, &time)
    return UInt64(time.tv_sec) * 1_000_000_000 + UInt64(time.tv_nsec)
}
