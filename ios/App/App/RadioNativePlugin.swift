import Foundation
import UIKit
import AVFoundation
import Speech
import SwiftUI
import Translation
import Capacitor

// RadioNative: local Capacitor plugin for Radio Deutsch v2.
// - Records the live stream natively (URLSession -> file in Documents/Recordings)
// - Lists / deletes / shares recordings (share sheet with the real file)
// - Transcribes a recording with SFSpeechRecognizer (de-DE, on-device when supported)
// - Translates German -> Arabic with the iOS Translation framework (on-device)
// Everything is free, on-device, and needs no API key or server.

@objc(RadioNativePlugin)
public class RadioNativePlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "RadioNativePlugin"
    public let jsName = "RadioNative"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "startRecording", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "stopRecording", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "listRecordings", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "deleteRecording", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "shareRecording", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "transcribe", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "translate", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "fetchText", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "streamTitle", returnType: CAPPluginReturnPromise)
    ]

    private var recorder: StreamRecorder?
    private var translationModel: TranslationModel?
    private var translationHost: UIViewController?
    private var speechTask: SFSpeechRecognitionTask?

    // MARK: - Paths

    private func recordingsDir() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func safeFileURL(_ fileName: String) -> URL {
        // Never allow path traversal from JS.
        return recordingsDir().appendingPathComponent((fileName as NSString).lastPathComponent)
    }

    // MARK: - Recording

    @objc func startRecording(_ call: CAPPluginCall) {
        guard recorder == nil else {
            call.reject("Aufnahme läuft bereits. / Recording already in progress.")
            return
        }
        guard let urlString = call.getString("url"), let url = URL(string: urlString) else {
            call.reject("Keine gültige Sender-URL. / Invalid station URL.")
            return
        }
        let stationName = call.getString("stationName") ?? "Radio"
        let programTitle = call.getString("programTitle") ?? ""
        let rec = StreamRecorder(directory: recordingsDir(), stationName: stationName, programTitle: programTitle)
        recorder = rec
        rec.start(url: url) { [weak self] errorMessage in
            DispatchQueue.main.async {
                if let errorMessage = errorMessage {
                    self?.recorder = nil
                    call.reject(errorMessage)
                } else {
                    call.resolve(["recording": true, "stationName": stationName])
                }
            }
        }
    }

    @objc func stopRecording(_ call: CAPPluginCall) {
        guard let rec = recorder else {
            call.reject("Keine laufende Aufnahme. / No recording in progress.")
            return
        }
        recorder = nil
        rec.stop { result in
            DispatchQueue.main.async {
                switch result {
                case .success(let info):
                    call.resolve(info)
                case .failure(let error):
                    call.reject(error.localizedDescription)
                }
            }
        }
    }

    @objc func listRecordings(_ call: CAPPluginCall) {
        let dir = recordingsDir()
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .creationDateKey])) ?? []
        var items: [[String: Any]] = []
        for file in files {
            let ext = file.pathExtension.lowercased()
            guard ["mp3", "aac", "m4a"].contains(ext) else { continue }
            var item: [String: Any] = [
                "fileName": file.lastPathComponent,
                "path": file.absoluteString,
                "format": ext.uppercased()
            ]
            if let attrs = try? fm.attributesOfItem(atPath: file.path) {
                item["sizeBytes"] = (attrs[.size] as? NSNumber)?.intValue ?? 0
                if let created = attrs[.creationDate] as? Date {
                    item["createdAt"] = ISO8601DateFormatter().string(from: created)
                }
            }
            // Sidecar JSON written at stop time carries station/date/duration.
            let sidecar = file.deletingPathExtension().appendingPathExtension("json")
            if let data = try? Data(contentsOf: sidecar),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                for (key, value) in obj { item[key] = value }
            }
            if item["stationName"] == nil {
                item["stationName"] = file.deletingPathExtension().lastPathComponent
            }
            items.append(item)
        }
        items.sort { (($0["createdAt"] as? String) ?? "") > (($1["createdAt"] as? String) ?? "") }
        call.resolve(["recordings": items])
    }

    @objc func deleteRecording(_ call: CAPPluginCall) {
        guard let fileName = call.getString("fileName") else {
            call.reject("Kein Dateiname. / No file name.")
            return
        }
        let file = safeFileURL(fileName)
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: file.deletingPathExtension().appendingPathExtension("json"))
        call.resolve(["deleted": true])
    }

    @objc func shareRecording(_ call: CAPPluginCall) {
        guard let fileName = call.getString("fileName") else {
            call.reject("Kein Dateiname. / No file name.")
            return
        }
        let file = safeFileURL(fileName)
        guard FileManager.default.fileExists(atPath: file.path) else {
            call.reject("Datei nicht gefunden. / File not found.")
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let presenter = self?.bridge?.viewController else {
                call.reject("Teilen nicht möglich. / Sharing unavailable.")
                return
            }
            let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
            if let popover = sheet.popoverPresentationController {
                popover.sourceView = presenter.view
                popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
            }
            presenter.present(sheet, animated: true) {
                call.resolve(["shared": true])
            }
        }
    }

    // MARK: - Transcription (Speech framework, de-DE)

    @objc func transcribe(_ call: CAPPluginCall) {
        guard let fileName = call.getString("fileName") else {
            call.reject("Kein Dateiname. / No file name.")
            return
        }
        let file = safeFileURL(fileName)
        guard FileManager.default.fileExists(atPath: file.path) else {
            call.reject("Datei nicht gefunden. / File not found.")
            return
        }
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            guard let self = self else { return }
            guard status == .authorized else {
                call.reject("Spracherkennung nicht erlaubt. Bitte in den iOS-Einstellungen erlauben. / Speech recognition not authorized. Please allow it in iOS Settings.")
                return
            }
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "de-DE")), recognizer.isAvailable else {
                call.reject("Deutsche Spracherkennung ist auf diesem Gerät nicht verfügbar. / German speech recognition is not available on this device.")
                return
            }
            let request = SFSpeechURLRecognitionRequest(url: file)
            request.shouldReportPartialResults = true
            request.addsPunctuation = true
            if recognizer.supportsOnDeviceRecognition {
                request.requiresOnDeviceRecognition = true
            }

            // Merge word segments by timestamp: partial results are cumulative,
            // and the final result can occasionally contain only the remainder.
            var segmentsByTime: [Int: [String: Any]] = [:]
            var finished = false
            let lock = NSLock()

            func finish(_ errorMessage: String?) {
                lock.lock()
                if finished { lock.unlock(); return }
                finished = true
                let segments = segmentsByTime.values.sorted {
                    (($0["start"] as? Double) ?? 0) < (($1["start"] as? Double) ?? 0)
                }
                lock.unlock()
                self.speechTask?.cancel()
                self.speechTask = nil
                if segments.isEmpty {
                    call.reject(errorMessage ?? "Kein Text erkannt. Bitte eine Aufnahme mit Sprache versuchen (1–5 Minuten). / No speech recognized. Try a recording with speech (1–5 minutes).")
                } else {
                    call.resolve([
                        "segments": segments,
                        "onDevice": recognizer.supportsOnDeviceRecognition,
                        "warning": errorMessage ?? ""
                    ])
                }
            }

            // Generous timeout so a long file never hangs forever.
            let asset = AVURLAsset(url: file)
            Task {
                var seconds = 0.0
                if let duration = try? await asset.load(.duration) {
                    seconds = CMTimeGetSeconds(duration)
                }
                let timeout = min(600.0, max(90.0, seconds * 2.0 + 30.0))
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    finish("Zeitüberschreitung bei der Transkription. / Transcription timed out.")
                }
            }

            self.speechTask = recognizer.recognitionTask(with: request) { result, error in
                if let result = result {
                    lock.lock()
                    for segment in result.bestTranscription.segments {
                        let key = Int((segment.timestamp * 100).rounded())
                        segmentsByTime[key] = [
                            "text": segment.substring,
                            "start": segment.timestamp,
                            "duration": segment.duration
                        ]
                    }
                    lock.unlock()
                    if result.isFinal {
                        finish(nil)
                        return
                    }
                }
                if let error = error {
                    finish("Transkription fehlgeschlagen: \(error.localizedDescription) / Transcription failed.")
                }
            }
        }
    }

    // MARK: - Translation (Translation framework, de -> ar, on-device)

    @objc func translate(_ call: CAPPluginCall) {
        let texts = call.getArray("texts", String.self) ?? []
        if texts.isEmpty {
            call.resolve(["translations": [String]()])
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let presenter = self.bridge?.viewController else {
                call.reject("Übersetzung nicht möglich. / Translation unavailable.")
                return
            }
            let model = TranslationModel(texts: texts) { [weak self] translations, errorMessage in
                DispatchQueue.main.async {
                    self?.translationHost?.dismiss(animated: true)
                    self?.translationHost = nil
                    self?.translationModel = nil
                    if let translations = translations {
                        call.resolve(["translations": translations])
                    } else {
                        call.reject(errorMessage ?? "Übersetzung fehlgeschlagen. / Translation failed.")
                    }
                }
            }
            let host = UIHostingController(rootView: TranslationHostView(model: model))
            host.modalPresentationStyle = .formSheet
            host.isModalInPresentation = true
            self.translationModel = model
            self.translationHost = host
            presenter.present(host, animated: true) {
                // Setting the configuration starts .translationTask; the system
                // may ask once to download the German/Arabic language packs.
                model.configuration = TranslationSession.Configuration(
                    source: Locale.Language(identifier: "de"),
                    target: Locale.Language(identifier: "ar")
                )
            }
            // Never hang forever if the download prompt is ignored.
            DispatchQueue.main.asyncAfter(deadline: .now() + 300) { [weak model] in
                model?.finish(nil, "Zeitüberschreitung bei der Übersetzung. Bitte Sprachpakete herunterladen und erneut versuchen. / Translation timed out. Please download the language packs and try again.")
            }
        }
    }

    // MARK: - Live program title helpers

    /// Generic GET returning body text (no CORS limits) for broadcaster
    /// schedule APIs, e.g. the ORF Audio API.
    @objc func fetchText(_ call: CAPPluginCall) {
        guard let urlString = call.getString("url"), let url = URL(string: urlString),
              url.scheme == "https" || url.scheme == "http" else {
            call.reject("Keine gültige URL. / Invalid URL.")
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("RadioDeutsch/2.3 (iOS)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error = error {
                call.reject("Abruf fehlgeschlagen: \(error.localizedDescription) / Fetch failed.")
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            var body = ""
            if let data = data {
                body = String(data: data.prefix(2 * 1024 * 1024), encoding: .utf8) ?? ""
            }
            call.resolve(["status": status, "body": body])
        }.resume()
    }

    /// Reads the ICY metadata block of a live stream and returns its
    /// StreamTitle (current program on talk stations, song on music ones).
    @objc func streamTitle(_ call: CAPPluginCall) {
        guard let urlString = call.getString("url"), let url = URL(string: urlString) else {
            call.reject("Keine gültige Sender-URL. / Invalid station URL.")
            return
        }
        let fetcher = IcyTitleFetcher()
        fetcher.fetch(url: url) { title in
            if let title = title, !title.isEmpty {
                call.resolve(["title": title])
            } else {
                call.reject("Kein Streamtitel. / No stream title.")
            }
        }
    }
}

