// Talking to a helper on the home network (port 4792), whose certificate is its own: nobody vouches for it, so the
// iPhone keeps its fingerprint from pairing and talks to nothing else at that address. Foundation, Security and
// CryptoKit only, as the rest of Shared/.

import CryptoKit
import Foundation
import Security

/// The SHA-256 of a certificate, in hexadecimal: what pairing keeps, and what a helper's status gives as `lan.fingerprint`.
nonisolated func fingerprint(_ certificate: SecCertificate) -> String {
    SHA256.hash(data: SecCertificateCopyData(certificate) as Data).map { String(format: "%02x", $0) }.joined()
}

/// Checks the certificate a helper shows against the one kept for it; or, with none kept, takes the first it sees and
/// keeps its fingerprint, which pairing does and which only the six digits then prove.
nonisolated final class PinCheck: NSObject, URLSessionDelegate, @unchecked Sendable {
    let pin: String?
    private let lock = NSLock()
    private var seen: String?
    var learned: String? { lock.withLock { seen } }

    init(pin: String?) { self.pin = pin }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
        guard let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else { return (.cancelAuthenticationChallenge, nil) }
        let shown = fingerprint(leaf)
        if let pin {
            return shown == pin ? (.useCredential, URLCredential(trust: trust)) : (.cancelAuthenticationChallenge, nil)
        }
        lock.withLock { seen = shown }
        return (.useCredential, URLCredential(trust: trust))
    }
}

/// A session that talks only to the helper whose certificate has `pin`, or, with nil, learns the first one it meets.
/// Straight to it, with no proxy and no cache, as `directSession`.
nonisolated func pinnedSession(_ check: PinCheck) -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.connectionProxyDictionary = [:]
    configuration.urlCache = nil
    return URLSession(configuration: configuration, delegate: check, delegateQueue: nil)
}

/// The helpers this iPhone talks to on their home network's port, by each address and port they answer at there, with
/// the fingerprint each must show: those it paired with, and those added by Tailscale whose answers gave their home
/// address and certificate. A request to one goes through a session that checks it (`helperSession`). Kept up to date by
/// the app as its list changes.
nonisolated final class Pins: @unchecked Sendable {
    static let shared = Pins()
    private let lock = NSLock()
    private var pins: [String: String] = [:]            // "192.168.1.20:4792": fingerprint
    private var sessions: [String: URLSession] = [:]    // by fingerprint

    func set(_ pins: [String: String]) {
        lock.withLock { self.pins = pins }
    }

    /// The fingerprint `url`'s helper must show, when it is one of them, else nil.
    func pin(for url: URL) -> String? {
        guard url.scheme == "https", let host = url.host(), let port = url.port else { return nil }
        return lock.withLock { pins["\(host):\(port)"] }
    }

    /// A session straight to the helper that shows `pin`, one for each.
    func session(pin: String) -> URLSession {
        lock.withLock {
            if let session = sessions[pin] { return session }
            let session = pinnedSession(PinCheck(pin: pin))
            sessions[pin] = session
            return session
        }
    }
}
