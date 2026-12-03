//
//  FileExtensions.swift
//  PlayCover
//

import AppKit
import Darwin
import Foundation
import UniformTypeIdentifiers

public extension FileManager {
    func delete(at url: URL) {
        var st = Darwin.stat()
        if Darwin.lstat(url.path, &st) == 0 {
            do {
                try FileManager.default.removeItem(atPath: url.path)
            } catch {
                PlayCoverDiagnostics.reportError(error)
            }
        }
    }
}

public extension NSOpenPanel {
    static func selectIPA(completion: @escaping (_ result: Result<URL, Error>) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [UTType(importedAs: "com.apple.itunes.ipa")]
        panel.canChooseFiles = true
        panel.begin { result in
            if result == .OK {
                if let url = panel.urls.first {
                    completion(.success(url))
                }
            }
        }
    }

    static func selectDylib(completion: @escaping (_ result: Result<URL, Error>) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [UTType(filenameExtension: "dylib") ?? .unixExecutable]
        panel.begin { result in
            if result == .OK {
                if let url = panel.urls.first {
                    completion(.success(url))
                }
            }
        }
    }
}
