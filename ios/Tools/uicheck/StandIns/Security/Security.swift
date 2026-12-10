//  Security.swift — the Keychain calls of Platform/Keychain.swift.
//  In the SDK the `kSec…` constants are CFString and the dictionaries CFDictionary. Linux has no toll-free
//  bridging, so each constant is declared as the Swift type the app's `as` casts name (README, "Not checked").
@_exported import AppleFoundation

// from memory (iOS 2)
public let kSecClass: String = "class"
public let kSecClassGenericPassword: String = "genp"
public let kSecClassInternetPassword: String = "inet"
public let kSecAttrService: String = "svce"
public let kSecAttrAccount: String = "acct"
public let kSecAttrAccessGroup: String = "agrp"
public let kSecAttrAccessible: String = "pdmn"
public let kSecAttrAccessibleAfterFirstUnlock: String = "ck"
public let kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly: String = "cku"
public let kSecAttrAccessibleWhenUnlocked: String = "ak"
public let kSecAttrAccessibleWhenUnlockedThisDeviceOnly: String = "aku"
public let kSecAttrSynchronizable: String = "sync"
public let kSecValueData: String = "v_Data"
public let kSecReturnData: String = "r_Data"
public let kSecReturnAttributes: String = "r_Attributes"
public let kSecMatchLimit: String = "m_Limit"
public let kSecMatchLimitOne: String = "m_LimitOne"
public let kSecMatchLimitAll: String = "m_LimitAll"

public let errSecSuccess: OSStatus = 0
public let errSecItemNotFound: OSStatus = -25300
public let errSecDuplicateItem: OSStatus = -25299

@discardableResult public func SecItemAdd(_ attributes: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus { fatalError() }
@discardableResult public func SecItemDelete(_ query: CFDictionary) -> OSStatus { fatalError() }
@discardableResult public func SecItemUpdate(_ query: CFDictionary, _ attributesToUpdate: CFDictionary) -> OSStatus { fatalError() }
public func SecItemCopyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus { fatalError() }
