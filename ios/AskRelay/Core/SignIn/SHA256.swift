//  SHA256.swift — SHA-256 in plain Swift, with hex and base64url. The same code runs on the phone
//  and in the Linux tests (there is no CryptoKit there). A sign-in hashes two short strings.

import Foundation

/// SHA-256, step by step as FIPS 180-4 writes it.
enum SHA256 {
    /// The 64 round constants of the standard.
    private static let k: [UInt32] = [
        0x428a_2f98, 0x7137_4491, 0xb5c0_fbcf, 0xe9b5_dba5, 0x3956_c25b, 0x59f1_11f1, 0x923f_82a4, 0xab1c_5ed5,
        0xd807_aa98, 0x1283_5b01, 0x2431_85be, 0x550c_7dc3, 0x72be_5d74, 0x80de_b1fe, 0x9bdc_06a7, 0xc19b_f174,
        0xe49b_69c1, 0xefbe_4786, 0x0fc1_9dc6, 0x240c_a1cc, 0x2de9_2c6f, 0x4a74_84aa, 0x5cb0_a9dc, 0x76f9_88da,
        0x983e_5152, 0xa831_c66d, 0xb003_27c8, 0xbf59_7fc7, 0xc6e0_0bf3, 0xd5a7_9147, 0x06ca_6351, 0x1429_2967,
        0x27b7_0a85, 0x2e1b_2138, 0x4d2c_6dfc, 0x5338_0d13, 0x650a_7354, 0x766a_0abb, 0x81c2_c92e, 0x9272_2c85,
        0xa2bf_e8a1, 0xa81a_664b, 0xc24b_8b70, 0xc76c_51a3, 0xd192_e819, 0xd699_0624, 0xf40e_3585, 0x106a_a070,
        0x19a4_c116, 0x1e37_6c08, 0x2748_774c, 0x34b0_bcb5, 0x391c_0cb3, 0x4ed8_aa4a, 0x5b9c_ca4f, 0x682e_6ff3,
        0x748f_82ee, 0x78a5_636f, 0x84c8_7814, 0x8cc7_0208, 0x90be_fffa, 0xa450_6ceb, 0xbef9_a3f7, 0xc671_78f2,
    ]

    /// Hashes a message.
    ///
    /// `SignInSupport.pkceChallenge` writes the result in base64url, `SignInSupport.nonceHash` in hex. Both are called
    /// on the main actor, where the screens live, and the texts of a sign-in are so short that no screen waits for it.
    /// The Python relay hashes the same texts with Python's own library, in `pkce_ok` and `nonce_hash`. One wrong bit
    /// here, and every sign-in with Apple, Google or the relay's page would be refused.
    ///
    /// - Parameter message: `some Sequence<UInt8>`, held in memory as a whole.
    /// - Returns: `[UInt8]`, the 32 bytes of the digest.
    static func digest(_ message: some Sequence<UInt8>) -> [UInt8] {
        // Padding: 0x80, zeros up to 56 bytes modulo 64, then the length in bits on 8 bytes, big-endian.
        var bytes = Array(message)
        let bits = UInt64(bytes.count) * 8
        bytes.append(0x80)
        bytes.append(contentsOf: [UInt8](repeating: 0, count: (119 - Int(bits / 8 % 64)) % 64))
        bytes.append(contentsOf: (0..<8).map { UInt8(truncatingIfNeeded: bits >> (56 - 8 * UInt64($0))) })

        var h: [UInt32] = [
            0x6a09_e667, 0xbb67_ae85, 0x3c6e_f372, 0xa54f_f53a, 0x510e_527f, 0x9b05_688c, 0x1f83_d9ab, 0x5be0_cd19,
        ]
        var w = [UInt32](repeating: 0, count: 64)
        /// Rotates a word to the right.
        ///
        /// Two of the loops in `digest` call it: one spreads the 16 words of a block over 64, the other mixes them into
        /// the result. A plain shift would lose the bits that fall out on the right; here they come back in on the
        /// left. Nothing else in the app needs it, which is why it stands inside `digest`.
        ///
        /// - Parameters:
        ///   - x: `UInt32`
        ///   - n: `UInt32`, bits, 1 to 31.
        /// - Returns: `UInt32`
        func rotated(_ x: UInt32, _ n: UInt32) -> UInt32 { x >> n | x << (32 - n) }
        for block in stride(from: 0, to: bytes.count, by: 64) {
            for i in 0..<16 {
                let at = block + i * 4
                w[i] =
                    UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 | UInt32(bytes[at + 2]) << 8
                    | UInt32(bytes[at + 3])
            }
            for i in 16..<64 {
                let s0 = rotated(w[i - 15], 7) ^ rotated(w[i - 15], 18) ^ w[i - 15] >> 3
                let s1 = rotated(w[i - 2], 17) ^ rotated(w[i - 2], 19) ^ w[i - 2] >> 10
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var (a, b, c, d, e, f, g, last) = (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7])
            for i in 0..<64 {
                let s1 = rotated(e, 6) ^ rotated(e, 11) ^ rotated(e, 25)
                let t1 = last &+ s1 &+ (e & f ^ ~e & g) &+ k[i] &+ w[i]
                let s0 = rotated(a, 2) ^ rotated(a, 13) ^ rotated(a, 22)
                let t2 = s0 &+ (a & b ^ a & c ^ b & c)
                (last, g, f, e, d, c, b, a) = (g, f, e, d &+ t1, c, b, a, t1 &+ t2)
            }
            for (i, value) in [a, b, c, d, e, f, g, last].enumerated() { h[i] = h[i] &+ value }
        }
        return h.flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> (24 - 8 * UInt32($0))) } }
    }
}

extension Sequence where Element == UInt8 {
    /// Lowercase hexadecimal, two characters per byte.
    ///
    /// `SignInSupport.nonceHash` ends with it. Apple and Google write this text into their token, and the relay
    /// compares it with its own hash letter by letter, so capital letters would not do.
    var hex: String {
        let digits = Array("0123456789abcdef")
        return String(flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] })
    }

    /// Base64 with the URL alphabet and no padding (RFC 4648 §5): what PKCE and the relay's codes use.
    ///
    /// `SignInSupport.randomToken` writes its random bytes with it, and `SignInSupport.pkceChallenge` the hash of a
    /// verifier. A `state` and a challenge travel in the address of a web page, where some characters of plain base64
    /// have a meaning of their own.
    var base64URL: String {
        Data(self).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
