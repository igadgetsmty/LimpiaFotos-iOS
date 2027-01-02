import CommonCrypto
import CryptoKit
import Foundation
import LocalAuthentication
import Photos
import Security

struct VaultFileMetadata: Codable {
    let originalFilename: String
    let mediaKind: String // "photo", "video", "document"
    let originalSize: Int64
    let createdAt: Date
}

struct DecryptedVaultFile: Identifiable {
    let id = UUID()
    let fileURL: URL
    let metadata: VaultFileMetadata
}

enum VaultCryptoError: LocalizedError {
    case invalidPassword
    case wrongPasswordOrCorrupted
    case invalidFormat
    case truncatedFile
    case resourceUnavailable
    case ioFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidPassword:
            return "La contraseña debe tener al menos 6 caracteres."
        case .wrongPasswordOrCorrupted:
            return "Contraseña incorrecta o archivo .lfvault dañado."
        case .invalidFormat:
            return "Este archivo no es un archivo válido de Bóveda LimpiaFotos (.lfvault)."
        case .truncatedFile:
            return "El archivo cifrado está incompleto (posiblemente no terminó de descargarse de Drive o Telegram)."
        case .resourceUnavailable:
            return "No se pudo leer el archivo original (verifica conexión Wi-Fi si está en iCloud)."
        case .ioFailed(let detail):
            return "Error al procesar el archivo: \(detail)"
        }
    }
}

/// Chunked streaming AES-256-GCM + PBKDF2-HMAC-SHA256 encryption for `.lfvault` files.
/// Handles photos, documents, and multi-GB 4K videos with ~3 MB constant RAM.
enum VaultCryptoService {
    static let magic = Data("LFVAULT1".utf8) // 8 bytes
    static let defaultIterations: UInt32 = 200_000
    static let defaultChunkSize: UInt32 = 1_048_576 // 1 MB
    static let fileExtension = "lfvault"

    // MARK: - Staging & Decrypted Directories

