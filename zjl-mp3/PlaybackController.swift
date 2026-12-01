//
//  PlaybackController.swift
//  zjl-mp3
//
//  Created by ZhangJinglin on 2026/3/15.
//

import AVFoundation
import Combine
import Foundation
import MediaPlayer
import SwiftUI
import UIKit

final class PlaybackController: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let supportedPlaybackRates: [Float] = [1.0, 1.25, 1.5, 1.75, 2.0]
    private static let supportedAudioExtensions: Set<String> = ["mp3", "m4a", "wma"]

    private struct PlaybackResumeState: Codable {
        let folderPath: String
        let trackPath: String
        let trackIndex: Int
        let currentTime: Double
        let playbackRate: Float
    }

    @Published var playlist: [URL] = []
    @Published var currentIndex: Int? = nil
    @Published var isPlaying: Bool = false
    @Published var progress: Double = 0
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var playbackRate: Float = 1.5
    @Published var isPreparingTrack: Bool = false
    @Published var errorMessage: String? = nil

    private let bookmarkKey = "folderBookmark"
    private let playbackStateKey = "playbackResumeState"
    private var audioPlayer: AVAudioPlayer?
    private var progressTimer: Timer?
    private var folderURL: URL?
    private var isAccessingFolder = false
    private var remoteCommandsConfigured = false
    private var pendingResumeState: PlaybackResumeState?
    private var prepareTask: Task<Void, Never>?
    private var prepareGeneration: Int = 0
    private var pendingAutoplay: Bool = false
    private var activeTempPlaybackURL: URL?

    var folderDisplayName: String {
        if let folderURL = folderURL {
            return folderURL.lastPathComponent
        }
        return "No folder selected"
    }

    override init() {
        super.init()
        cleanupWMACacheDirectory()
        configureAudioSession()
        configureRemoteCommands()
        pendingResumeState = loadPersistedPlaybackState()
    }

    func restoreBookmarkIfNeeded() {
        guard folderURL == nil, let data = UserDefaults.standard.data(forKey: bookmarkKey) else {
            return
        }

        var isStale = false
        do {
            let url = try URL(resolvingBookmarkData: data,
                              options: [],
                              relativeTo: nil,
                              bookmarkDataIsStale: &isStale)
            if isStale {
                saveBookmark(for: url)
            }
            loadFolder(url: url)
        } catch {
            errorMessage = "Failed to restore folder access: \(error.localizedDescription)"
        }
    }

    func loadFolder(url: URL) {
        stop()
        errorMessage = nil
        stopAccessingFolderIfNeeded()
        if pendingResumeState?.folderPath != url.path {
            clearPersistedPlaybackState()
        }
        folderURL = url
        startAccessingFolderIfNeeded()
        saveBookmark(for: url)

        do {
            playlist = try loadAudioFiles(in: url)
        } catch {
            playlist = []
            errorMessage = "Failed to load folder: \(error.localizedDescription)"
        }

        if !playlist.isEmpty {
            currentIndex = 0
            prepareCurrentItem()
            restorePlaybackStateIfPossible()
        } else {
            currentIndex = nil
            clearPersistedPlaybackState()
        }
    }

    func play() {
        configureAudioSession()
        guard let player = audioPlayer else {
            if isPreparingTrack {
                pendingAutoplay = true
                return
            }
            prepareCurrentItem(autoplay: true)
            return
        }
        player.play()
        isPlaying = player.isPlaying
        startProgressTimer()
        updateNowPlayingInfo()
    }

    func pause() {
        pendingAutoplay = false
        audioPlayer?.pause()
        isPlaying = false
        stopProgressTimer()
        updateNowPlayingInfo()
        savePlaybackState()
    }

    func skipToNextAndDeleteCurrent() {
        guard let index = currentIndex, index < playlist.count else { return }

        audioPlayer?.stop()
        audioPlayer = nil
        stopProgressTimer()
        isPlaying = false

        consumeTrack(at: index, shouldAutoplayNext: true)
    }

    func previous() {
        guard let index = currentIndex else { return }
        let prevIndex = index - 1
        guard prevIndex >= 0 else {
            seek(to: 0)
            return
        }
        currentIndex = prevIndex
        prepareCurrentItem(autoplay: true)
    }

    func playItem(at index: Int) {
        guard index >= 0, index < playlist.count else { return }
        currentIndex = index
        prepareCurrentItem(autoplay: true)
    }

    func seek(to progress: Double) {
        guard let player = audioPlayer, player.duration > 0 else { return }
        let target = player.duration * progress
        player.currentTime = target
        self.progress = progress
        self.currentTime = player.currentTime
        updateNowPlayingInfo()
        savePlaybackState()
    }

    func skipForward(seconds: Double) {
        guard let player = audioPlayer, player.duration > 0 else { return }
        let target = min(player.currentTime + seconds, player.duration)
        player.currentTime = target
        progress = target / player.duration
        currentTime = player.currentTime
        duration = player.duration
        updateNowPlayingInfo()
        savePlaybackState()
    }

    func setPlaybackRate(_ rate: Float) {
        guard Self.supportedPlaybackRates.contains(rate) else { return }
        playbackRate = rate
        audioPlayer?.rate = rate
        updateNowPlayingInfo()
        savePlaybackState()
    }

    func savePlaybackState() {
        guard let folderURL,
              let index = currentIndex,
              index >= 0,
              index < playlist.count else {
            clearPersistedPlaybackState()
            return
        }

        let trackURL = playlist[index]
        let state = PlaybackResumeState(
            folderPath: folderURL.path,
            trackPath: trackURL.path,
            trackIndex: index,
            currentTime: currentTime,
            playbackRate: playbackRate
        )

        do {
            let data = try JSONEncoder().encode(state)
            UserDefaults.standard.set(data, forKey: playbackStateKey)
            pendingResumeState = state
        } catch {
            errorMessage = "Failed to save playback position: \(error.localizedDescription)"
        }
    }

    func handleScenePhaseChange(_ scenePhase: ScenePhase) {
        switch scenePhase {
        case .inactive, .background:
            savePlaybackState()
        case .active:
            restorePlaybackStateIfPossible()
        @unknown default:
            break
        }
    }

    func stop() {
        prepareTask?.cancel()
        prepareTask = nil
        prepareGeneration += 1
        isPreparingTrack = false
        pendingAutoplay = false
        audioPlayer?.stop()
        audioPlayer = nil
        cleanupActiveTempFile()
        isPlaying = false
        progress = 0
        currentTime = 0
        duration = 0
        stopProgressTimer()
        clearNowPlayingInfo()
    }

    // MARK: - AVAudioPlayerDelegate

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        guard let index = currentIndex, index < playlist.count else { return }
        consumeTrack(at: index, shouldAutoplayNext: true)
    }

    // MARK: - Private

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            do {
                try session.setCategory(.playback, mode: .default, options: [.allowAirPlay, .allowBluetoothA2DP])
            } catch {
                // Fallback for devices/OSes that reject the options.
                try session.setCategory(.playback, mode: .default, options: [])
            }
            try session.setActive(true)
        } catch {
            errorMessage = "Audio session error: \(error.localizedDescription)"
        }
    }

    private func loadAudioFiles(in folderURL: URL) throws -> [URL] {
        let files = try FileManager.default.contentsOfDirectory(at: folderURL,
                                                               includingPropertiesForKeys: nil,
                                                               options: [.skipsHiddenFiles])
        let audioFiles = files.filter { Self.supportedAudioExtensions.contains($0.pathExtension.lowercased()) }
        return audioFiles.sorted { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }
    }

    private func prepareCurrentItem(autoplay: Bool = false, resumeTime: Double? = nil) {
        guard let index = currentIndex, index < playlist.count else { return }
        let url = playlist[index]

        prepareTask?.cancel()
        prepareTask = nil
        prepareGeneration += 1
        let generation = prepareGeneration

        audioPlayer?.stop()
        audioPlayer = nil
        stopProgressTimer()
        cleanupActiveTempFile()
        isPlaying = false
        progress = 0
        currentTime = 0
        duration = 0
        errorMessage = nil
        pendingAutoplay = autoplay

        if url.pathExtension.lowercased() == "wma" {
            isPreparingTrack = true
            let tempURL = makeWMATempURL(for: url)
            prepareTask = Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    try Self.transcodeWMAToWAV(sourceURL: url, destinationURL: tempURL)
                } catch {
                    await MainActor.run {
                        guard let self, self.prepareGeneration == generation else { return }
                        self.isPreparingTrack = false
                        self.pendingAutoplay = false
                        self.errorMessage = error.localizedDescription
                    }
                    return
                }

                await MainActor.run {
                    guard let self, self.prepareGeneration == generation else {
                        try? FileManager.default.removeItem(at: tempURL)
                        return
                    }
                    self.isPreparingTrack = false
                    self.activeTempPlaybackURL = tempURL
                    self.loadPreparedAudioPlayer(from: tempURL,
                                                 displayURL: url,
                                                 autoplay: self.pendingAutoplay,
                                                 resumeTime: resumeTime)
                }
            }
            return
        }

        isPreparingTrack = false
        loadPreparedAudioPlayer(from: url, displayURL: url, autoplay: autoplay, resumeTime: resumeTime)
    }

    private func loadPreparedAudioPlayer(from playableURL: URL,
                                         displayURL: URL,
                                         autoplay: Bool,
                                         resumeTime: Double?) {
        do {
            let player = try AVAudioPlayer(contentsOf: playableURL)
            player.enableRate = true
            player.rate = playbackRate
            player.delegate = self
            player.prepareToPlay()
            audioPlayer = player

            if let resumeTime, player.duration > 0 {
                let safeDuration = max(player.duration - 1, 0)
                let restoredTime = min(max(resumeTime, 0), safeDuration)
                player.currentTime = restoredTime
                currentTime = restoredTime
                progress = restoredTime / player.duration
            } else {
                progress = 0
                currentTime = 0
            }

            duration = player.duration
            updateNowPlayingInfo()

            if autoplay {
                pendingAutoplay = false
                play()
            }
        } catch {
            pendingAutoplay = false
            errorMessage = "Failed to load file: \(displayURL.lastPathComponent)"
        }
    }

    private nonisolated static func transcodeWMAToWAV(sourceURL: URL, destinationURL: URL) throws {
        let fm = FileManager.default
        let dir = destinationURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        if fm.fileExists(atPath: destinationURL.path) {
            try? fm.removeItem(at: destinationURL)
        }

        var errorBuffer = [CChar](repeating: 0, count: 512)
        let status = sourceURL.path.withCString { inputPtr in
            destinationURL.path.withCString { outputPtr in
                wma_transcode_to_wav(inputPtr, outputPtr, &errorBuffer, Int32(errorBuffer.count))
            }
        }

        if status != 0 {
            let message = String(cString: errorBuffer)
            let description = message.isEmpty ? "Failed to decode WMA file: \(sourceURL.lastPathComponent)" : message
            throw NSError(domain: "WMATranscoder", code: Int(status), userInfo: [NSLocalizedDescriptionKey: description])
        }
    }

    private func wmaCacheDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("wma-cache", isDirectory: true)
    }

    private func makeWMATempURL(for sourceURL: URL) -> URL {
        let filename = "\(UUID().uuidString)-\(sourceURL.deletingPathExtension().lastPathComponent).wav"
        return wmaCacheDirectory().appendingPathComponent(filename)
    }

    private func cleanupActiveTempFile() {
        if let tempURL = activeTempPlaybackURL {
            try? FileManager.default.removeItem(at: tempURL)
            activeTempPlaybackURL = nil
        }
    }

    private func cleanupWMACacheDirectory() {
        let cacheDir = wmaCacheDirectory()
        if FileManager.default.fileExists(atPath: cacheDir.path) {
            try? FileManager.default.removeItem(at: cacheDir)
        }
    }

    private func startProgressTimer() {
        stopProgressTimer()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            guard let self, let player = self.audioPlayer, player.duration > 0 else { return }
            self.progress = player.currentTime / player.duration
            self.currentTime = player.currentTime
            self.duration = player.duration
            self.updateNowPlayingInfo()
            self.savePlaybackState()
        }
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    private func configureRemoteCommands() {
        guard !remoteCommandsConfigured else { return }
        remoteCommandsConfigured = true

        let commandCenter = MPRemoteCommandCenter.shared()
        commandCenter.playCommand.isEnabled = true
        commandCenter.pauseCommand.isEnabled = true
        commandCenter.togglePlayPauseCommand.isEnabled = true
        commandCenter.nextTrackCommand.isEnabled = true
        commandCenter.previousTrackCommand.isEnabled = false
        commandCenter.changePlaybackPositionCommand.isEnabled = true
        commandCenter.skipForwardCommand.isEnabled = true
        commandCenter.skipBackwardCommand.isEnabled = false

        commandCenter.skipForwardCommand.preferredIntervals = [30]

        commandCenter.playCommand.addTarget { [weak self] _ in
            self?.play()
            return .success
        }
        commandCenter.pauseCommand.addTarget { [weak self] _ in
            self?.pause()
            return .success
        }
        commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            self.isPlaying ? self.pause() : self.play()
            return .success
        }
        commandCenter.nextTrackCommand.addTarget { [weak self] _ in
            self?.skipToNextAndDeleteCurrent()
            return .success
        }
        commandCenter.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self, let event = event as? MPChangePlaybackPositionCommandEvent,
                  let player = self.audioPlayer, player.duration > 0 else {
                return .commandFailed
            }
            let target = min(max(event.positionTime, 0), player.duration)
            player.currentTime = target
            self.progress = target / player.duration
            self.currentTime = player.currentTime
            self.updateNowPlayingInfo()
            return .success
        }
        commandCenter.skipForwardCommand.addTarget { [weak self] _ in
            self?.skipForward(seconds: 30)
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        guard let index = currentIndex, index < playlist.count else {
            clearNowPlayingInfo()
            return
        }
        let url = playlist[index]
        var info: [String: Any] = [:]
        let title = url.deletingPathExtension().lastPathComponent
        info[MPMediaItemPropertyTitle] = title
        info[MPMediaItemPropertyArtist] = "Folder Queue"
        info[MPMediaItemPropertyAlbumTitle] = folderDisplayName
        info[MPMediaItemPropertyPlaybackDuration] = duration
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? playbackRate : 0
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = playbackRate
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        info[MPMediaItemPropertyArtwork] = nowPlayingArtwork(title: title)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func clearNowPlayingInfo() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func consumeTrack(at index: Int, shouldAutoplayNext: Bool) {
        guard index >= 0, index < playlist.count else { return }

        let consumedURL = playlist[index]
        if pendingResumeState?.trackPath == consumedURL.path {
            clearPersistedPlaybackState()
        }
        deleteFileIfPossible(url: consumedURL)
        playlist.remove(at: index)

        if playlist.isEmpty {
            currentIndex = nil
            stop()
            clearPersistedPlaybackState()
            return
        }

        let nextIndex = min(index, playlist.count - 1)
        currentIndex = nextIndex
        prepareCurrentItem(autoplay: shouldAutoplayNext)

        if !shouldAutoplayNext {
            updateNowPlayingInfo()
        }

        savePlaybackState()
    }

    private func nowPlayingArtwork(title: String) -> MPMediaItemArtwork {
        let targetSize = CGSize(width: 600, height: 600)
        let renderer = UIGraphicsImageRenderer(size: targetSize)

        let image = renderer.image { context in
            let cgContext = context.cgContext
            _ = CGRect(origin: .zero, size: targetSize)

            let colors = [
                UIColor(red: 0.96, green: 0.50, blue: 0.27, alpha: 1).cgColor,
                UIColor(red: 0.76, green: 0.18, blue: 0.27, alpha: 1).cgColor,
                UIColor(red: 0.13, green: 0.09, blue: 0.16, alpha: 1).cgColor
            ]

            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 0.55, 1])!
            cgContext.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 0), end: CGPoint(x: targetSize.width, y: targetSize.height), options: [])

            UIColor.white.withAlphaComponent(0.08).setFill()
            UIBezierPath(ovalIn: CGRect(x: 48, y: 56, width: 300, height: 180)).fill()

            let discRect = CGRect(x: 110, y: 150, width: 380, height: 380)
            UIColor(white: 0.08, alpha: 0.96).setFill()
            UIBezierPath(ovalIn: discRect).fill()

            for ring in 0..<4 {
                let inset = CGFloat(34 + ring * 28)
                let ringRect = discRect.insetBy(dx: inset, dy: inset)
                let path = UIBezierPath(ovalIn: ringRect)
                path.lineWidth = 3
                UIColor.white.withAlphaComponent(0.08 - CGFloat(ring) * 0.012).setStroke()
                path.stroke()
            }

            UIColor(red: 1.0, green: 0.82, blue: 0.62, alpha: 1).setFill()
            UIBezierPath(ovalIn: CGRect(x: 252, y: 292, width: 96, height: 96)).fill()
            UIColor(white: 0.08, alpha: 0.96).setFill()
            UIBezierPath(ovalIn: CGRect(x: 286, y: 326, width: 28, height: 28)).fill()

            let triangle = UIBezierPath()
            triangle.move(to: CGPoint(x: 275, y: 255))
            triangle.addLine(to: CGPoint(x: 275, y: 425))
            triangle.addLine(to: CGPoint(x: 410, y: 340))
            triangle.close()
            UIColor(red: 1.0, green: 0.93, blue: 0.82, alpha: 0.94).setFill()
            triangle.fill()

            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail

            let titleRect = CGRect(x: 42, y: 42, width: 516, height: 88)
            title.draw(in: titleRect, withAttributes: [
                .font: UIFont.systemFont(ofSize: 40, weight: .black),
                .foregroundColor: UIColor.white,
                .paragraphStyle: paragraph
            ])

            let subtitle = "\(folderDisplayName)  •  \(playbackRate.cleanString)x"
            subtitle.draw(in: CGRect(x: 46, y: 506, width: 500, height: 32), withAttributes: [
                .font: UIFont.systemFont(ofSize: 22, weight: .semibold),
                .foregroundColor: UIColor.white.withAlphaComponent(0.72),
                .paragraphStyle: paragraph
            ])
        }

        return MPMediaItemArtwork(boundsSize: targetSize) { _ in image }
    }

    private func deleteFileIfPossible(url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            errorMessage = "Failed to delete: \(url.lastPathComponent)"
        }
    }

    private func saveBookmark(for url: URL) {
        do {
            let data = try url.bookmarkData(options: [.minimalBookmark],
                                            includingResourceValuesForKeys: nil,
                                            relativeTo: nil)
            UserDefaults.standard.set(data, forKey: bookmarkKey)
        } catch {
            errorMessage = "Failed to save folder access: \(error.localizedDescription)"
        }
    }

    private func restorePlaybackStateIfPossible() {
        if isPlaying {
            return
        }

        guard let folderURL,
              let state = pendingResumeState ?? loadPersistedPlaybackState(),
              state.folderPath == folderURL.path,
              !playlist.isEmpty else {
            return
        }

        playbackRate = state.playbackRate

        let matchedIndex: Int?
        if let pathMatch = playlist.firstIndex(where: { $0.path == state.trackPath }) {
            matchedIndex = pathMatch
        } else if state.trackIndex >= 0,
                  state.trackIndex < playlist.count,
                  playlist[state.trackIndex].path == state.trackPath {
            matchedIndex = state.trackIndex
        } else {
            matchedIndex = nil
        }

        guard let index = matchedIndex else {
            clearPersistedPlaybackState()
            return
        }

        currentIndex = index
        prepareCurrentItem(autoplay: false, resumeTime: state.currentTime)
        isPlaying = false
        stopProgressTimer()
        updateNowPlayingInfo()
        savePlaybackState()
    }

    private func loadPersistedPlaybackState() -> PlaybackResumeState? {
        guard let data = UserDefaults.standard.data(forKey: playbackStateKey) else {
            return nil
        }

        return try? JSONDecoder().decode(PlaybackResumeState.self, from: data)
    }

    private func clearPersistedPlaybackState() {
        UserDefaults.standard.removeObject(forKey: playbackStateKey)
        pendingResumeState = nil
    }

    private func startAccessingFolderIfNeeded() {
        guard let folderURL = folderURL, !isAccessingFolder else { return }
        isAccessingFolder = folderURL.startAccessingSecurityScopedResource()
        if !isAccessingFolder {
            errorMessage = "Failed to access folder (permission denied)."
        }
    }

    private func stopAccessingFolderIfNeeded() {
        if isAccessingFolder, let folderURL = folderURL {
            folderURL.stopAccessingSecurityScopedResource()
            isAccessingFolder = false
        }
    }

    deinit {
        stopAccessingFolderIfNeeded()
    }
}
