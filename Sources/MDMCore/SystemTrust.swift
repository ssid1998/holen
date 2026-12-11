import Foundation
import Security

/// The certificates macOS trusts, as a PEM bundle for yt-dlp. yt-dlp ships its own list, so a root that
/// macOS trusts (one added by a VPN, HTTPS-filtering app, or network filter) would otherwise fail there
/// while the same site loads fine in the browser. Certificate checks stay on; only the list changes.
public enum SystemTrust {
    public static func pemBundle() -> String {
        var certificates: [SecCertificate] = []
        var anchors: CFArray?
        if SecTrustCopyAnchorCertificates(&anchors) == errSecSuccess, let anchors = anchors as? [SecCertificate] {
            certificates += anchors
        }
        for domain in [SecTrustSettingsDomain.admin, .user] {
            var list: CFArray?
            guard SecTrustSettingsCopyCertificates(domain, &list) == errSecSuccess, let list = list as? [SecCertificate] else { continue }
            certificates += list.filter { isTrustedRoot($0, domain: domain) }
        }
        return certificates.map(pem).joined()
    }

    /// Trust settings are a list of rules; an empty list means "always trust". A rule without a result
    /// also defaults to trusting as a root. Denied or unspecified certificates are left out.
    static func isTrustedRoot(_ certificate: SecCertificate, domain: SecTrustSettingsDomain) -> Bool {
        var settings: CFArray?
        guard SecTrustSettingsCopyTrustSettings(certificate, domain, &settings) == errSecSuccess else { return false }
        let rules = (settings as? [[String: Any]]) ?? []
        if rules.isEmpty { return true }
        return rules.contains { rule in
            let result = (rule[kSecTrustSettingsResult as String] as? NSNumber)?.uint32Value ?? SecTrustSettingsResult.trustRoot.rawValue
            return result == SecTrustSettingsResult.trustRoot.rawValue || result == SecTrustSettingsResult.trustAsRoot.rawValue
        }
    }

    static func pem(_ certificate: SecCertificate) -> String {
        let base64 = (SecCertificateCopyData(certificate) as Data).base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN CERTIFICATE-----\n\(base64)\n-----END CERTIFICATE-----\n"
    }
}
