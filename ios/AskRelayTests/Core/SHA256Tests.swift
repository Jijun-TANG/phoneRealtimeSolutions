//  SHA256Tests.swift — the plain-Swift SHA-256 against the NIST vectors, and the two text encodings.

import Foundation
import Testing
@testable import AskRelay

struct SHA256Tests {
    private func hash(_ text: String) -> String {
        SHA256.digest(text.utf8).hex
    }

    @Test func nistVectors() {
        // FIPS 180-4 examples: the empty message, one block, two blocks (448 and 896 bits).
        #expect(hash("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(hash("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(hash("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")
            == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        #expect(hash("abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu")
            == "cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1")
    }

    @Test func oneMillionTimesTheLetterA() {
        #expect(SHA256.digest([UInt8](repeating: 0x61, count: 1_000_000)).hex
            == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }

    @Test(arguments: [
        (55, "463eb28e72f82e0a96c0a4cc53690c571281131f672aa229e0d45ae59b598b59"),  // the longest one-block message
        (56, "da2ae4d6b36748f2a318f23e7ab1dfdf45acdc9d049bd80e59de82a60895f562"),  // the padding spills into a second block
        (57, "2fe741af801cc238602ac0ec6a7b0c3a8a87c7fc7d7f02a3fe03d1c12eac4d8f"),
        (63, "29af2686fd53374a36b0846694cc342177e428d1647515f078784d69cdb9e488"),
        (64, "fdeab9acf3710362bd2658cdc9a29e8f9c757fcf9811603a8c447cd1d9151108"),
        (65, "4bfd2c8b6f1eec7a2afeb48b934ee4b2694182027e6d0fc075074f2fabb31781"),
        (119, "da18797ed7c3a777f0847f429724a2d8cd5138e6ed2895c3fa1a6d39d18f7ec6"),
        (120, "f52b23db1fbb6ded89ef42a23ce0c8922c45f25c50b568a93bf1c075420bbb7c"),
        (128, "471fb943aa23c511f6f72f8d1652d9c880cfa392ad80503120547703e56a2be5"),
    ])
    func paddingAtEveryBlockEdge(length: Int, expected: String) {
        // The bytes 0, 1, 2, …: the expected values come from Python's hashlib.
        #expect(SHA256.digest((0..<length).map { UInt8($0) }).hex == expected)
    }

    @Test func digestTakesAnySequenceOfBytes() {
        let expected = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        #expect(SHA256.digest(Data("abc".utf8)).hex == expected)
        #expect(SHA256.digest([0x61, 0x62, 0x63]).hex == expected)
        #expect(SHA256.digest("abc".utf8).count == 32)
    }

    @Test func hexIsLowercaseWithTwoCharactersPerByte() {
        #expect([UInt8]([0x00, 0x0f, 0xa0, 0xff]).hex == "000fa0ff")
        #expect([UInt8]().hex == "")
    }

    @Test func base64URLHasNoPaddingAndTheURLAlphabet() {
        #expect([UInt8]([0xfb, 0xff]).base64URL == "-_8")  // "+/8=" in plain base64
        #expect([UInt8]([0xfb, 0xff, 0xfe]).base64URL == "-__-")
        #expect(Data("f".utf8).base64URL == "Zg")
        #expect([UInt8]().base64URL == "")
    }
}
