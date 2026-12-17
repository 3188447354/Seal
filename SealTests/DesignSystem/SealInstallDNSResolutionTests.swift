import Testing
@testable import Seal

struct SealInstallDNSResolutionTests {
    @Test func numericLoopback() {
        #expect(SealInstallDNSResolution.lookup("127.0.0.1") == .loopback)
        #expect(SealInstallDNSResolution.lookup("::1") == .loopback)
        #expect(SealInstallDNSResolution.lookup("2001:db8::1") == .nonLoopback)
    }

    @Test func syntheticAddressRange() {
        #expect(SealInstallDNSResolution.lookup("198.18.0.36") == .virtualRange)
        #expect(SealInstallDNSResolution.classify(ipv4: 0xc613ffff) == .virtualRange)
        #expect(SealInstallDNSResolution.classify(ipv4: 0xc6140000) == .nonLoopback)
        #expect(SealInstallDNSResolution.classify(ipv4: 0xc611ffff) == .nonLoopback)
    }

    @Test func multipleAnswers() {
        #expect(SealInstallDNSResolution.combined([.loopback, .loopback]) == .loopback)
        #expect(SealInstallDNSResolution.combined([.loopback, .nonLoopback]) == .mixed)
        #expect(SealInstallDNSResolution.combined([.virtualRange, .loopback]) == .mixed)
        #expect(SealInstallDNSResolution.combined([.nonLoopback, .virtualRange]) == .virtualRange)
    }

    @Test func noAnswer() {
        guard case .lookupFailed = SealInstallDNSResolution.combined([]) else {
            Issue.record("No address must not be classified as a successful lookup")
            return
        }
        #expect(SealInstallDNSResolution.lookupFailed(8).diagnostic.contains("getaddrinfo=8"))
        #expect(SealInstallDNSResolution.timeout.summary != SealInstallDNSResolution.nonLoopback.summary)
    }
}