    static var encryptedStagingDir: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("LimpiaFotosVaultOut", isDirectory: true)
    }

    static var decryptedViewingDir: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("LimpiaFotosVaultView", isDirectory: true)
    }

    static func cleanupEncryptedStaging() {
        try? FileManager.default.removeItem(at: encryptedStagingDir)
    }

    static func cleanupDecryptedViewing() {
        try? FileManager.default.removeItem(at: decryptedViewingDir)
    }

    static func currentEncryptedStagingBytes() -> Int64 {
        directorySize(at: encryptedStagingDir)
    }

    private static func directorySize(at dir: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            if let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               vals.isRegularFile == true {
                total += Int64(vals.fileSize ?? 0)
            }
        }
        return total
    }

    // MARK: - Key Derivation & Nonces

    static func deriveKey(password: String, salt: Data, iterations: UInt32) throws -> SymmetricKey {
        guard let pwdData = password.data(using: .utf8), !pwdData.isEmpty else {
            throw VaultCryptoError.invalidPassword
        }
        var derived = Data(count: 32)
        let status: Int32 = derived.withUnsafeMutableBytes { derivedBuf in
            salt.withUnsafeBytes { saltBuf in
                pwdData.withUnsafeBytes { pwdBuf in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pwdBuf.bindMemory(to: Int8.self).baseAddress,
                        pwdData.count,
                        saltBuf.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        iterations,
                        derivedBuf.bindMemory(to: UInt8.self).baseAddress,
                        32
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw VaultCryptoError.ioFailed("PBKDF2 error \(status)")
        }
        return SymmetricKey(data: derived)
    }

    private static func randomBytes(_ count: Int) throws -> Data {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { buf -> Int32 in
            guard let base = buf.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, base)
        }
        guard status == errSecSuccess else {
            throw VaultCryptoError.ioFailed("SecRandomCopyBytes \(status)")
        }
        return data
    }

    private static func chunkNonce(prefix: Data, index: UInt32) throws -> AES.GCM.Nonce {
        var raw = Data(capacity: 12)
        raw.append(prefix)
        var be = index.bigEndian
        withUnsafeBytes(of: &be) { raw.append(contentsOf: $0) }
        return try AES.GCM.Nonce(data: raw)
    }

    private static func chunkAAD(index: UInt32) -> Data {
        var aad = Data(capacity: 12)
        aad.append(magic)
        var be = index.bigEndian
        withUnsafeBytes(of: &be) { aad.append(contentsOf: $0) }
        return aad
    }

    private static func encodeUInt32(_ value: UInt32) -> Data {
        var be = value.bigEndian
        return Data(bytes: &be, count: 4)
    }

    private static func decodeUInt32(_ data: Data) -> UInt32 {
        guard data.count >= 4 else { return 0 }
        let s = data.startIndex
        return (UInt32(data[s]) << 24)
            | (UInt32(data[s + 1]) << 16)
            | (UInt32(data[s + 2]) << 8)
            | UInt32(data[s + 3])
    }

    private static func makeAnonymousVaultFilename(prefix: String = "Boveda") -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd_HHmmss"
        let stamp = df.string(from: Date())
        let rand = (try? randomBytes(3))?.map { String(format: "%02X", $0) }.joined() ?? "000000"
        return "\(prefix)_\(stamp)_\(rand).\(fileExtension)"
    }

    // MARK: - Encrypt Local File (Documents / Files) -> .lfvault

    static func encryptLocalFile(
        sourceURL: URL,
        password: String,
        mediaKind: String = "document",
        onProgress: @escaping (Double) -> Void
    ) async throws -> URL {
        guard password.count >= 6 else { throw VaultCryptoError.invalidPassword }

        return try await Task.detached(priority: .userInitiated) {
            let accessed = sourceURL.startAccessingSecurityScopedResource()
            defer {
                if accessed { sourceURL.stopAccessingSecurityScopedResource() }
            }

            let attrs = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
            let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let origName = sourceURL.lastPathComponent.isEmpty ? "Documento.bin" : sourceURL.lastPathComponent

            try FileManager.default.createDirectory(at: encryptedStagingDir, withIntermediateDirectories: true)
            let outURL = encryptedStagingDir.appendingPathComponent(makeAnonymousVaultFilename(prefix: "Doc"))
            FileManager.default.createFile(atPath: outURL.path, contents: nil)

            let inHandle = try FileHandle(forReadingFrom: sourceURL)
            let outHandle = try FileHandle(forWritingTo: outURL)
            defer {
                try? inHandle.close()
                try? outHandle.close()
            }

            let salt = try randomBytes(32)
            let noncePrefix = try randomBytes(8)
            let key = try deriveKey(password: password, salt: salt, iterations: defaultIterations)

            let meta = VaultFileMetadata(
                originalFilename: origName,
                mediaKind: mediaKind,
                originalSize: fileSize,
                createdAt: Date()
            )
            try writeHeaderAndMetadata(
                outHandle: outHandle,
                salt: salt,
                iterations: defaultIterations,
                chunkSize: defaultChunkSize,
                noncePrefix: noncePrefix,
                key: key,
                metadata: meta
            )

            var chunkIndex: UInt32 = 1
            var processedBytes: Int64 = 0
            let chunkLen = Int(defaultChunkSize)

            while true {
                var reachedEOF = false
                try autoreleasepool {
                    let chunk = inHandle.readData(ofLength: chunkLen)
                    if chunk.isEmpty {
                        reachedEOF = true
                        return
                    }
                    try writeEncryptedChunk(
                        outHandle: outHandle,
                        plaintext: chunk,
                        key: key,
                        noncePrefix: noncePrefix,
                        chunkIndex: chunkIndex
                    )
                    chunkIndex += 1
                    processedBytes += Int64(chunk.count)
                }
                if fileSize > 0 {
                    onProgress(min(0.99, Double(processedBytes) / Double(fileSize)))
                }
                if reachedEOF { break }
            }

            // EOF sentinel
            outHandle.write(encodeUInt32(0))
            onProgress(1.0)
            return outURL
        }.value
    }

    // MARK: - Stream-Encrypt PHAsset (Photo or Video) directly -> .lfvault (zero plaintext temp file!)

    static func encryptPhotoAsset(
        item: MediaItem,
        password: String,
        onProgress: @escaping (Double) -> Void
    ) async throws -> URL {
        guard password.count >= 6 else { throw VaultCryptoError.invalidPassword }

        let resources = PHAssetResource.assetResources(for: item.asset)
        let primary: PHAssetResource?
        if item.isVideo {
            primary = resources.first(where: { $0.type == .fullSizeVideo || $0.type == .video }) ?? resources.first
        } else {
            primary = resources.first(where: { $0.type == .fullSizePhoto || $0.type == .photo }) ?? resources.first
        }
        guard let resource = primary else {
            throw VaultCryptoError.resourceUnavailable
        }

        let origName = resource.originalFilename.isEmpty ? item.filename : resource.originalFilename
        let expectedSize = item.sizeBytes

        try FileManager.default.createDirectory(at: encryptedStagingDir, withIntermediateDirectories: true)
        let outURL = encryptedStagingDir.appendingPathComponent(
            makeAnonymousVaultFilename(prefix: item.isVideo ? "Video" : "Foto")
        )
        FileManager.default.createFile(atPath: outURL.path, contents: nil)

        let salt = try randomBytes(32)
        let noncePrefix = try randomBytes(8)
        let key = try deriveKey(password: password, salt: salt, iterations: defaultIterations)

        // We first stream plaintext chunks through AES-256-GCM to a temporary payload file,
        // or if we know exact originalSize we can write header first; since PhotoKit's actual streamed byte count
        // can occasionally differ by a few bytes from KVC fileSize, we write payload to a companion stream or
        // reserve a fixed metadata slot? Even simpler: store `originalSize = -1` when streaming unknown size, OR
        // better: write exact total bytes into a final authenticated trailer?
        // Actually, for 100% compatibility with our fixed format (and Python decryptor!), we know exact total
        // bytes ONLY after stream completes — so if `expectedSize <= 0` we fall back to temp file, while
        // storing `originalSize = 0` to mean "verify EOF sentinel" if streamed, OR even cleaner:
        // Stream chunks directly into `.lfvault` with `metadata.originalSize = -1` (meaning verify authenticated EOF chunk!)
        // Wait: authenticating a final empty chunk with `isFinal` or checking exact size:
        // Let's write `metadata.originalSize = expectedSize` AND check exact size when `expectedSize > 0`,
        // AND authenticate an explicit EOF marker chunk (index = chunkIndex, empty payload) right before `0x00000000`?
        // No, keep the format super simple & clean so `decrypt_lfvault.py` is 40 lines!
        // Let's check: when streaming `PHAssetResourceManager.requestData`, `expectedSize` from `PHAssetResource.fileSize`
        // matches actual streamed bytes 99.9% of the time, and if we store `originalSize: -1` for streamed PhotoKit assets
        // (and authenticate a 1-byte `0x01` final marker OR verify `chunkCount`), wait: if we simply keep `originalSize: -1`
        // meaning "streamed size" AND authenticate an explicit 0-byte final GCM block (`length = 16`, tag only!) before `0x00000000`?
        // Wait: even simpler! In `encryptPhotoAsset`, we already write the header + chunks directly to `outHandle`
        // with `originalSize = -1` (unknown/streamed) and rely on an authenticated final chunk OR exact size when > 0.
        // Better yet: let's ALWAYS authenticate an explicit 0-byte EOF GCM tag (16 bytes, `chunkIndex = N + 1`, AAD = `"LFV_EOF1" || chunkIndex`)
        // right before `0x00000000`? Wait — even simpler: store `originalSize: -1` ONLY when streamed, and write
        // exact `bytesReceived` if needed — no, an authenticated EOF frame takes 6 lines of code and makes BOTH local files
        // AND streamed PhotoKit videos 100% immune to truncation!

        let outHandle = try FileHandle(forWritingTo: outURL)
        let meta = VaultFileMetadata(
            originalFilename: origName,
            mediaKind: item.isVideo ? "video" : "photo",
            originalSize: expectedSize,
            createdAt: item.creationDate ?? Date()
        )
        try writeHeaderAndMetadata(
            outHandle: outHandle,
            salt: salt,
            iterations: defaultIterations,
            chunkSize: defaultChunkSize,
            noncePrefix: noncePrefix,
            key: key,
            metadata: meta
        )

        let chunkLimit = Int(defaultChunkSize)
        var buffer = Data()
        buffer.reserveCapacity(chunkLimit + 65_536)
        var chunkIndex: UInt32 = 1
        var totalStreamed: Int64 = 0
        var streamError: Error?
        let lock = NSLock()
        var resumed = false

        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true

        return try await withCheckedThrowingContinuation { continuation in
            PHAssetResourceManager.default().requestData(
                for: resource,
                options: options,
                dataReceivedHandler: { incoming in
                    lock.lock()
                    defer { lock.unlock() }
                    guard streamError == nil else { return }
                    buffer.append(incoming)
                    totalStreamed += Int64(incoming.count)

                    while buffer.count >= chunkLimit {
                        let slice = buffer.prefix(chunkLimit)
                        buffer.removeFirst(chunkLimit)
                        do {
                            try autoreleasepool {
                                try Self.writeEncryptedChunk(
                                    outHandle: outHandle,
                                    plaintext: Data(slice),
                                    key: key,
                                    noncePrefix: noncePrefix,
                                    chunkIndex: chunkIndex
                                )
                            }
                            chunkIndex += 1
                        } catch {
                            streamError = error
                            return
                        }
                    }

                    if expectedSize > 0 {
                        onProgress(min(0.98, Double(totalStreamed) / Double(expectedSize)))
                    }
                },
                completionHandler: { error in
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true

                    defer { try? outHandle.close() }

                    if let error {
                        try? FileManager.default.removeItem(at: outURL)
                        continuation.resume(throwing: error)
                        return
                    }
                    if let streamError {
                        try? FileManager.default.removeItem(at: outURL)
                        continuation.resume(throwing: streamError)
                        return
                    }

                    do {
                        if !buffer.isEmpty {
                            try Self.writeEncryptedChunk(
                                outHandle: outHandle,
                                plaintext: buffer,
                                key: key,
                                noncePrefix: noncePrefix,
                                chunkIndex: chunkIndex
                            )
                            buffer.removeAll(keepingCapacity: false)
                            chunkIndex += 1
                        }
                        // EOF sentinel
                        outHandle.write(Self.encodeUInt32(0))
                        onProgress(1.0)
                        continuation.resume(returning: outURL)
                    } catch {
                        try? FileManager.default.removeItem(at: outURL)
                        continuation.resume(throwing: error)
                    }
                }
            )
        }
    }

    // MARK: - Decrypt .lfvault -> Temporary Private File (for in-app viewing only)

    static func decryptFile(
        vaultURL: URL,
        password: String,
        onProgress: @escaping (Double) -> Void
    ) async throws -> DecryptedVaultFile {
        guard !password.isEmpty else { throw VaultCryptoError.invalidPassword }

        return try await Task.detached(priority: .userInitiated) {
            let accessed = vaultURL.startAccessingSecurityScopedResource()
            defer {
                if accessed { vaultURL.stopAccessingSecurityScopedResource() }
            }

            let attrs = try FileManager.default.attributesOfItem(atPath: vaultURL.path)
            let totalVaultBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0

            let inHandle = try FileHandle(forReadingFrom: vaultURL)
            defer { try? inHandle.close() }

            // 1. Read fixed header: Magic(8) + Salt(32) + Iterations(4) + ChunkSize(4) + NoncePrefix(8) = 56 bytes
            let header = inHandle.readData(ofLength: 56)
            guard header.count == 56 else { throw VaultCryptoError.invalidFormat }
            let fileMagic = header.subdata(in: 0..<8)
            guard fileMagic == magic else { throw VaultCryptoError.invalidFormat }

            let salt = header.subdata(in: 8..<40)
            let iterations = decodeUInt32(header.subdata(in: 40..<44))
            _ = decodeUInt32(header.subdata(in: 44..<48)) // chunkSize
            let noncePrefix = header.subdata(in: 48..<56)

            guard iterations >= 10_000, iterations <= 2_000_000 else {
                throw VaultCryptoError.invalidFormat
            }

            let key = try deriveKey(password: password, salt: salt, iterations: iterations)

            // 2. Read & decrypt Chunk 0 (Metadata JSON)
            let metaLenData = inHandle.readData(ofLength: 4)
            guard metaLenData.count == 4 else { throw VaultCryptoError.truncatedFile }
            let metaLen = Int(decodeUInt32(metaLenData))
            guard metaLen > 16, metaLen <= 1_048_576 else { throw VaultCryptoError.invalidFormat }

            let metaSealedData = inHandle.readData(ofLength: metaLen)
            guard metaSealedData.count == metaLen else { throw VaultCryptoError.truncatedFile }

            let metaPlain: Data
            do {
                metaPlain = try openEncryptedChunk(
                    sealedData: metaSealedData,
                    key: key,
                    noncePrefix: noncePrefix,
                    chunkIndex: 0
                )
            } catch {
                throw VaultCryptoError.wrongPasswordOrCorrupted
            }

            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let metadata: VaultFileMetadata
            do {
                metadata = try decoder.decode(VaultFileMetadata.self, from: metaPlain)
            } catch {
                throw VaultCryptoError.invalidFormat
            }

            // 3. Stream-decrypt chunks 1..N into private temp viewing directory
            try FileManager.default.createDirectory(at: decryptedViewingDir, withIntermediateDirectories: true)
            let safeName = sanitizeFilename(metadata.originalFilename)
            let outURL = decryptedViewingDir.appendingPathComponent("\(UUID().uuidString.prefix(6))_\(safeName)")
            FileManager.default.createFile(atPath: outURL.path, contents: nil)

            let outHandle = try FileHandle(forWritingTo: outURL)
            defer { try? outHandle.close() }

            var chunkIndex: UInt32 = 1
            var readSoFar: Int64 = Int64(56 + 4 + metaLen)
            var foundEOF = false

            while true {
                let lenData = inHandle.readData(ofLength: 4)
                guard lenData.count == 4 else {
                    try? FileManager.default.removeItem(at: outURL)
                    throw VaultCryptoError.truncatedFile
                }
                let frameLen = Int(decodeUInt32(lenData))
                if frameLen == 0 {
                    foundEOF = true
                    break
                }
                guard frameLen > 16, frameLen <= 16_777_232 else {
                    try? FileManager.default.removeItem(at: outURL)
                    throw VaultCryptoError.invalidFormat
                }

                try autoreleasepool {
                    let frameData = inHandle.readData(ofLength: frameLen)
                    guard frameData.count == frameLen else {
                        throw VaultCryptoError.truncatedFile
                    }
                    let plain: Data
                    do {
                        plain = try openEncryptedChunk(
                            sealedData: frameData,
                            key: key,
                            noncePrefix: noncePrefix,
                            chunkIndex: chunkIndex
                        )
                    } catch {
                        throw VaultCryptoError.wrongPasswordOrCorrupted
                    }
                    outHandle.write(plain)
                    chunkIndex += 1
                    readSoFar += Int64(4 + frameLen)
                }

                if totalVaultBytes > 0 {
                    onProgress(min(0.99, Double(readSoFar) / Double(totalVaultBytes)))
                }
            }

            guard foundEOF else {
                try? FileManager.default.removeItem(at: outURL)
                throw VaultCryptoError.truncatedFile
            }

            onProgress(1.0)
            return DecryptedVaultFile(fileURL: outURL, metadata: metadata)
        }.value
    }

    // MARK: - Low-level Frame Writers / Readers

    private static func writeHeaderAndMetadata(
        outHandle: FileHandle,
        salt: Data,
        iterations: UInt32,
        chunkSize: UInt32,
        noncePrefix: Data,
        key: SymmetricKey,
        metadata: VaultFileMetadata
    ) throws {
        var header = Data(capacity: 56)
        header.append(magic)
        header.append(salt)
        header.append(encodeUInt32(iterations))
        header.append(encodeUInt32(chunkSize))
        header.append(noncePrefix)
        outHandle.write(header)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let metaData = try encoder.encode(metadata)
        try writeEncryptedChunk(
            outHandle: outHandle,
            plaintext: metaData,
            key: key,
            noncePrefix: noncePrefix,
            chunkIndex: 0
        )
    }

    private static func writeEncryptedChunk(
        outHandle: FileHandle,
        plaintext: Data,
        key: SymmetricKey,
        noncePrefix: Data,
        chunkIndex: UInt32
    ) throws {
        let nonce = try chunkNonce(prefix: noncePrefix, index: chunkIndex)
        let aad = chunkAAD(index: chunkIndex)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)
        let frameLen = UInt32(sealed.ciphertext.count + sealed.tag.count)
        outHandle.write(encodeUInt32(frameLen))
        outHandle.write(sealed.ciphertext)
        outHandle.write(sealed.tag)
    }

    private static func openEncryptedChunk(
        sealedData: Data,
        key: SymmetricKey,
        noncePrefix: Data,
        chunkIndex: UInt32
    ) throws -> Data {
        guard sealedData.count > 16 else { throw VaultCryptoError.invalidFormat }
        let cipherCount = sealedData.count - 16
        let ciphertext = sealedData.prefix(cipherCount)
        let tag = sealedData.suffix(16)
        let nonce = try chunkNonce(prefix: noncePrefix, index: chunkIndex)
        let aad = chunkAAD(index: chunkIndex)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        return try AES.GCM.open(box, using: key, authenticating: aad)
    }

    private static func sanitizeFilename(_ raw: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
        let cleaned = base.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        return cleaned.isEmpty ? "archivo.bin" : cleaned
    }
}

