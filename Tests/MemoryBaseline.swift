// Ordinary Swift value types and arrays, no Foundation, UI, concurrency, or power writes.
import Darwin

struct Sampler {
    private var hardware = ff_hardware_current()
    private var temperatures = [Double](repeating: .nan, count: 20)
    private var power = ff_power()
    private var error = [CChar](repeating: 0, count: 512)
    private(set) var validSamples = 0
    private(set) var validProfiles = 0
    private(set) var hottest: Double?

    mutating func sample(refreshProfiles: Bool) {
        ff_temperatures(&hardware, &temperatures)
        hottest = temperatures.lazy.filter { $0.isFinite }.max()
        if hottest != nil { validSamples += 1 }
        if refreshProfiles && ff_power_read(&power, false, &error) { validProfiles += 1 }
    }
}

sleep(5)
var sampler = Sampler()
for sample in 0..<5 {
    sampler.sample(refreshProfiles: sample == 0 || sample == 4)
    sleep(10)
}
ff_smc_close()
var usage = rusage()
getrusage(RUSAGE_SELF, &usage)
let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
    + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
print("valid_samples=\(sampler.validSamples) profiles=\(sampler.validProfiles) hottest=\(sampler.hottest ?? .nan) cpu_seconds=\(cpu)")
exit(sampler.validSamples == 5 && sampler.validProfiles == 2 ? 0 : 1)
