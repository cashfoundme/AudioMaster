import Foundation
import AVFoundation

struct ImportedTrack: Identifiable, Sendable {
    let id = UUID()
    let name: String
    let url: URL
    var offset: Double = 0
}

/// Stage provider files into app-owned storage before publishing them to the workspace.
/// This is deliberately independent of the document picker and the Mac connection.
enum AudioImport {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func stage(_ urls: [URL], in root: URL = FileManager.default.temporaryDirectory,
                      limit: Int) throws -> [ImportedTrack] {
        guard !urls.isEmpty else { throw Failure(message: "No audio files were returned by Files.") }
        guard urls.count <= limit else { throw Failure(message: "Select up to \(max(0, limit)) more audio files.") }
        let fm = FileManager.default
        var staged: [ImportedTrack] = []
        var folders: [URL] = []
        do {
            for source in urls {
                let access = source.startAccessingSecurityScopedResource()
                defer { if access { source.stopAccessingSecurityScopedResource() } }
                let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                folders.append(folder)
                let destination = folder.appendingPathComponent(source.lastPathComponent)
                var coordinatorError: NSError?
                var copyResult: Result<Void, Error>?
                NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: source, options: .withoutChanges, error: &coordinatorError) { readable in
                    copyResult = Result {
                        let metadata = try readable.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                        guard metadata.isRegularFile == true, let size = metadata.fileSize, size > 0,
                              size <= 512 * 1024 * 1024 else {
                            throw Failure(message: "File is empty, is not a regular file, or exceeds 512 MiB.")
                        }
                        try fm.copyItem(at: readable, to: destination)
                    }
                }
                do {
                    if let coordinatorError { throw coordinatorError }
                    guard let copyResult else { throw Failure(message: "Files did not provide a readable copy.") }
                    try copyResult.get()
                } catch {
                    throw Failure(message: "Could not import \(source.lastPathComponent): \(error.localizedDescription)")
                }
                staged.append(ImportedTrack(name: source.lastPathComponent, url: destination))
            }
            return staged
        } catch {
            for folder in folders { try? fm.removeItem(at: folder) }
            throw error
        }
    }
}

/// Decode only the first 30 seconds, in bounded buffers, using Apple's audio decoder.
/// The Mac then renders this excerpt through its existing mastering job API.
enum PreviewAudio {
    static func excerpt(_ source: URL, in root: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let fm = FileManager.default
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = folder.appendingPathComponent("preview.wav")
        do {
            let input = try AVAudioFile(forReading: source)
            let format = input.processingFormat
            guard format.sampleRate.isFinite, format.sampleRate > 0, input.length > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16384) else {
                throw AudioImport.Failure(message: "Could not decode a preview from this audio file.")
            }
            let writer = try AVAudioFile(forWriting: output, settings: format.settings,
                                         commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            var remaining = min(input.length, AVAudioFramePosition(format.sampleRate * 30))
            while remaining > 0 {
                try input.read(into: buffer, frameCount: AVAudioFrameCount(min(remaining, 16384)))
                guard buffer.frameLength > 0 else { break }
                try writer.write(from: buffer)
                remaining -= AVAudioFramePosition(buffer.frameLength)
            }
            guard writer.length > 0 else { throw AudioImport.Failure(message: "Preview audio is empty.") }
            return output
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
    }

    static func gain(loudness: Double, other: Double) -> Float {
        Float(pow(10.0, (min(loudness, other) - loudness) / 20.0))
    }
}
