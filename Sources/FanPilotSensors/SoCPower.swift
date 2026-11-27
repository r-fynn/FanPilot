import Darwin
import Foundation

/// Average power of the SoC rails over one interval, from IOReport "Energy Model" counters.
public struct SoCPowerSample: Equatable, Sendable {
    public var cpuW: Double
    public var gpuW: Double
    public var aneW: Double
    public var dramW: Double
    public var socW: Double { cpuW + gpuW + aneW + dramW }
    public var intervalS: Double

    public init(cpuW: Double, gpuW: Double, aneW: Double, dramW: Double, intervalS: Double) {
        self.cpuW = cpuW
        self.gpuW = gpuW
        self.aneW = aneW
        self.dramW = dramW
        self.intervalS = intervalS
    }

    /// Energy deltas by channel name and unit label to watts. Only the aggregate channels
    /// `CPU Energy`, `GPU`, `ANE` and `DRAM` count; `GPU Energy` duplicates `GPU` and the many
    /// per-core detail channels would double count. Channels with an unknown unit are skipped.
    public static func from(channels: [(name: String, unit: String, value: Int64)],
                            intervalS: Double) -> SoCPowerSample? {
        guard intervalS > 0, intervalS.isFinite else { return nil }
        var sample = SoCPowerSample(cpuW: 0, gpuW: 0, aneW: 0, dramW: 0, intervalS: intervalS)
        for channel in channels {
            let scale: Double
            switch channel.unit {
            case "mJ": scale = 1e-3
            case "uJ": scale = 1e-6
            case "nJ": scale = 1e-9
            default: continue
            }
            let watts = Double(channel.value) * scale / intervalS
            switch channel.name {
            case "CPU Energy": sample.cpuW += watts
            case "GPU": sample.gpuW += watts
            case "ANE": sample.aneW += watts
            case "DRAM": sample.dramW += watts
            default: break
            }
        }
        return sample
    }
}

/// Reads SoC power through the private IOReport API (resolved with dlopen/dlsym; no root needed).
public final class SoCPowerReader: @unchecked Sendable {
    private typealias CopyGroupFn = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFMutableDictionary>?
    private typealias SubscribeFn = @convention(c) (UnsafeMutableRawPointer?, CFMutableDictionary,
                                                    UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>?,
                                                    UInt64, CFTypeRef?) -> UnsafeMutableRawPointer?
    private typealias SamplesFn = @convention(c) (UnsafeMutableRawPointer, CFMutableDictionary?, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias DeltaFn = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias NameFn = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias IntFn = @convention(c) (CFDictionary, Int32) -> Int64

    private let createSamples: SamplesFn
    private let createDelta: DeltaFn
    private let channelName: NameFn
    private let unitLabel: NameFn
    private let integerValue: IntFn

    private let subscription: UnsafeMutableRawPointer
    private let subscribed: CFMutableDictionary
    private let lock = NSLock()
    private var previous: CFDictionary?
    private var previousTime: UInt64 = 0

    /// nil if IOReport or the Energy Model group is unavailable on this Mac.
    public init?() {
        guard let handle = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW),
              let copyGroup = dlsym(handle, "IOReportCopyChannelsInGroup"),
              let subscribe = dlsym(handle, "IOReportCreateSubscription"),
              let samples = dlsym(handle, "IOReportCreateSamples"),
              let delta = dlsym(handle, "IOReportCreateSamplesDelta"),
              let nameSym = dlsym(handle, "IOReportChannelGetChannelName"),
              let unitSym = dlsym(handle, "IOReportChannelGetUnitLabel"),
              let intSym = dlsym(handle, "IOReportSimpleGetIntegerValue")
        else { return nil }

        let copyGroupFn = unsafeBitCast(copyGroup, to: CopyGroupFn.self)
        let subscribeFn = unsafeBitCast(subscribe, to: SubscribeFn.self)
        createSamples = unsafeBitCast(samples, to: SamplesFn.self)
        createDelta = unsafeBitCast(delta, to: DeltaFn.self)
        channelName = unsafeBitCast(nameSym, to: NameFn.self)
        unitLabel = unsafeBitCast(unitSym, to: NameFn.self)
        integerValue = unsafeBitCast(intSym, to: IntFn.self)

        guard let channels = copyGroupFn("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue() else { return nil }
        var subbedOut: Unmanaged<CFMutableDictionary>?
        guard let sub = subscribeFn(nil, channels, &subbedOut, 0, nil), let subbed = subbedOut?.takeRetainedValue() else {
            return nil
        }
        subscription = sub
        subscribed = subbed
    }

    deinit {
        // The subscription is a Create-rule CF object; the dictionaries and samples release via ARC.
        Unmanaged<AnyObject>.fromOpaque(subscription).release()
    }

    /// Energy since the previous call divided by the elapsed time (monotonic clock).
    /// The first call only primes the reader and returns nil.
    public func sample() -> SoCPowerSample? {
        lock.lock()
        defer { lock.unlock() }
        guard let current = createSamples(subscription, subscribed, nil)?.takeRetainedValue() else { return nil }
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let before = previous
        let beforeTime = previousTime
        previous = current
        previousTime = now
        guard let before, now > beforeTime else { return nil }
        guard let diff = createDelta(before, current, nil)?.takeRetainedValue() else { return nil }
        let key = "IOReportChannels" as CFString
        guard let raw = CFDictionaryGetValue(diff, Unmanaged.passUnretained(key).toOpaque()) else { return nil }
        let list = Unmanaged<CFArray>.fromOpaque(raw).takeUnretainedValue()
        var channels: [(name: String, unit: String, value: Int64)] = []
        for index in 0..<CFArrayGetCount(list) {
            guard let item = CFArrayGetValueAtIndex(list, index) else { continue }
            let channel = Unmanaged<CFDictionary>.fromOpaque(item).takeUnretainedValue()
            guard let name = channelName(channel)?.takeUnretainedValue(),
                  let unit = unitLabel(channel)?.takeUnretainedValue() else { continue }
            channels.append((name as String, unit as String, integerValue(channel, 0)))
        }
        return SoCPowerSample.from(channels: channels, intervalS: Double(now - beforeTime) / 1e9)
    }
}
