import AppCore
import Foundation
import ServerKit

/// Upload and download of the full-size profile photo through the same attachment cipher and server calls as message
/// attachments (random key, chunked AES-GCM, SHA-256 of the ciphertext). The upload is kind `profile`.
enum FullPhotoTransfer {
    enum Failure: Error { case notAPhoto, tooBig, badID, badSize, badPixels }

    /// Complete file protection on iOS for the temporary plaintext.
    private static var protectedWrite: Data.WritingOptions {
        #if os(iOS)
        [.completeFileProtection]
        #else
        []
        #endif
    }

    private static func tempFile(in directory: URL, _ ext: String) -> URL {
        directory.appendingPathComponent("full-\(UUID().uuidString.lowercased()).\(ext)")
    }

    /// Encrypts and uploads `jpeg` (a JPEG of at most 2,000,000 bytes) and returns what a viewer needs to fetch it.
    static func upload(_ jpeg: Data, deps: MessagingDeps) async throws -> FullPhotoRef {
        guard let size = JPEGFrame.size(of: jpeg), size.width >= 1, size.height >= 1 else { throw Failure.notAPhoto }
        guard jpeg.count <= FullPhotoSizing.maxBytes else { throw Failure.tooBig }
        let fm = FileManager.default
        try fm.createDirectory(at: deps.mediaDirectory, withIntermediateDirectories: true)
        let plain = tempFile(in: deps.mediaDirectory, "jpg"), sealedFile = tempFile(in: deps.mediaDirectory, "enc")
        defer { try? fm.removeItem(at: plain); try? fm.removeItem(at: sealedFile) }
        try jpeg.write(to: plain, options: protectedWrite)
        let sealed = try deps.attachments.encrypt(file: plain, to: sealedFile)
        let uploaded = try await deps.server.uploadAttachment(try Data(contentsOf: sealedFile), kind: "profile")
        let ref = FullPhotoRef(id: uploaded.id, key: sealed.key, sha256: FullPhotoRef.hex(sealed.digest),
                               size: Int(sealed.cipherSize), w: size.width, h: size.height)
        guard ref.isValid else { throw Failure.badID }
        return ref
    }

    /// Downloads the ciphertext, checks its size and SHA-256, decrypts, and checks the result is a JPEG within 2 MB.
    static func download(_ ref: FullPhotoRef, deps: MessagingDeps) async throws -> Data {
        guard ref.isValid, let digest = ref.digest else { throw Failure.badID }
        // Ask for exactly the size the profile promised; the client rejects a longer body.
        let cipher = try await deps.server.downloadAttachment(id: ref.id, range: 0...(ref.size - 1))
        guard cipher.count == ref.size else { throw Failure.badSize }
        let fm = FileManager.default
        try fm.createDirectory(at: deps.mediaDirectory, withIntermediateDirectories: true)
        let sealedFile = tempFile(in: deps.mediaDirectory, "enc"), plain = tempFile(in: deps.mediaDirectory, "jpg")
        defer {
            try? fm.removeItem(at: sealedFile); try? fm.removeItem(at: plain)
            try? fm.removeItem(at: plain.appendingPathExtension("part"))
        }
        try cipher.write(to: sealedFile, options: protectedWrite)
        try deps.attachments.decrypt(file: sealedFile, to: plain, key: ref.key, digest: digest)
        let jpeg = try Data(contentsOf: plain)
        guard jpeg.count <= FullPhotoSizing.maxBytes else { throw Failure.tooBig }
        guard JPEGFrame.size(of: jpeg) != nil else { throw Failure.notAPhoto }
        guard FullPhotoPixels.isAcceptable(jpeg, ref: ref) else { throw Failure.badPixels }
        return jpeg
    }
}
