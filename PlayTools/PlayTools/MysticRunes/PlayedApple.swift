//
//  PlayWeRuinedIt.swift
//  PlayTools
//
//  Created by Venti on 16/01/2023.
//

import Foundation
import Security

// Implementation for PlayKeychain
// World's Most Advanced Keychain Replacement Solution:tm:
// This is a joke, don't take it seriously

public final class PlayKeychain: NSObject, @unchecked Sendable {
    static let shared = PlayKeychain()
    private static let playChainDB = PlayKeychainDB.shared

    @objc public static func setDefaultAccessGroup(_ group: String?) {
        playChainDB.setDefaultAccessGroup(group)
    }

    @objc public static func debugLogger(_ logContent: String) {
        if PlaySettings.shared.playChainDebugging {
            NSLog("PC-DEBUG: \(logContent)")
        }
    }

    private static func flag(_ dictionary: NSDictionary, _ key: CFString) -> Bool {
        let value = dictionary[key as String]
        if let value = value as? Bool {
            return value
        }
        if let value = value as? NSNumber {
            return value.boolValue
        }
        return false
    }
    // Emulates SecItemAdd, SecItemUpdate, SecItemDelete and SecItemCopyMatching
    // Store the entire dictionary as a plist
    // SecItemAdd(CFDictionaryRef attributes, CFTypeRef *result)
    private static func isPasswordClass(_ classType: String?) -> Bool {
        classType == (kSecClassGenericPassword as String) || classType == (kSecClassInternetPassword as String)
    }

    @objc static public func add(_ attributes: NSDictionary,
                                 result: UnsafeMutableRawPointer?) -> OSStatus {
        let wantsRef = flag(attributes, kSecReturnRef)
        if wantsRef, isPasswordClass(attributes[kSecClass as String] as? String) {
            return errSecParam
        }

        let (status, insertedDict) = playChainDB.insertWithStatus(attributes)
        guard status == errSecSuccess, let keychainDict = insertedDict else {
            debugLogger("Failed to write keychain file (status: \(status))")
            return status
        }
        debugLogger("Wrote keychain item to db")

        let wantsReturn =
            flag(attributes, kSecReturnAttributes) ||
            flag(attributes, kSecReturnData) ||
            wantsRef ||
            flag(attributes, kSecReturnPersistentRef)

        guard wantsReturn, let result else {
            return errSecSuccess
        }

        var outRef: Unmanaged<CFTypeRef>?
        let resStatus = buildSingleResult(attributes, keychainDict: keychainDict, result: &outRef)
        if let outRef {
            storeRetained(outRef, into: result)
        }
        return resStatus
    }

    private struct ResultReturnFlags {
        let attributes: Bool
        let data: Bool
        let ref: Bool
        let persistentRef: Bool
    }

    private static func storeRetained<T: AnyObject>(
        _ unmanaged: Unmanaged<T>,
        into rawOut: UnsafeMutableRawPointer?
    ) {
        if let rawOut {
            rawOut.storeBytes(of: unmanaged.toOpaque(), as: UnsafeMutableRawPointer?.self)
        } else {
            _ = unmanaged.takeRetainedValue()
        }
    }

    private static func makeCFError(status: OSStatus) -> Unmanaged<CFError>? {
        guard let err = CFErrorCreate(kCFAllocatorDefault, kCFErrorDomainOSStatus, CFIndex(status), nil) else {
            return nil
        }
        return Unmanaged.passRetained(err)
    }

    private static func isSecureEnclavePrivateKeyItem(_ item: NSDictionary) -> Bool {
        guard (item[PlayKeychainDB.internalTokenIDColumn] as? String) == (kSecAttrTokenIDSecureEnclave as String) else {
            return false
        }
        let keyClass = (item[kSecAttrKeyClass] as? String) ?? (item["kcls"] as? String)
        return keyClass != (kSecAttrKeyClassPublic as String)
    }

    private static func makeResultDictionary(
        from item: NSDictionary,
        queryClassType: String,
        flags: ResultReturnFlags
    ) -> NSMutableDictionary {
        let dict = flags.attributes ? NSMutableDictionary(dictionary: item) : NSMutableDictionary()
        dict.removeObject(forKey: PlayKeychainDB.internalPrivateKeyColumn)
        dict.removeObject(forKey: PlayKeychainDB.internalAccessControlFlagsColumn)
        let storedTokenID = item[PlayKeychainDB.internalTokenIDColumn] as? String
        dict.removeObject(forKey: PlayKeychainDB.internalTokenIDColumn)
        if flags.attributes, let storedTokenID, dict[kSecAttrTokenID as String] == nil {
            dict[kSecAttrTokenID as String] = storedTokenID
        }
        if flags.data, !isSecureEnclavePrivateKeyItem(item), let vData = item[kSecValueData] {
            dict[kSecValueData as String] = vData
        } else {
            dict.removeObject(forKey: kSecValueData)
        }
        if flags.ref, let ref = materializeReference(for: item, queryClassType: queryClassType) {
            dict[kSecValueRef as String] = ref
        } else {
            dict.removeObject(forKey: kSecValueRef)
        }
        if flags.persistentRef, let pRef = item[kSecValuePersistentRef] {
            dict[kSecValuePersistentRef as String] = pRef
        } else {
            dict.removeObject(forKey: kSecValuePersistentRef)
        }
        return dict
    }