// MARK: - Stream recorder (URLSession data task -> file)

private final class StreamRecorder: NSObject, URLSessionDataDelegate {
    private let directory: URL
    private let stationName: String
    private let programTitle: String
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var handle: FileHandle?
    private var fileURL: URL?
    private var format = "MP3"
    private var startedAt = Date()
    private var bytesWritten: Int64 = 0
    private var startCompletion: ((String?) -> Void)?
    private var stopCompletion: ((Result<[String: Any], Error>) -> Void)?
    private var stopped = false
    private let lock = NSLock()

    init(directory: URL, stationName: String, programTitle: String = "") {
        self.directory = directory
        self.stationName = stationName
        self.programTitle = programTitle
        super.init()
    }

    func start(url: URL, completion: @escaping (String?) -> Void) {
        startCompletion = completion
        startedAt = Date()
        var request = URLRequest(url: url)
        request.setValue("RadioDeutsch/2.0 (iOS)", forHTTPHeaderField: "User-Agent")
        // No Icy-MetaData header: the stream stays clean audio bytes.
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        task = session?.dataTask(with: request)
        task?.resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            completionHandler(.cancel)
            finishStart("Sender antwortet mit Fehler \(http.statusCode). / Station returned error \(http.statusCode).")
            return
        }
        let mime = (response.mimeType ?? "").lowercased()
        let ext: String
        if mime.contains("aac") || mime.contains("mp4") {
            ext = "aac"; format = "AAC"
        } else {
            // audio/mpeg and everything else from these stations is MP3.
            ext = "mp3"; format = "MP3"
        }
        let stamp = Self.fileStamp()
        let base = "\(Self.sanitize(stationName))-\(stamp)"
        let file = directory.appendingPathComponent(base).appendingPathExtension(ext)
        FileManager.default.createFile(atPath: file.path, contents: nil)
        do {
            handle = try FileHandle(forWritingTo: file)
            fileURL = file
            completionHandler(.allow)
            finishStart(nil)
        } catch {
            completionHandler(.cancel)
            finishStart("Datei konnte nicht erstellt werden. / Could not create recording file.")
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        defer { lock.unlock() }
        if stopped { return }
        do {
            try handle?.write(contentsOf: data)
            bytesWritten += Int64(data.count)
            if bytesWritten > 200 * 1024 * 1024 { // ~3.5 hours at 128 kbit/s safety cap
                task?.cancel()
            }
        } catch {
            task?.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // If the stream ends/errors on its own while recording, finalize the file.
        lock.lock()
        let alreadyStopped = stopped
        lock.unlock()
        if !alreadyStopped && startCompletion == nil && fileURL != nil {
            // Keep the partial recording; JS stop will finalize metadata.
            try? handle?.close()
            handle = nil
        } else if let error = error, startCompletion != nil {
            finishStart("Aufnahme konnte nicht gestartet werden: \(error.localizedDescription) / Could not start recording.")
        }
    }

    private func finishStart(_ errorMessage: String?) {
        let completion = startCompletion
        startCompletion = nil
        completion?(errorMessage)
    }

    func stop(completion: @escaping (Result<[String: Any], Error>) -> Void) {
        lock.lock()
        stopped = true
        lock.unlock()
        task?.cancel()
        session?.invalidateAndCancel()
        try? handle?.close()
        handle = nil

        guard let file = fileURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let size = (attrs[.size] as? NSNumber)?.intValue, size > 0 else {
            if let file = fileURL { try? FileManager.default.removeItem(at: file) }
            completion(.failure(NSError(domain: "RadioNative", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Aufnahme ist leer. Bitte erneut versuchen. / Recording is empty. Please try again."
            ])))
            return
        }

        let duration = Date().timeIntervalSince(startedAt)
        var info: [String: Any] = [
            "fileName": file.lastPathComponent,
            "path": file.absoluteString,
            "stationName": stationName,
            "createdAt": ISO8601DateFormatter().string(from: startedAt),
            "durationSec": duration,
            "format": format,
            "sizeBytes": size
        ]
        if !programTitle.isEmpty {
            info["programTitle"] = programTitle
            info["title"] = "\(stationName) — \(programTitle)"
        }
        if let data = try? JSONSerialization.data(withJSONObject: info) {
            try? data.write(to: file.deletingPathExtension().appendingPathExtension("json"))
        }
        completion(.success(info))
    }

