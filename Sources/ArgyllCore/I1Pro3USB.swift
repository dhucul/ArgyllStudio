import Foundation
import IOKit

public enum I1Pro3USB {
    /// Registry IDs distinguish a connection from a later reconnect of the same meter.
    public static func connectionIDs() -> Set<UInt64>? {
        var iterator: io_iterator_t = 0
        guard let matching = IOServiceMatching("IOUSBHostDevice"),
              IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        var ids: Set<UInt64> = []
        while case let device = IOIteratorNext(iterator), device != 0 {
            defer { IOObjectRelease(device) }
            func property(_ key: String) -> Int? {
                IORegistryEntryCreateCFProperty(device, key as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? Int
            }
            guard property("idVendor") == 0x0765, property("idProduct") == 0x6009 else { continue }
            var id: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(device, &id) == KERN_SUCCESS { ids.insert(id) }
        }
        return ids
    }
}
