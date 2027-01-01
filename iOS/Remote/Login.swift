// How the iPhone signs in to a Mac for its terminal, its files and its screen: the Mac's own account, this iPhone's
// key, and the SSH identity each Mac showed the first time, all kept on this iPhone alone.
//
// Terminal and Files go over SSH (Remote Login), Screen Sharing over the Mac's own screen sharing service, both straight
// to the address the Mac was added by. That address is on the tailnet, which already encrypts the traffic, as it does
// the helper's. Nothing here goes through Fleet's helper: a Mac whose helper has stopped can still be reached.

import CryptoKit
import Foundation
import NIOSSH
import UIKit

/// A Mac's account as typed on this iPhone, and the ports its services answer on.
nonisolated struct Login: Codable, Equatable, Sendable {
    var user: String
    var password: String = ""
    var sshPort = 22
    var screenPort = 5900
}

/// Each Mac's login, by the address it was added by, in this iPhone's Keychain: in no backup, on no other device.
enum Logins {
    private static let service = "com.chetangoel.fleet.login"

    static func load(_ mac: String) -> Login? {
        var found: CFTypeRef?
        let query = item(mac).merging([kSecReturnData as String: true]) { $1 }
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
        return try? JSONDecoder().decode(Login.self, from: data)
    }

    static func save(_ login: Login?, for mac: String) {
        SecItemDelete(item(mac) as CFDictionary)
        guard let login, let data = try? JSONEncoder().encode(login) else { return }
        SecItemAdd(item(mac).merging([kSecValueData as String: data,
                                      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 } as CFDictionary, nil)
    }

    /// Forgets every login kept, for a UI test that must start with none (`-forgetLogins YES`): the simulator's Keychain
    /// outlives each test, and a login one test saved for 127.0.0.1 was taken by the next as its own.
    static func forgetAll() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary)
    }

    /// The user name last typed for any Mac, offered for the next one: the same person's Macs often share it.
    static var lastUser: String? {
        get { UserDefaults.standard.string(forKey: "lastUser") }
        set { UserDefaults.standard.set(newValue, forKey: "lastUser") }
    }

    private static func item(_ mac: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: mac.lowercased()]
    }
}

/// This iPhone's own SSH key, made the first time it is asked for. Where the iPhone has a Secure Enclave the key is made
/// in it and never leaves it; the Keychain keeps only the enclave's handle to it. Elsewhere it is an
/// Ed25519 key kept in the Keychain. Either way a Mac that lists the public key in ~/.ssh/authorized_keys lets Terminal
/// and Files in without the password.
enum PhoneKey {
    private static let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                              kSecAttrService as String: "com.chetangoel.fleet.ssh-key"]

    /// The key, made and kept on first use. Nil only if the Keychain refuses to keep it.
    static func key() -> NIOSSHPrivateKey? {
        if let stored = stored() { return stored }
        let made: Data
        if SecureEnclave.isAvailable, let key = try? SecureEnclave.P256.Signing.PrivateKey() {
            made = Data("enclave:".utf8) + key.dataRepresentation
        } else {
            made = Data("ed25519:".utf8) + Curve25519.Signing.PrivateKey().rawRepresentation
        }
        let status = SecItemAdd(item.merging([kSecValueData as String: made,
                                              kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 } as CFDictionary, nil)
        return status == errSecSuccess ? stored() : nil
    }

    /// The public half as a line for authorized_keys, with a comment that says whose it is: "ecdsa-sha2-nistp256 AAAA…
    /// Fleet on iPhone".
    static var publicLine: String? {
        publicKey.map { $0 + " Fleet on \(UIDevice.current.model)" }
    }

    /// The public half as "type base64", as a Mac's helper is asked to let it in.
    static var publicKey: String? {
        key().map { String(openSSHPublicKey: $0.publicKey) }
    }

    private static func stored() -> NIOSSHPrivateKey? {
        var found: CFTypeRef?
        guard SecItemCopyMatching(item.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &found) == errSecSuccess,
              let data = found as? Data else { return nil }
        if data.starts(with: Data("enclave:".utf8)) {
            return (try? SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: data.dropFirst(8))).map { NIOSSHPrivateKey(secureEnclaveP256Key: $0) }
        }
        if data.starts(with: Data("ed25519:".utf8)) {
            return (try? Curve25519.Signing.PrivateKey(rawRepresentation: data.dropFirst(8))).map { NIOSSHPrivateKey(ed25519Key: $0) }
        }
        return nil
    }
}

/// The SSH identity each Mac showed the first time this iPhone connected, by address and port, which every later
/// connection must show again. One that differs is refused: the Mac was reinstalled, or something else answers at its
/// address. Its public key only, so not secret: kept with the app's settings.
enum KnownHosts {
    static func key(for host: String, port: Int) -> String? {
        all[entry(host, port)]
    }

    static func trust(_ key: String?, for host: String, port: Int) {
        var all = all
        all[entry(host, port)] = key
        UserDefaults.standard.set(all, forKey: "hostKeys")
    }

    private static var all: [String: String] {
        UserDefaults.standard.dictionary(forKey: "hostKeys") as? [String: String] ?? [:]
    }

    private static func entry(_ host: String, _ port: Int) -> String {
        port == 22 ? host.lowercased() : "[\(host.lowercased())]:\(port)"
    }
}

/// A host key's fingerprint as `ssh-keygen -lf` prints it, so it can be checked against the Mac's own:
/// "SHA256:" and the base64 of the SHA-256 of the key, without its padding.
nonisolated func fingerprint(_ openSSHKey: String) -> String {
    let parts = openSSHKey.split(separator: " ")
    guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else { return openSSHKey }
    let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
    return "SHA256:" + digest.trimmingCharacters(in: CharacterSet(charactersIn: "="))
}
