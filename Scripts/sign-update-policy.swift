#!/usr/bin/env swift
import CryptoKit
import Darwin
import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

do {
    switch arguments.first {
    case "generate" where arguments.count == 2:
        let privateKey = Curve25519.Signing.PrivateKey()
        let url = URL(fileURLWithPath: arguments[1])
        let handle = open(url.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard handle >= 0 else { fail("Cannot create a new private key file.") }
        let file = FileHandle(fileDescriptor: handle, closeOnDealloc: true)
        try file.write(contentsOf: privateKey.rawRepresentation)
        try file.close()
        print(privateKey.publicKey.rawRepresentation.base64EncodedString())
    case "sign" where arguments.count == 4:
        let keyURL = URL(fileURLWithPath: arguments[1])
        let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(contentsOf: keyURL))
        let payload = try Data(contentsOf: URL(fileURLWithPath: arguments[2]))
        guard payload.count <= 65_536, try JSONSerialization.jsonObject(with: payload) is [String: Any] else {
            fail("Policy must be a JSON object of at most 64 KiB.")
        }
        let envelope = [
            "payload": payload.base64EncodedString(),
            "signature": try privateKey.signature(for: payload).base64EncodedString()
        ]
        let encoded = try JSONEncoder().encode(envelope)
        try encoded.write(to: URL(fileURLWithPath: arguments[3]), options: .atomic)
    default:
        fail("Usage: swift Scripts/sign-update-policy.swift generate PRIVATE_KEY | sign PRIVATE_KEY POLICY_JSON OUTPUT_JSON")
    }
} catch {
    fail(error.localizedDescription)
}
