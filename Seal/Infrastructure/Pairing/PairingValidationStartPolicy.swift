enum PairingValidationStartPolicy {
    /// First pairing requires Wi-Fi and an existing loopback interface.
    /// The device connection itself is verified separately.
    static func shouldStartAutomatically(wifiAvailable: Bool, loopbackAvailable: Bool) -> Bool {
        wifiAvailable && loopbackAvailable
    }
}