    private static func sanitize(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics
        let mapped = name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let collapsed = String(mapped).replacingOccurrences(of: "--+", with: "-", options: .regularExpression)
        return collapsed.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    private static func fileStamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: Date())
    }
}

// MARK: - Translation hosting (SwiftUI .translationTask bridge for UIKit)

private final class TranslationModel: ObservableObject {
    @Published var configuration: TranslationSession.Configuration?
    private let texts: [String]
    private let completion: ([String]?, String?) -> Void
    private var done = false
    private let lock = NSLock()

    init(texts: [String], completion: @escaping ([String]?, String?) -> Void) {
        self.texts = texts
        self.completion = completion
    }

    func finish(_ translations: [String]?, _ errorMessage: String?) {
        lock.lock()
        if done { lock.unlock(); return }
        done = true
        lock.unlock()
        completion(translations, errorMessage)
    }

    func run(_ session: TranslationSession) async {
        do {
            // Prompts once to download the de/ar language packs if needed.
            try await session.prepareTranslation()
            let requests = texts.enumerated().map { index, text in
                TranslationSession.Request(sourceText: text, clientIdentifier: String(index))
            }
            var output = [String](repeating: "", count: texts.count)
            for try await response in session.translate(batch: requests) {
                if let id = response.clientIdentifier, let index = Int(id), output.indices.contains(index) {
                    output[index] = response.targetText
                }
            }
            finish(output, nil)
        } catch {
            finish(nil, "Übersetzung fehlgeschlagen: \(error.localizedDescription) / Translation failed. If asked, please download the German and Arabic language packs.")
        }
    }
}

