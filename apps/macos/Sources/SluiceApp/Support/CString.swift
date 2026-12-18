import Foundation

extension String {
    /// The text of a NUL-terminated C buffer (`proc_pidpath`, `sysctlbyname`, `inet_ntop`).
    init(cBuffer buffer: [CChar]) {
        self.init(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