    private static func buildSingleResult(
        _ queryOrAttributes: NSDictionary,
        keychainDict: NSMutableDictionary,
        result: UnsafeMutablePointer<Unmanaged<CFTypeRef>?>
    ) -> OSStatus {
        let wantsAttributes = flag(queryOrAttributes, kSecReturnAttributes)
        let wantsData = flag(queryOrAttributes, kSecReturnData)
        let wantsRef = flag(queryOrAttributes, kSecReturnRef)
        let wantsPersistentRef = flag(queryOrAttributes, kSecReturnPersistentRef)

        if !wantsAttributes && !wantsData && !wantsRef && !wantsPersistentRef {
            return errSecSuccess
        }

        let classType = (queryOrAttributes[kSecClass as String] as? String)
            ?? (keychainDict[kSecClass as String] as? String)
            ?? ""

        let returnFlagCount = (wantsAttributes ? 1 : 0) +
            (wantsData ? 1 : 0) +
            (wantsRef ? 1 : 0) +
            (wantsPersistentRef ? 1 : 0)

        if wantsAttributes || returnFlagCount > 1 {
            let flags = ResultReturnFlags(
                attributes: wantsAttributes,
                data: wantsData,
                ref: wantsRef,
                persistentRef: wantsPersistentRef
            )
            let dummyDict = makeResultDictionary(
                from: keychainDict,
                queryClassType: classType,
                flags: flags
            )
            if !wantsAttributes && dummyDict.count == 0 {
                return errSecItemNotFound
            }
            result.pointee = Unmanaged.passRetained(dummyDict)
            return errSecSuccess
        }

        if wantsData {
            guard !isSecureEnclavePrivateKeyItem(keychainDict),
                  let vData = keychainDict[kSecValueData] else {
                return errSecItemNotFound
            }
            result.pointee = Unmanaged.passRetained(vData as CFTypeRef)
            return errSecSuccess
        }

        if wantsRef {
            return copyReference(keychainDict, classType: classType, result: result)
        }

        if wantsPersistentRef {
            guard let pRef = keychainDict[kSecValuePersistentRef] else {
                return errSecItemNotFound
            }
            result.pointee = Unmanaged.passRetained(pRef as CFTypeRef)
            return errSecSuccess
        }

        return errSecItemNotFound
    }

    // SecItemUpdate(CFDictionaryRef query, CFDictionaryRef attributesToUpdate)
    @objc static public func update(_ query: NSDictionary, attributesToUpdate: NSDictionary) -> OSStatus {
        let status = playChainDB.updateMatching(query, attributesToUpdate: attributesToUpdate)
        if status == errSecSuccess {
            debugLogger("Updated keychain item in db")
        } else {
            debugLogger("Failed to update keychain item in db (status: \(status))")
        }
        return status
    }

    // SecItemDelete(CFDictionaryRef query)
    @objc static public func delete(_ query: NSDictionary) -> OSStatus {
        let status = playChainDB.deleteMatching(query)
        if status == errSecSuccess {
            debugLogger("Deleted keychain item in db")
        } else {
            debugLogger("Failed to delete keychain item in db (status: \(status))")
        }
        return status
    }

    nonisolated(unsafe) private static let persistedKeyAttributeKeys: [CFString] = [
        kSecAttrAccessGroup,
        kSecAttrAccessControl,
        kSecAttrSynchronizable,
        kSecAttrApplicationLabel,
        kSecAttrApplicationTag,
        kSecAttrEffectiveKeySize,
        kSecAttrKeySizeInBits,
        kSecAttrLabel,
        kSecAttrAccessible,
        kSecAttrCanEncrypt,
        kSecAttrCanDecrypt,
        kSecAttrCanDerive,
        kSecAttrCanSign,
        kSecAttrCanVerify,
        kSecAttrCanWrap,
        kSecAttrCanUnwrap
    ]

    private static func copyPersistedKeyAttributes(
        from parameters: NSDictionary,
        subAttrs: [String: Any],
        into dict: inout [String: Any]
    ) {
        for attrKey in persistedKeyAttributeKeys {
            let keyStr = attrKey as String
            if let val = subAttrs[keyStr] ?? parameters[keyStr] {
                dict[keyStr] = val
            }
        }
    }

