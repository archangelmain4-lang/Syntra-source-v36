//
//  WindowCaptureManager.swift
//  Syntra
//
//  Screen/context capture for macOS 12.5+. Uses CoreGraphics + Vision so the
//  ⇧⌘O explain shortcut can read selected text or visible screen text without
//  depending on ScreenCaptureKit-only APIs.
//

import AppKit
import CoreGraphics
import Vision

struct CaptureTextResult {
    let text: String
    let boundingBoxRaw: CGRect
}

extension NSWorkspace {
    func windowBehindSyntra() -> (AXUIElement, CGWindowID)? {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        for window in windows {
            guard let ownerPID = window[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID != currentPID,
                  let layer = window[kCGWindowLayer as String] as? Int,
                  layer == 0,
                  let windowID = window[kCGWindowNumber as String] as? CGWindowID,
                  let boundsDict = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width > 80,
                  bounds.height > 60 else { continue }

            let appElement = AXUIElementCreateApplication(ownerPID)
            return (appElement, windowID)
        }

        return nil
    }
}

class WindowCaptureManager {
    static let shared = WindowCaptureManager()
    private init() {}

    func captureMainDisplay() async -> CGImage? {
        if let image = CGWindowListCreateImage(.infinite, [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID, [.bestResolution, .nominalResolution]) {
            return image
        }
        return CGDisplayCreateImage(CGMainDisplayID())
    }

    /// Captures the real app/window underneath Syntra without hiding the Syntra
    /// overlay. This removes the visible flicker from ⇧⌘O while still giving AI
    /// the website/document/image the user is looking at.
    func captureWindowBehindSyntra() async -> CGImage? {
        guard let (_, windowID) = NSWorkspace.shared.windowBehindSyntra() else { return nil }
        return CGWindowListCreateImage(
            .null,
            [.optionIncludingWindow],
            windowID,
            [.bestResolution, .nominalResolution, .boundsIgnoreFraming]
        )
    }

    func performOCR(on image: CGImage) async -> [CaptureTextResult] {
        await withCheckedContinuation { continuation in
            let request = VNRecognizeTextRequest { request, error in
                guard error == nil,
                      let observations = request.results as? [VNRecognizedTextObservation] else {
                    continuation.resume(returning: [])
                    return
                }

                let results = observations.compactMap { observation -> CaptureTextResult? in
                    guard let text = observation.topCandidates(1).first?.string,
                          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                    return CaptureTextResult(text: text, boundingBoxRaw: observation.boundingBox)
                }
                continuation.resume(returning: results)
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true

            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try handler.perform([request])
                } catch {
                    continuation.resume(returning: [])
                }
            }
        }
    }

    func captureAndProcessText() async throws -> [CaptureTextResult] {
        guard let image = await captureMainDisplay() else { return [] }
        return await performOCR(on: image)
    }
}
