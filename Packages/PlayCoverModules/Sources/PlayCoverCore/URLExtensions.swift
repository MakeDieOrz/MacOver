//
//  URLExtensions.swift
//  PlayCover
//

import AppKit
import CryptoKit
import Foundation
import SwiftUI

public extension String {
    var esc: String {
        let esc = ["\\", "\"", "'", " ", "(", ")", "[", "]", "{", "}", "&", "|",
                   ";", "<", ">", "`", "$", "!", "*", "?", "#", "~", "="]
        var str = self
        for char in esc {
            str = str.replacingOccurrences(of: char, with: "\\" + char)
        }
        // Issue #15: escape/neutralize ASCII control characters so newlines/CR/tabs/NUL cannot split shell commands.
        var sanitized = ""
        sanitized.reserveCapacity(str.count)
        for scalar in str.unicodeScalars {
            switch scalar.value {
            case 0x0A:
                sanitized.append("\\n")
            case 0x0D:
                sanitized.append("\\r")
            case 0x09:
                sanitized.append("\\t")
            case 0x00..<0x20, 0x7F:
                sanitized.append(String(format: "\\x%02x", scalar.value))
            default:
                sanitized.unicodeScalars.append(scalar)
            }
        }
        return sanitized
    }

    func copyToClipBoard(transient: Bool = false) {
        let pasteBoard = NSPasteboard.general
        pasteBoard.clearContents()
        guard transient else {
            pasteBoard.setString(self, forType: .string)
            return
        }
        let item = NSPasteboardItem()
        item.setString(self, forType: .string)
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pasteBoard.writeObjects([item])
    }
}

public extension URL {
    var esc: String {
        path.esc
    }

    var isDirectory: Bool {
        (try? resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    var sha256: String? {
        do {
            let handle = try FileHandle(forReadingFrom: self)
            defer { try? handle.close() }

            var hasher = SHA256()
            let chunkSize = 4 * 1024 * 1024
            while true {
                let shouldContinue = try autoreleasepool { () -> Bool in
                    guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                        return false
                    }
                    hasher.update(data: chunk)
                    return true
                }
                if !shouldContinue {
                    break
                }
            }
            return hasher.finalize()
                .map { String(format: "%02hhx", $0) }
                .joined()
        } catch {
            return nil
        }
    }

    func openInFinder() {
        if isDirectory {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
        } else {
            showInFinderAndSelectLastComponent()
        }
    }

    func showInFinder() {
        if isDirectory {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([self])
        }
    }

    func showInFinderAndSelectLastComponent() {
        NSWorkspace.shared.activateFileViewerSelecting([self])
    }

    func fixExecutable() throws {
        var attributes = [FileAttributeKey: Any]()
        attributes[.posixPermissions] = 0o755
        try FileManager.default.setAttributes(attributes, ofItemAtPath: path)
    }

    // Wraps NSFileEnumerator since the geniuses at corelibs-foundation decided it should be completely untyped
    func enumerateContents(blocking: Bool = true,
                           includingPropertiesForKeys keys: [URLResourceKey]? = nil,
                           options: FileManager.DirectoryEnumerationOptions? = nil,
                           _ callback: @escaping @Sendable (URL, URLResourceValues) throws -> Void) {
        let resourceKeys = keys ?? [.isRegularFileKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: self,
            includingPropertiesForKeys: resourceKeys,
            options: options ?? [.skipsHiddenFiles, .skipsPackageDescendants]) else {
            return
        }

        let queue = OperationQueue()
        queue.name = "app.makedie.MacOver.URLExtension"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 15

        let keySet = Set(resourceKeys)
        for case let fileURL as URL in enumerator {
            queue.addOperation {
                do {
                    try callback(fileURL, fileURL.resourceValues(forKeys: keySet))
                } catch {
                    // Don't show error, as there could be many files within the folder
                    // that would fail the callback
                    print(error)
                }
            }
        }

        if blocking {
            queue.waitUntilAllOperationsAreFinished()
        }
    }

    func appendingEscapedPathComponent(_ pathComponent: String) -> URL {
        let esc = [("/", ":")]

        var newPathComponent = pathComponent

        for (find, replace) in esc {
            newPathComponent = newPathComponent.replacingOccurrences(of: find, with: replace)
        }
        if newPathComponent.isEmpty || newPathComponent == "." || newPathComponent == ".." {
            newPathComponent = "_"
        }

        return self.appendingPathComponent(newPathComponent)
    }

    func setBinaryPosixPermissions(_ permissions: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: path)
    }

    func isValidRemoteWebURL(requireHTTPS: Bool = false) -> Bool {
        guard let scheme = scheme?.lowercased(),
              let host = host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty else {
            return false
        }
        return requireHTTPS ? (scheme == "https") : (scheme == "https" || scheme == "http")
    }
}