    nonisolated(unsafe) private static let generatedKeyMetadataKeys: [CFString] = [
        kSecAttrKeyType,
        kSecAttrKeyClass,
        kSecAttrApplicationLabel,
        kSecAttrKeySizeInBits,
        kSecAttrEffectiveKeySize,
        kSecAttrCanEncrypt,
        kSecAttrCanDecrypt,
        kSecAttrCanDerive,
        kSecAttrCanSign,
        kSecAttrCanVerify,
        kSecAttrCanWrap,
        kSecAttrCanUnwrap
    ]

    private static func buildPersistedAttributesMetadata(
        from source: [String: Any],
        permanentFallback: Bool? = nil
    ) -> NSDictionary? {
        var meta = [String: Any]()
        let keys: [CFString] = [
            kSecAttrIsPermanent,
            kSecAttrApplicationTag,
            kSecAttrLabel,
            kSecAttrAccessGroup,
            kSecAttrApplicationLabel
        ]
        for key in keys {
            let keyStr = key as String
            if let val = source[keyStr] {
                meta[keyStr] = val
            }
        }
        if meta[kSecAttrIsPermanent as String] == nil, let permanentFallback {
            meta[kSecAttrIsPermanent as String] = permanentFallback
        }
        if meta[kSecAttrAccessGroup as String] == nil,
           let defGroup = playChainDB.currentDefaultAccessGroup() {
            meta[kSecAttrAccessGroup as String] = defGroup
        }
        return meta.isEmpty ? nil : (meta as NSDictionary)
    }

    private static func mergeGeneratedKeyMetadata(from key: SecKey, into dict: inout [String: Any]) {
        guard let keyAttrs = SecKeyCopyAttributes(key) as? [String: Any] else {
            return
        }
        for attrKey in generatedKeyMetadataKeys {
            let keyStr = attrKey as String
            if dict[keyStr] == nil, let val = keyAttrs[keyStr] {
                dict[keyStr] = val
            }
        }
    }

    private static func sanitizedKeySubAttrs(_ raw: Any?, forceNonPermanent: Bool) -> [String: Any] {
        var sub = raw as? [String: Any] ?? [:]
        if forceNonPermanent {
            sub[kSecAttrIsPermanent as String] = false
        }
        sub.removeValue(forKey: kSecAttrTokenID as String)
        sub.removeValue(forKey: kSecAttrAccessControl as String)
        return sub
    }

    private static func isSupportedSecureEnclaveKey(_ parameters: NSDictionary) -> Bool {
        guard let keyType = parameters[kSecAttrKeyType as String] as? String,
              keyType == (kSecAttrKeyTypeECSECPrimeRandom as String) else {
            return false
        }
        if let num = parameters[kSecAttrKeySizeInBits as String] as? NSNumber {
            return num.intValue == 256
        }
        if let str = parameters[kSecAttrKeySizeInBits as String] as? String {
            return Int(str) == 256
        }
        return false
    }

    private static func resolvedIsPermanent(topLevel: NSDictionary, subAttrs: [String: Any]) -> Bool {
        if subAttrs[kSecAttrIsPermanent as String] != nil {
            return flag(subAttrs as NSDictionary, kSecAttrIsPermanent)
        }
        return flag(topLevel, kSecAttrIsPermanent)
    }