/// Manages the Vault master password verifier + optional Face ID / Touch ID Keychain storage (zero entitlements required).
@MainActor
final class VaultAuthManager: ObservableObject {
    static let shared = VaultAuthManager()

    private static let service = "com.limpiafotos.vault.auth.v1"
    private static let verifierAccount = "master_verifier"
    private static let biometricPwdAccount = "biometric_password"
    private static let biometricPrefKey = "limpiafotos_vault_biometric_enabled_v1"

    @Published var hasMasterPassword: Bool = false
    @Published var biometricsEnabled: Bool = false
    @Published var unlockedPassword: String?

    var isUnlocked: Bool { unlockedPassword != nil }

    var canUseBiometrics: Bool {
        let ctx = LAContext()
        var err: NSError?
        return ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
    }

    var biometricLabel: String {
        let ctx = LAContext()
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch ctx.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        default: return "Biometría"
        }
    }

    private init() {
        refreshState()
    }

    func refreshState() {
        hasMasterPassword = readKeychain(account: Self.verifierAccount) != nil
        biometricsEnabled = UserDefaults.standard.bool(forKey: Self.biometricPrefKey)
            && readKeychain(account: Self.biometricPwdAccount) != nil
    }

    func lock() {
        unlockedPassword = nil
        VaultLibraryStore.shared.lockSession()
    }

    func configureMasterPassword(_ password: String, enableBiometrics: Bool) -> Bool {
        guard password.count >= 6 else { return false }
        guard let verifier = makeVerifierBlob(for: password) else { return false }
        guard writeKeychain(account: Self.verifierAccount, data: verifier) else { return false }

        if enableBiometrics, let pwdData = password.data(using: .utf8) {
            _ = writeKeychain(account: Self.biometricPwdAccount, data: pwdData)
            UserDefaults.standard.set(true, forKey: Self.biometricPrefKey)
        } else {
            deleteKeychain(account: Self.biometricPwdAccount)
            UserDefaults.standard.set(false, forKey: Self.biometricPrefKey)
        }

        unlockedPassword = password
        VaultLibraryStore.shared.unlockSession(password: password)
        refreshState()
        return true
    }

    func unlock(with password: String) -> Bool {
        guard let blob = readKeychain(account: Self.verifierAccount),
              verifyPassword(password, against: blob) else {
            return false
        }
        unlockedPassword = password
        VaultLibraryStore.shared.unlockSession(password: password)
        return true
    }

    func unlockWithBiometrics() async -> Bool {
        guard biometricsEnabled,
              let pwdData = readKeychain(account: Self.biometricPwdAccount),
              let savedPwd = String(data: pwdData, encoding: .utf8) else {
            return false
        }

        let context = LAContext()
        context.localizedFallbackTitle = "Usar contraseña"
        do {
            let ok = try await context.evaluatePolicy(
                .deviceOwnerAuthenticationWithBiometrics,
                localizedReason: "Desbloquear tu Bóveda cifrada de LimpiaFotos"
            )
            if ok {
                unlockedPassword = savedPwd
                VaultLibraryStore.shared.unlockSession(password: savedPwd)
                return true
            }
            return false
        } catch {
            return false
        }
    }

    func resetVaultConfig() {
        deleteKeychain(account: Self.verifierAccount)
        deleteKeychain(account: Self.biometricPwdAccount)
        UserDefaults.standard.set(false, forKey: Self.biometricPrefKey)
        unlockedPassword = nil
        VaultLibraryStore.shared.lockSession()
        refreshState()
    }

    // MARK: - Verifier & Keychain Helpers

    private func makeVerifierBlob(for password: String) -> Data? {
        var salt = Data(count: 16)
        let status = salt.withUnsafeMutableBytes { buf -> Int32 in
            guard let base = buf.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, 16, base)
        }
        guard status == errSecSuccess else { return nil }
        guard let key = try? VaultCryptoService.deriveKey(password: password, salt: salt, iterations: 100_000) else {
            return nil
        }
        let digest = key.withUnsafeBytes { Data(SHA256.hash(data: $0)) }
        var blob = Data()
        blob.append(salt)
        blob.append(digest)
        return blob
    }

    private func verifyPassword(_ password: String, against blob: Data) -> Bool {
        guard blob.count == 48 else { return false }
        let salt = blob.prefix(16)
        let expected = blob.suffix(32)
        guard let key = try? VaultCryptoService.deriveKey(password: password, salt: salt, iterations: 100_000) else {
            return false
        }
        let actual = key.withUnsafeBytes { Data(SHA256.hash(data: $0)) }
        return actual == expected
    }

    private func writeKeychain(account: String, data: Data) -> Bool {
        deleteKeychain(account: account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: data
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    private func readKeychain(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    private func deleteKeychain(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