private struct TranslationHostView: View {
    @ObservedObject var model: TranslationModel

    var body: some View {
        VStack(spacing: 16) {
            ProgressView()
            Text("Übersetze ins Arabische…")
                .font(.headline)
            Text("Translating to Arabic… Falls iOS nach dem Herunterladen der Sprachpakete fragt, bitte erlauben.")
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
        }
        .padding(24)
        .translationTask(model.configuration) { session in
            await model.run(session)
        }
    }
}


// MARK: - ICY StreamTitle fetcher

private final class IcyTitleFetcher: NSObject, URLSessionDataDelegate {
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var completion: ((String?) -> Void)?
    private var metaint = 0
    private var buffer = Data()
    private var finished = false
    private let lock = NSLock()

    func fetch(url: URL, completion: @escaping (String?) -> Void) {
        self.completion = completion
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("RadioDeutsch/2.3 (iOS)", forHTTPHeaderField: "User-Agent")
        request.setValue("1", forHTTPHeaderField: "Icy-MetaData")
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        task = session?.dataTask(with: request)
        task?.resume()
        // Hard stop: metadata block arrives within the first ~16-32 KB.
        DispatchQueue.global().asyncAfter(deadline: .now() + 25) { [weak self] in
            self?.finish(nil)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse {
            if !(200...299).contains(http.statusCode) {
                completionHandler(.cancel)
                finish(nil)
                return
            }
            for (key, value) in http.allHeaderFields {
                if (key as? String)?.lowercased() == "icy-metaint",
                   let text = value as? String, let parsed = Int(text) {
                    metaint = parsed
                }
            }
        }
        if metaint <= 0 {
            completionHandler(.cancel)
            finish(nil)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        buffer.append(data)
        let needed = metaint + 1
        var title: String? = nil
        var done = false
        if buffer.count > needed {
            let metaLength = Int(buffer[metaint]) * 16
            if metaLength == 0 {
                done = true // empty metadata block
            } else if buffer.count >= needed + metaLength {
                let meta = buffer.subdata(in: needed..<(needed + metaLength))
                let text = String(data: meta, encoding: .utf8)
                    ?? String(data: meta, encoding: .isoLatin1) ?? ""
                title = Self.parseStreamTitle(text)
                done = true
            }
        }
        lock.unlock()
        if done { finish(title) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(nil)
    }

    private func finish(_ title: String?) {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        let completion = self.completion
        self.completion = nil
        lock.unlock()
        task?.cancel()
        session?.invalidateAndCancel()
        completion?(title)
    }

    private static func parseStreamTitle(_ meta: String) -> String? {
        guard let start = meta.range(of: "StreamTitle='") else { return nil }
        let rest = meta[start.upperBound...]
        if let end = rest.range(of: "';") {
            return String(rest[..<end.lowerBound])
        }
        if let end = rest.range(of: "'") {
            return String(rest[..<end.lowerBound])
        }
        return String(rest).trimmingCharacters(in: CharacterSet(charactersIn: "\0 "))
    }
}