    @objc static public func keyCreateRandomKey(_ parameters: NSDictionary,
                                                error: UnsafeMutableRawPointer?)
    -> UnsafeMutableRawPointer? {
        // Check if kSecAttrIsPermanent is set to 1 in kSecPrivateKeyAttrs.
        // If it is, set it to 0 before forwarding the call to SecKeyCreateRandomKey,
        // and then add the key to the keychain db with the original attributes (with kSecAttrIsPermanent set to 1)
        let rawPrivateKeyAttrs = parameters[kSecPrivateKeyAttrs as String] as? [String: Any] ?? [:]
        let rawPublicKeyAttrs = parameters[kSecPublicKeyAttrs as String] as? [String: Any] ?? [:]
        let isSecureEnclave = PTPlayChainSecureEnclaveRegistry.parametersRequestSecureEnclave(parameters)
        if isSecureEnclave && !isSupportedSecureEnclaveKey(parameters) {
            if let error, let cfErr = makeCFError(status: errSecParam) {
                storeRetained(cfErr, into: error)
            }
            return nil
        }
        let privateIsPermanent = resolvedIsPermanent(topLevel: parameters, subAttrs: rawPrivateKeyAttrs)
        let publicIsPermanent = rawPublicKeyAttrs[kSecAttrIsPermanent as String] != nil &&
            flag(rawPublicKeyAttrs as NSDictionary, kSecAttrIsPermanent)
        let privateKeyAttrs = sanitizedKeySubAttrs(rawPrivateKeyAttrs, forceNonPermanent: true)

        var parametersCopy = parameters as? [String: Any] ?? [:]
        parametersCopy.removeValue(forKey: kSecAttrIsPermanent as String)
        parametersCopy.removeValue(forKey: kSecAttrTokenID as String)
        parametersCopy.removeValue(forKey: kSecAttrAccessControl as String)
        parametersCopy[kSecPrivateKeyAttrs as String] = privateKeyAttrs
        if parametersCopy[kSecPublicKeyAttrs as String] != nil {
            parametersCopy[kSecPublicKeyAttrs as String] = sanitizedKeySubAttrs(
                parametersCopy[kSecPublicKeyAttrs as String],
                forceNonPermanent: true
            )
        }

        var localError: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(parametersCopy as CFDictionary, &localError) else {
            if let err = localError {
                if let error {
                    storeRetained(err, into: error)
                } else {
                    debugLogger("Failed to create random key: \(err.takeRetainedValue())")
                }
            } else if let error, let cfErr = makeCFError(status: errSecParam) {
                storeRetained(cfErr, into: error)
            }
            return nil
        }
        var itemsToInsert: [NSDictionary] = []
        var privKeyDictForMeta: [String: Any]?
        if privateIsPermanent {
            var exportError: Unmanaged<CFError>?
            guard let extData = SecKeyCopyExternalRepresentation(key, &exportError) as? Data else {
                if let err = exportError {
                    if let error {
                        storeRetained(err, into: error)
                    } else {
                        debugLogger("Failed to export random key representation: \(err.takeRetainedValue())")
                    }
                } else {
                    debugLogger("Failed to export random key representation")
                    if let error, let cfErr = makeCFError(status: errSecBadReq) {
                        storeRetained(cfErr, into: error)
                    }
                }
                return nil
            }
            var keychainDict = [String: Any]()
            keychainDict[kSecClass as String] = kSecClassKey
            keychainDict[kSecAttrKeyType as String] = parameters[kSecAttrKeyType as String]
            keychainDict[kSecAttrKeyClass as String] =
                rawPrivateKeyAttrs[kSecAttrKeyClass as String]
                ?? parameters[kSecAttrKeyClass as String]
                ?? kSecAttrKeyClassPrivate
            keychainDict[kSecAttrIsPermanent as String] = true
            copyPersistedKeyAttributes(from: parameters, subAttrs: rawPrivateKeyAttrs, into: &keychainDict)
            mergeGeneratedKeyMetadata(from: key, into: &keychainDict)
            keychainDict["type"] = keychainDict[kSecAttrKeyType as String]
            keychainDict["kcls"] = keychainDict[kSecAttrKeyClass as String]
            keychainDict[kSecValueData as String] = extData
            if isSecureEnclave {
                keychainDict[PlayKeychainDB.internalTokenIDColumn] = kSecAttrTokenIDSecureEnclave as String
            }
            itemsToInsert.append(keychainDict as NSDictionary)
            privKeyDictForMeta = keychainDict
        }
        if publicIsPermanent,
           let pubKey = SecKeyCopyPublicKey(key),
           let pubData = SecKeyCopyExternalRepresentation(pubKey, nil) as? Data {
            var pubDict = [String: Any]()
            pubDict[kSecClass as String] = kSecClassKey
            pubDict[kSecAttrKeyType as String] = parameters[kSecAttrKeyType as String]
            pubDict[kSecAttrKeyClass as String] = kSecAttrKeyClassPublic
            pubDict[kSecAttrIsPermanent as String] = true
            copyPersistedKeyAttributes(from: parameters, subAttrs: rawPublicKeyAttrs, into: &pubDict)
            mergeGeneratedKeyMetadata(from: pubKey, into: &pubDict)
            pubDict["type"] = pubDict[kSecAttrKeyType as String]
            pubDict["kcls"] = kSecAttrKeyClassPublic
            pubDict[kSecValueData as String] = pubData
            itemsToInsert.append(pubDict as NSDictionary)
        }
        if !itemsToInsert.isEmpty {
            let (insertStatus, insertedItems) = playChainDB.insertBatchWithStatus(itemsToInsert)
            guard insertStatus == errSecSuccess else {
                debugLogger("Failed to write keychain file (status: \(insertStatus))")
                if let error, let cfErr = makeCFError(status: insertStatus) {
                    storeRetained(cfErr, into: error)
                }
                return nil
            }
            if privateIsPermanent {
                let persistedSource = (insertedItems?.first as? [String: Any]) ?? privKeyDictForMeta ?? [:]
                PTPlayChainSecureEnclaveRegistry.setPersistedAttributes(
                    buildPersistedAttributesMetadata(from: persistedSource, permanentFallback: true),
                    for: key
                )
            }
        }
        if !privateIsPermanent {
            var metaSource = [String: Any]()
            copyPersistedKeyAttributes(from: parameters, subAttrs: rawPrivateKeyAttrs, into: &metaSource)
            mergeGeneratedKeyMetadata(from: key, into: &metaSource)
            PTPlayChainSecureEnclaveRegistry.setPersistedAttributes(
                buildPersistedAttributesMetadata(from: metaSource, permanentFallback: false),
                for: key
            )
        }
        if isSecureEnclave {
            PTPlayChainSecureEnclaveRegistry.markSecureEnclaveKey(key)
        }
        return Unmanaged.passRetained(key).toOpaque()
    }

    @objc static public func keyGeneratePair(_ parameters: NSDictionary,
                                             publicKey: UnsafeMutableRawPointer?,
                                             privateKey: UnsafeMutableRawPointer?) -> OSStatus {
        // Same as above but we need to disable kSecAttrIsPermanent for both the public and private key.
        let isSecureEnclave = PTPlayChainSecureEnclaveRegistry.parametersRequestSecureEnclave(parameters)
        if isSecureEnclave && !isSupportedSecureEnclaveKey(parameters) {
            return errSecParam
        }
        let rawPrivateKeyAttrs = parameters[kSecPrivateKeyAttrs as String] as? [String: Any] ?? [:]
        let rawPublicKeyAttrs = parameters[kSecPublicKeyAttrs as String] as? [String: Any] ?? [:]
        let privateIsPermanent = resolvedIsPermanent(topLevel: parameters, subAttrs: rawPrivateKeyAttrs)
        let publicIsPermanent = resolvedIsPermanent(topLevel: parameters, subAttrs: rawPublicKeyAttrs)
        let privateKeyAttrs = sanitizedKeySubAttrs(rawPrivateKeyAttrs, forceNonPermanent: true)
        let publicKeyAttrs = sanitizedKeySubAttrs(rawPublicKeyAttrs, forceNonPermanent: true)

        var parametersCopy = parameters as? [String: Any] ?? [:]
        parametersCopy.removeValue(forKey: kSecAttrIsPermanent as String)
        parametersCopy.removeValue(forKey: kSecAttrTokenID as String)
        parametersCopy.removeValue(forKey: kSecAttrAccessControl as String)
        parametersCopy[kSecPrivateKeyAttrs as String] = privateKeyAttrs
        parametersCopy[kSecPublicKeyAttrs as String] = publicKeyAttrs
        var newPublicKey: SecKey?
        var newPrivateKey: SecKey?
        var createError: Unmanaged<CFError>?
        guard let generatedPrivateKey = SecKeyCreateRandomKey(parametersCopy as CFDictionary, &createError) else {
            let err = createError?.takeRetainedValue()
            let code = err.map { OSStatus(CFErrorGetCode($0)) } ?? errSecParam
            let genStatus = code != 0 ? code : errSecParam
            debugLogger("Failed to generate key pair (status: \(genStatus)).")
            return genStatus
        }
        guard let generatedPublicKey = SecKeyCopyPublicKey(generatedPrivateKey) else {
            debugLogger("Failed to extract public key for generated key pair.")
            return errSecInternalComponent
        }
        newPrivateKey = generatedPrivateKey
        newPublicKey = generatedPublicKey

        var itemsToInsert: [NSDictionary] = []
        var publicKeyDictForMeta: [String: Any]?
        var privateKeyDictForMeta: [String: Any]?
        if publicIsPermanent {
            guard let pubData = SecKeyCopyExternalRepresentation(generatedPublicKey, nil) as? Data else {
                return errSecBadReq
            }
            var publicKeyDict = [String: Any]()
            publicKeyDict[kSecClass as String] = kSecClassKey
            publicKeyDict[kSecAttrKeyType as String] = parameters[kSecAttrKeyType as String]
            publicKeyDict[kSecAttrKeyClass as String] = kSecAttrKeyClassPublic
            publicKeyDict[kSecAttrIsPermanent as String] = true
            copyPersistedKeyAttributes(from: parameters, subAttrs: rawPublicKeyAttrs, into: &publicKeyDict)
            mergeGeneratedKeyMetadata(from: generatedPublicKey, into: &publicKeyDict)
            publicKeyDict["type"] = publicKeyDict[kSecAttrKeyType as String]
            publicKeyDict["kcls"] = kSecAttrKeyClassPublic
            publicKeyDict[kSecValueData as String] = pubData
            itemsToInsert.append(publicKeyDict as NSDictionary)
            publicKeyDictForMeta = publicKeyDict
        }
        if privateIsPermanent {
            guard let privData = SecKeyCopyExternalRepresentation(generatedPrivateKey, nil) as? Data else {
                return errSecBadReq
            }
            var privateKeyDict = [String: Any]()
            privateKeyDict[kSecClass as String] = kSecClassKey
            privateKeyDict[kSecAttrKeyType as String] = parameters[kSecAttrKeyType as String]
            privateKeyDict[kSecAttrKeyClass as String] = kSecAttrKeyClassPrivate
            privateKeyDict[kSecAttrIsPermanent as String] = true
            copyPersistedKeyAttributes(from: parameters, subAttrs: rawPrivateKeyAttrs, into: &privateKeyDict)
            mergeGeneratedKeyMetadata(from: generatedPrivateKey, into: &privateKeyDict)
            privateKeyDict["type"] = privateKeyDict[kSecAttrKeyType as String]
            privateKeyDict["kcls"] = kSecAttrKeyClassPrivate
            privateKeyDict[kSecValueData as String] = privData
            if isSecureEnclave {
                privateKeyDict[PlayKeychainDB.internalTokenIDColumn] = kSecAttrTokenIDSecureEnclave as String
            }
            itemsToInsert.append(privateKeyDict as NSDictionary)
            privateKeyDictForMeta = privateKeyDict
        }

        var insertedByIdx: [[String: Any]] = []
        if !itemsToInsert.isEmpty {
            let (batchStatus, insertedItems) = playChainDB.insertBatchWithStatus(itemsToInsert)
            guard batchStatus == errSecSuccess else {
                debugLogger("Failed to write key pair to keychain db (status: \(batchStatus))")
                return batchStatus
            }
            insertedByIdx = (insertedItems ?? []).compactMap { $0 as? [String: Any] }
        }
        var insertCursor = 0
        if publicIsPermanent {
            let inserted = insertCursor < insertedByIdx.count ? insertedByIdx[insertCursor] : nil
            let pubSource = inserted ?? publicKeyDictForMeta ?? [:]
            insertCursor += 1
            PTPlayChainSecureEnclaveRegistry.setPersistedAttributes(
                buildPersistedAttributesMetadata(from: pubSource, permanentFallback: true),
                for: generatedPublicKey
            )
        } else {
            var pubMeta = [String: Any]()
            copyPersistedKeyAttributes(from: parameters, subAttrs: rawPublicKeyAttrs, into: &pubMeta)
            mergeGeneratedKeyMetadata(from: generatedPublicKey, into: &pubMeta)
            PTPlayChainSecureEnclaveRegistry.setPersistedAttributes(
                buildPersistedAttributesMetadata(from: pubMeta, permanentFallback: false),
                for: generatedPublicKey
            )
        }
        if privateIsPermanent {
            let inserted = insertCursor < insertedByIdx.count ? insertedByIdx[insertCursor] : nil
            let privSource = inserted ?? privateKeyDictForMeta ?? [:]
            PTPlayChainSecureEnclaveRegistry.setPersistedAttributes(
                buildPersistedAttributesMetadata(from: privSource, permanentFallback: true),
                for: generatedPrivateKey
            )
        } else {
            var privMeta = [String: Any]()
            copyPersistedKeyAttributes(from: parameters, subAttrs: rawPrivateKeyAttrs, into: &privMeta)
            mergeGeneratedKeyMetadata(from: generatedPrivateKey, into: &privMeta)
            PTPlayChainSecureEnclaveRegistry.setPersistedAttributes(
                buildPersistedAttributesMetadata(from: privMeta, permanentFallback: false),
                for: generatedPrivateKey
            )
        }
        if isSecureEnclave, let newPrivateKey {
            PTPlayChainSecureEnclaveRegistry.markSecureEnclaveKey(newPrivateKey)
        }
        if let newPublicKey, let publicKey {
            storeRetained(Unmanaged.passRetained(newPublicKey), into: publicKey)
        }
        if let newPrivateKey, let privateKey {
            storeRetained(Unmanaged.passRetained(newPrivateKey), into: privateKey)
        }
        return errSecSuccess
    }
}

extension PlayKeychain {
    private static func makeSecKey(
        fromData vData: Data,
        attributes: NSDictionary,
        defaultKeyClass: CFString = kSecAttrKeyClassPublic
    ) -> SecKey? {
        var keyAttrs: [CFString: Any] = [
            kSecAttrKeyType: (attributes[kSecAttrKeyType] ?? attributes["type"]) ?? kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: (attributes[kSecAttrKeyClass] ?? attributes["kcls"]) ?? defaultKeyClass
        ]
        if let keySize = attributes[kSecAttrKeySizeInBits] {
            keyAttrs[kSecAttrKeySizeInBits] = keySize
        }
        return SecKeyCreateWithData(vData as CFData, keyAttrs as CFDictionary, nil)
    }

    private static func makeSecKey(from keychainDict: NSDictionary) -> SecKey? {
        let rawData: Data?
        if let vData = keychainDict[kSecValueData] as? Data {
            rawData = vData
        } else if let pRef = keychainDict[kSecValuePersistentRef] as? Data,
                  !PTPlayChainPersistentRef.isPersistentRef(pRef) {
            rawData = pRef
        } else {
            rawData = nil
        }
        guard let vData = rawData,
              let secKey = makeSecKey(fromData: vData, attributes: keychainDict) else {
            return nil
        }
        if isSecureEnclavePrivateKeyItem(keychainDict) {
            PTPlayChainSecureEnclaveRegistry.markSecureEnclaveKey(secKey)
        }
        if let rawMeta = keychainDict as? [String: Any] {
            PTPlayChainSecureEnclaveRegistry.setPersistedAttributes(
                buildPersistedAttributesMetadata(from: rawMeta, permanentFallback: true),
                for: secKey
            )
        }
        return secKey
    }

    private static func makeSecCertificate(from dict: NSDictionary) -> SecCertificate? {
        guard let data = dict[kSecValueData] as? Data else {
            return nil
        }
        return SecCertificateCreateWithData(nil, data as CFData)
    }

    private static func makeSecIdentity(from dict: NSDictionary) -> SecIdentity? {
        guard let cert = makeSecCertificate(from: dict) else {
            return nil
        }
        if let privData = dict[PlayKeychainDB.internalPrivateKeyColumn] as? Data {
            if let privKey = makeSecKey(
                fromData: privData,
                attributes: dict,
                defaultKeyClass: kSecAttrKeyClassPrivate
            ), let identity = SecIdentityCreate(nil, cert, privKey) {
                return identity
            }
            if (dict[kSecAttrKeyType] ?? dict["type"]) == nil {
                var ecAttrs: [CFString: Any] = [
                    kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
                    kSecAttrKeyClass: kSecAttrKeyClassPrivate
                ]
                if let keySize = dict[kSecAttrKeySizeInBits] {
                    ecAttrs[kSecAttrKeySizeInBits] = keySize
                }
                if let ecKey = SecKeyCreateWithData(privData as CFData, ecAttrs as CFDictionary, nil),
                   let identity = SecIdentityCreate(nil, cert, ecKey) {
                    return identity
                }
            }
        }
        var keyQuery: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        if let appLabel = dict[kSecAttrApplicationLabel] ?? dict[kSecAttrPublicKeyHash] {
            keyQuery[kSecAttrApplicationLabel as String] = appLabel
        }
        if let agrp = dict[kSecAttrAccessGroup] {
            keyQuery[kSecAttrAccessGroup as String] = agrp
        }
        if keyQuery[kSecAttrApplicationLabel as String] != nil,
           let matchedKey = playChainDB.query(keyQuery as NSDictionary)?.first,
           let privKey = makeSecKey(from: matchedKey),
           let identity = SecIdentityCreate(nil, cert, privKey) {
            return identity
        }
        return nil
    }

    private static func materializeReference(for item: NSDictionary, queryClassType: String) -> CFTypeRef? {
        let effectiveClass = (item[kSecClass] as? String) ?? queryClassType
        if effectiveClass == (kSecClassKey as String) {
            return makeSecKey(from: item)
        }
        if effectiveClass == (kSecClassCertificate as String) {
            return makeSecCertificate(from: item)
        }
        if effectiveClass == (kSecClassIdentity as String) {
            return makeSecIdentity(from: item) ?? (item[kSecValueRef] as CFTypeRef?)
        }
        if isPasswordClass(effectiveClass) {
            return nil
        }
        return nil
    }

    // SecItemCopyMatching(CFDictionaryRef query, CFTypeRef *result)
    @objc static public func copyMatching(_ query: NSDictionary,
                                          result: UnsafeMutableRawPointer?) -> OSStatus {
        let authPolicyRes = PlayKeychainDB.resolveAuthInteractionPolicy(from: query)
        guard authPolicyRes.status == errSecSuccess else {
            return authPolicyRes.status
        }
        let authPolicy = authPolicyRes.policy

        let wantsAttributes = flag(query, kSecReturnAttributes)
        let wantsData = flag(query, kSecReturnData)
        let wantsRef = flag(query, kSecReturnRef)
        let wantsPersistentRef = flag(query, kSecReturnPersistentRef)

        if wantsRef, isPasswordClass(query[kSecClass as String] as? String) {
            return errSecParam
        }

        let skipAuthSQL = (authPolicy == .skip && (wantsData || wantsRef))
        let (queryStatus, rawMatchedDicts) = playChainDB.queryWithStatus(query, skipAuthRequired: skipAuthSQL)
        guard queryStatus == errSecSuccess else {
            debugLogger("Keychain query failed with status \(queryStatus)")
            return queryStatus
        }
        guard var keychainDicts = rawMatchedDicts, !keychainDicts.isEmpty else {
            debugLogger("Keychain item not found in db")
            return errSecItemNotFound
        }

        if wantsRef, keychainDicts.contains(where: { isPasswordClass($0[kSecClass as String] as? String) }) {
            return errSecParam
        }

        if wantsData || wantsRef {
            if authPolicy == .fail, keychainDicts.contains(where: { PlayKeychainDB.itemRequiresAuth($0) }) {
                return errSecInteractionNotAllowed
            }
            if authPolicy == .skip {
                keychainDicts.removeAll(where: { PlayKeychainDB.itemRequiresAuth($0) })
                if keychainDicts.isEmpty {
                    return errSecItemNotFound
                }
            }
        }
        guard let keychainDict = keychainDicts.first else {
            return errSecItemNotFound
        }

        let matchLimit = query[kSecMatchLimit]
        let wantsMultiple = (matchLimit as? String == kSecMatchLimitAll as String) ||
            ((matchLimit as? NSNumber).map { $0.intValue > 1 } ?? false)
        if wantsMultiple {
            guard let result else {
                return copyAllMatches(keychainDicts, query: query, result: nil)
            }
            var outRef: Unmanaged<CFTypeRef>?
            let status = copyAllMatches(keychainDicts, query: query, result: &outRef)
            if let outRef {
                storeRetained(outRef, into: result)
            }
            return status
        }

        // A query without return flags is an existence check.
        if !wantsAttributes && !wantsData && !wantsRef && !wantsPersistentRef {
            return errSecSuccess
        }

        guard let result else {
            return errSecSuccess
        }

        var outRef: Unmanaged<CFTypeRef>?
        let status = buildSingleResult(query, keychainDict: keychainDict, result: &outRef)
        if let outRef {
            storeRetained(outRef, into: result)
        }
        return status
    }

    private static func copyAllMatches(_ keychainDicts: [NSMutableDictionary], query: NSDictionary,
                                       result: UnsafeMutablePointer<Unmanaged<CFTypeRef>?>?) -> OSStatus {
        let wantsData = flag(query, kSecReturnData)
        let wantsAttributes = flag(query, kSecReturnAttributes)
        let wantsRef = flag(query, kSecReturnRef)
        let wantsPersistentRef = flag(query, kSecReturnPersistentRef)

        if !wantsAttributes && !wantsData && !wantsRef && !wantsPersistentRef {
            return errSecSuccess
        }
        guard let result else {
            return errSecSuccess
        }

        let classType = query[kSecClass as String] as? String ?? ""
        if wantsData && !wantsAttributes && !wantsRef && !wantsPersistentRef {
            let exportableItems = keychainDicts.filter { !isSecureEnclavePrivateKeyItem($0) }
            let values = exportableItems.compactMap { $0[kSecValueData] }
            guard !values.isEmpty, values.count == exportableItems.count else {
                return errSecItemNotFound
            }
            result.pointee = Unmanaged.passRetained(values as CFTypeRef)
            return errSecSuccess
        }

        if wantsPersistentRef && !wantsAttributes && !wantsData && !wantsRef {
            let pRefs = keychainDicts.compactMap { $0[kSecValuePersistentRef] }
            guard pRefs.count == keychainDicts.count else {
                return errSecItemNotFound
            }
            result.pointee = Unmanaged.passRetained(pRefs as CFTypeRef)
            return errSecSuccess
        }

        if wantsRef && !wantsAttributes && !wantsData && !wantsPersistentRef {
            var refs: [Any] = []
            refs.reserveCapacity(keychainDicts.count)
            for item in keychainDicts {
                guard let refVal = materializeReference(for: item, queryClassType: classType) else {
                    return errSecItemNotFound
                }
                refs.append(refVal)
            }
            result.pointee = Unmanaged.passRetained(refs as CFTypeRef)
            return errSecSuccess
        }

        let flags = ResultReturnFlags(
            attributes: wantsAttributes,
            data: wantsData,
            ref: wantsRef,
            persistentRef: wantsPersistentRef
        )
        let dicts: [NSMutableDictionary] = keychainDicts.map { item in
            makeResultDictionary(
                from: item,
                queryClassType: classType,
                flags: flags
            )
        }
        if !wantsAttributes && dicts.contains(where: { $0.count == 0 }) {
            return errSecItemNotFound
        }
        result.pointee = Unmanaged.passRetained(dicts as CFTypeRef)
        return errSecSuccess
    }

    private static func copyReference(_ keychainDict: NSMutableDictionary,
                                      classType: String,
                                      result: UnsafeMutablePointer<Unmanaged<CFTypeRef>?>) -> OSStatus {
        guard let ref = materializeReference(for: keychainDict, queryClassType: classType) else {
            debugLogger("Failed to materialize keychain item reference")
            return errSecItemNotFound
        }
        debugLogger("Read keychain item from db")
        result.pointee = Unmanaged.passRetained(ref)
        return errSecSuccess
    }
}
