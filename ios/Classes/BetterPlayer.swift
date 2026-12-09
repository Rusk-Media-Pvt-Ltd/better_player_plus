import Foundation
import Flutter
import AVFoundation
import AVKit
import UIKit

private var timeRangeContext = 0
private var statusContext = 0
private var playbackLikelyToKeepUpContext = 0
private var playbackBufferEmptyContext = 0
private var playbackBufferFullContext = 0
private var presentationSizeContext = 0

// AVAudioSession.setActive is a synchronous XPC to the media server; on the
// main thread a slow server hangs the app (same class as the background
// SetRate deadlock). Serial, so activate/deactivate keep their order.
let betterPlayerAudioSessionQueue = DispatchQueue(label: "better_player.audio_session")

public class BetterPlayer: NSObject, FlutterPlatformView, FlutterStreamHandler, AVPictureInPictureControllerDelegate {
    public private(set) var player: AVPlayer
    public private(set) var loaderDelegate: BetterPlayerEzDrmAssetsLoaderDelegate?
    public var eventChannel: FlutterEventChannel?
    public var eventSink: FlutterEventSink?
    public var preferredTransform: CGAffineTransform = .identity
    public private(set) var disposed: Bool = false
    public private(set) var isPlaying: Bool = false
    public var isLooping: Bool = false
    public private(set) var isInitialized: Bool = false
    public private(set) var key: String? = nil
    public private(set) var failedCount: Int = 0

    public var playerLayerRef: AVPlayerLayer?
    public var pictureInPicture: Bool = false
    public var observersAdded: Bool = false
    public var stalledCount: Int = 0
    public var isStalledCheckStarted: Bool = false
    public var playerRate: Float = 1.0
    public var overriddenDuration: Int = 0
    public var lastAvPlayerTimeControlStatus: AVPlayer.TimeControlStatus? = nil
    public var preferredForwardBufferDuration: TimeInterval = 0
    // ExoPlayer's maxBufferMs: how far ahead to keep downloading while PLAYING.
    // While paused (warm pool slots prefetching) the smaller
    // preferredForwardBufferDuration (minBufferMs) stays the target, so a warm
    // slot's prefetch budget is unchanged. 0 = always use minBufferMs (old
    // behaviour). See applyForwardBufferTarget().
    public var maxForwardBufferDuration: TimeInterval = 0
    // Minimum buffered duration required before playback is allowed to start.
    // Needed because automaticallyWaitsToMinimizeStalling is disabled above,
    // which otherwise lets AVPlayer start playing the instant it's ready,
    // with no regard for how little has actually been buffered.
    public var bufferForPlaybackDuration: TimeInterval = 0
    // Buffer ahead of the playhead required to resume after a stall — ExoPlayer's
    // bufferForPlaybackAfterRebufferMs. 0 keeps the old 10s fallback.
    public var bufferForPlaybackAfterRebufferDuration: TimeInterval = 0
    // Track cap kept on the player, like ExoPlayer's trackSelector which lives as
    // long as the player. AVPlayerItem holds it per item, so without this every
    // replaceCurrentItem starts uncapped (first-listed, often 1080p, rendition).
    private var maxResolution: CGSize = .zero
    // seekTo pauses (rate 0) while isPlaying stays true; the buffer and rate
    // observers must not restart playback before the seek completes.
    private var pendingSeeks = 0
    private var peakBitRate: Double = 0
    // Last variant reported to Dart as "qualityChanged"; KVO and access-log
    // notifications both re-fire for the same variant.
    private var lastQualitySize: CGSize = .zero
    private var lastQualityBitrate: Int = 0

    private var pipController: AVPictureInPictureController?
    private var restoreUIOnPipStop: ((Bool) -> Void)?

    // Starting playback while the app is leaving the foreground (no background
    // audio mode) can leave the rate change waiting forever on the media
    // server; AVFoundation's main-queue rate callback then blocks on it, the
    // screen goes black and the watchdog kills the app. So rate changes that
    // START playback are held until the app is active again, then replayed.
    private var appIsActive = true
    private var appStateObservers: [NSObjectProtocol] = []

    private var canStartPlayback: Bool { appIsActive || pictureInPicture }

    // nil until the current item's tracks and duration have loaded off the
    // main thread; onReadyToPlay waits for it (like ExoPlayer, which only
    // reports READY once tracks are known) instead of reading asset.tracks
    // synchronously, which blocks main until the HLS playlist is in.
    private var assetHasVideo: Bool?

    public override init() {
        self.player = AVPlayer()
        super.init()
        self.player.actionAtItemEnd = .none
        if #available(iOS 10.0, *) {
            self.player.automaticallyWaitsToMinimizeStalling = false
        }
        self.observersAdded = false
        self.isInitialized = false
        self.isPlaying = false
        self.disposed = false
        // Block observers: removeObservers()' removeObserver(self) leaves them be.
        let center = NotificationCenter.default
        appStateObservers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.appIsActive = false
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                // No auto-replay here: the Dart side's own lifecycle handler
                // (VideoPoolBloc._onAppForegrounded) already re-issues play
                // on resume. Replaying here too raced it after a long lock —
                // two near-simultaneous rate changes right as the media
                // server connection is cold reproduced the same deadlock
                // this guard exists to prevent (screen frozen, audio still
                // playing, force-kill required).
                self?.appIsActive = true
            },
            // Headphones / AirPods removed: AVPlayer pauses itself, but with
            // isPlaying still true the rate observer read that as a stall and
            // the stall check resumed playback on the speaker. Pause for real
            // and tell Dart (VideoPlayerController pauses on "pause"), so the
            // UI shows paused. Only the player that was playing reacts.
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
                guard let self = self, self.isPlaying,
                      let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
                self.gateLog("route oldDeviceUnavailable -> pause")
                self.pause()
                self.eventSink?(["event": "pause", "key": self.key as Any])
            },
        ]
    }

    deinit {
        NSLog("[BetterPlayer] deinit — native player released")
        appStateObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    public convenience init(frame: CGRect) {
        self.init()
    }

    public func view() -> UIView {
        let playerView = BetterPlayerView(frame: .zero)
        playerView.player = player
        return playerView
    }

    // MARK: - Observers
    private func addObservers(_ item: AVPlayerItem) {
        if !observersAdded {
            player.addObserver(self, forKeyPath: "rate", options: [], context: nil)
            item.addObserver(self, forKeyPath: "loadedTimeRanges", options: [], context: &timeRangeContext)
            item.addObserver(self, forKeyPath: "status", options: [], context: &statusContext)
            item.addObserver(self, forKeyPath: "presentationSize", options: [], context: &presentationSizeContext)
            item.addObserver(self, forKeyPath: "playbackLikelyToKeepUp", options: [], context: &playbackLikelyToKeepUpContext)
            item.addObserver(self, forKeyPath: "playbackBufferEmpty", options: [], context: &playbackBufferEmptyContext)
            item.addObserver(self, forKeyPath: "playbackBufferFull", options: [], context: &playbackBufferFullContext)
            NotificationCenter.default.addObserver(self, selector: #selector(itemDidPlayToEndTime(_:)), name: .AVPlayerItemDidPlayToEndTime, object: item)
            // A new access-log entry is logged on every HLS variant switch, which
            // also covers same-resolution bitrate switches presentationSize misses.
            NotificationCenter.default.addObserver(self, selector: #selector(itemNewAccessLogEntry(_:)), name: .AVPlayerItemNewAccessLogEntry, object: item)
            observersAdded = true
        }
    }

    private func removeObservers() {
        if observersAdded {
            player.removeObserver(self, forKeyPath: "rate", context: nil)
            player.currentItem?.removeObserver(self, forKeyPath: "status", context: &statusContext)
            player.currentItem?.removeObserver(self, forKeyPath: "presentationSize", context: &presentationSizeContext)
            player.currentItem?.removeObserver(self, forKeyPath: "loadedTimeRanges", context: &timeRangeContext)
            player.currentItem?.removeObserver(self, forKeyPath: "playbackLikelyToKeepUp", context: &playbackLikelyToKeepUpContext)
            player.currentItem?.removeObserver(self, forKeyPath: "playbackBufferEmpty", context: &playbackBufferEmptyContext)
            player.currentItem?.removeObserver(self, forKeyPath: "playbackBufferFull", context: &playbackBufferFullContext)
            NotificationCenter.default.removeObserver(self)
            observersAdded = false
        }
    }

    @objc private func itemNewAccessLogEntry(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.emitQualityIfChanged() }
    }

    // Reports the variant currently being played (ABR or capped) to Dart.
    private func emitQualityIfChanged() {
        guard let eventSink = eventSink, let item = player.currentItem else { return }
        let size = item.presentationSize
        guard size.width > 0, size.height > 0 else { return }
        let indicated = item.accessLog()?.events.last?.indicatedBitrate ?? 0
        let bitrate = indicated > 0 ? Int(indicated) : 0
        if size == lastQualitySize && bitrate == lastQualityBitrate { return }
        lastQualitySize = size
        lastQualityBitrate = bitrate
        eventSink(["event": "qualityChanged",
                   "width": NSNumber(value: Int(size.width)),
                   "height": NSNumber(value: Int(size.height)),
                   "bitrate": NSNumber(value: bitrate),
                   "key": key as Any])
    }

    @objc private func itemDidPlayToEndTime(_ notification: Notification) {
        if isLooping {
            if let p = notification.object as? AVPlayerItem {
                p.seek(to: .zero, completionHandler: nil)
            }
        } else {
            if let eventSink = eventSink {
                eventSink(["event": "completed", "key": key as Any])
                removeObservers()
            }
        }
    }

    private func radiansToDegrees(_ radians: CGFloat) -> CGFloat {
        var degrees = CGFloat(radians * 180.0 / .pi)
        if degrees < 0 { degrees += 360 }
        return degrees
    }

    private func getVideoComposition(transform: CGAffineTransform, asset: AVAsset, videoTrack: AVAssetTrack) -> AVMutableVideoComposition {
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRangeMake(start: .zero, duration: asset.duration)
        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
        layerInstruction.setTransform(preferredTransform, at: .zero)

        let videoComposition = AVMutableVideoComposition()
        instruction.layerInstructions = [layerInstruction]
        videoComposition.instructions = [instruction]

        var width = videoTrack.naturalSize.width
        var height = videoTrack.naturalSize.height
        let rotationDegrees = Int(round(radiansToDegrees(atan2(preferredTransform.b, preferredTransform.a))))
        if rotationDegrees == 90 || rotationDegrees == 270 {
            width = videoTrack.naturalSize.height
            height = videoTrack.naturalSize.width
        }
        videoComposition.renderSize = CGSize(width: width, height: height)

        let nominalFrameRate = videoTrack.nominalFrameRate
        var fps: Int32 = 30
        if nominalFrameRate > 0 { fps = Int32(ceil(nominalFrameRate)) }
        videoComposition.frameDuration = CMTimeMake(value: 1, timescale: fps)
        return videoComposition
    }

    private func fixTransform(_ videoTrack: AVAssetTrack) -> CGAffineTransform {
        var transform = videoTrack.preferredTransform
        let rotationDegrees = Int(round(radiansToDegrees(atan2(transform.b, transform.a))))
        if rotationDegrees == 90 {
            transform.tx = videoTrack.naturalSize.height
            transform.ty = 0
        } else if rotationDegrees == 180 {
            transform.tx = videoTrack.naturalSize.width
            transform.ty = videoTrack.naturalSize.height
        } else if rotationDegrees == 270 {
            transform.tx = 0
            transform.ty = videoTrack.naturalSize.width
        }
        return transform
    }

    public func setDataSourceAsset(_ assetPath: String, key: String?, certificateUrl: String?, licenseUrl: String?, cacheKey: String?, cacheManager: CacheManager, overriddenDuration: Int) {
        if let path = Bundle.main.path(forResource: assetPath, ofType: nil) {
            let url = URL(fileURLWithPath: path)
            setDataSourceURL(url, key: key, certificateUrl: certificateUrl, licenseUrl: licenseUrl, headers: [:], useCache: false, cacheKey: cacheKey, cacheManager: cacheManager, overriddenDuration: overriddenDuration, videoExtension: nil)
        }
    }

    public func setDataSourceURL(_ url: URL, key: String?, certificateUrl: String?, licenseUrl: String?, headers: [AnyHashable: Any], useCache: Bool, cacheKey: String?, cacheManager: CacheManager, overriddenDuration: Int, videoExtension: String?) {
        self.overriddenDuration = 0
        var finalHeaders = headers
        if finalHeaders["dummy"] == nil {} // keep dictionary type stable

        let item: AVPlayerItem
        if useCache {
            let _cacheKey = cacheKey
            let _videoExt = videoExtension
            item = cacheManager.getCachingPlayerItemForNormalPlayback(url, cacheKey: _cacheKey, videoExtension: _videoExt, headers: finalHeaders as NSDictionary as! [NSObject: AnyObject]) ?? AVPlayerItem(url: url)
        } else {
            let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": finalHeaders])
            if let certificateUrl = certificateUrl, !certificateUrl.isEmpty {
                let certURL = URL(string: certificateUrl)
                let licURL = licenseUrl.flatMap { URL(string: $0) }
                if let certURL = certURL {
                    let delegate = BetterPlayerEzDrmAssetsLoaderDelegate(certURL, withLicenseURL: licURL)
                    self.loaderDelegate = delegate
                    let qos = DispatchQoS.QoSClass.default
                    let streamQueue = DispatchQueue(label: "streamQueue", qos: DispatchQoS(qosClass: qos, relativePriority: -1), attributes: [])
                    asset.resourceLoader.setDelegate(delegate, queue: streamQueue)
                }
            }
            item = AVPlayerItem(asset: asset)
        }
        if #available(iOS 10.0, *), overriddenDuration > 0 {
            self.overriddenDuration = overriddenDuration
        }
        setDataSourcePlayerItem(item, key: key)
    }

    private func setDataSourcePlayerItem(_ item: AVPlayerItem, key: String?) {
        self.key = key
        self.stalledCount = 0
        self.isStalledCheckStarted = false
        self.playerRate = 1
        // New source → back to create-time targets; a promotion override from
        // the previous source must not leak onto a recycled warm slot.
        overrideMinForwardBuffer = 0
        overrideMaxForwardBuffer = 0
        // Forward-buffer target by play state (ExoPlayer-style two-level
        // LoadControl on AVPlayer's single knob): playing → maxBufferMs,
        // paused/prefetch → minBufferMs. Re-applied on every play()/pause().
        applyForwardBufferTarget(to: item)
        applyTrackCap(item)
        pendingSeeks = 0
        lastQualitySize = .zero
        lastQualityBitrate = 0
        gateLog("new item cap=\(Int(maxResolution.width))x\(Int(maxResolution.height)) bitrate=\(Int(peakBitRate))")
        assetHasVideo = nil
        player.replaceCurrentItem(with: item)
        loadVideoTrack(item)
        addObservers(item)
    }

    private func loadVideoTrack(_ item: AVPlayerItem) {
        let asset = item.asset
        if #available(iOS 15.0, *) {
            Task { [weak self] in
                // duration too: onReadyToPlay reads asset.duration, which
                // would otherwise block main the same way.
                _ = try? await asset.load(.duration)
                let found = (try? await asset.loadTracks(withMediaType: .video))?.first
                var usable: AVAssetTrack?
                if let track = found,
                   (try? await track.load(.preferredTransform, .naturalSize, .nominalFrameRate)) != nil {
                    usable = track
                }
                let videoTrack = usable
                let hasVideo = found != nil
                DispatchQueue.main.async { [weak self] in
                    self?.onVideoTrackLoaded(item, hasVideo: hasVideo, videoTrack: videoTrack)
                }
            }
        } else {
            // iOS 13/14 (podspec minimum; the app itself targets 15).
            asset.loadValuesAsynchronously(forKeys: ["tracks", "duration"]) { [weak self] in
                let track = asset.statusOfValue(forKey: "tracks", error: nil) == .loaded
                    ? asset.tracks(withMediaType: .video).first : nil
                guard let videoTrack = track else {
                    DispatchQueue.main.async { [weak self] in self?.onVideoTrackLoaded(item, hasVideo: false, videoTrack: nil) }
                    return
                }
                videoTrack.loadValuesAsynchronously(forKeys: ["preferredTransform"]) { [weak self] in
                    let ok = videoTrack.statusOfValue(forKey: "preferredTransform", error: nil) == .loaded
                    DispatchQueue.main.async { [weak self] in
                        self?.onVideoTrackLoaded(item, hasVideo: true, videoTrack: ok ? videoTrack : nil)
                    }
                }
            }
        }
    }

    private func onVideoTrackLoaded(_ item: AVPlayerItem, hasVideo: Bool, videoTrack: AVAssetTrack?) {
        // A newer data source replaced this item while it loaded.
        guard !disposed, player.currentItem === item else { return }
        assetHasVideo = hasVideo
        if let videoTrack = videoTrack {
            preferredTransform = fixTransform(videoTrack)
            item.videoComposition = getVideoComposition(transform: preferredTransform, asset: item.asset, videoTrack: videoTrack)
        }
        onReadyToPlay()
    }

    private func handleStalled() {
        if isStalledCheckStarted { return }
        isStalledCheckStarted = true
        gateLog("stall detected pendingSeeks=\(pendingSeeks)")
        startStalledCheck()
    }

    private func startStalledCheck() {
        if let currentItem = player.currentItem {
            let resumeBuffer = bufferForPlaybackAfterRebufferDuration > 0 ? bufferForPlaybackAfterRebufferDuration : 10.0
            let ahead = bufferedAhead()
            // Keep counting while a seek is in flight but don't restart under it.
            // A seek on an item whose HLS connections died (long lock/background)
            // may never complete; the 60-try error below is what lets the app
            // reload the slot, so the check itself must never be skipped.
            if pendingSeeks == 0 && (currentItem.isPlaybackLikelyToKeepUp || ahead >= resumeBuffer) {
                gateLog(String(format: "stall -> resume ahead=%.1fs need=%.1fs", ahead, resumeBuffer))
                play()
            } else {
                stalledCount += 1
                gateLog(String(format: "stall check #%d ahead=%.1fs need=%.1fs likely=%@ pendingSeeks=%d",
                               stalledCount, ahead, resumeBuffer,
                               currentItem.isPlaybackLikelyToKeepUp ? "y" : "n", pendingSeeks))
                if stalledCount > 60 {
                    gateLog("stall -> VideoError playback stalled")
                    if let eventSink = eventSink {
                        let error = FlutterError(code: "VideoError", message: "Failed to load video: playback stalled", details: nil)
                        eventSink(error)
                    }
                    return
                }
                perform(#selector(startStalledCheckObjC), with: nil, afterDelay: 1)
            }
        }
    }

    @objc private func startStalledCheckObjC() { startStalledCheck() }

    private func hasEnoughStartupBuffer() -> Bool {
        guard bufferForPlaybackDuration > 0 else { return true }
        if player.currentItem?.isPlaybackLikelyToKeepUp == true { return true }
        return bufferedAhead() >= bufferForPlaybackDuration
    }

    // Seconds buffered ahead of the playhead, from the loaded range that contains
    // it (like ExoPlayer's buffered duration). loadedTimeRanges.first can be a
    // range behind the playhead after a forward seek or a resume.
    private func bufferedAhead() -> TimeInterval {
        guard let item = player.currentItem else { return 0 }
        let now = item.currentTime()
        for value in item.loadedTimeRanges {
            let range = value.timeRangeValue
            if CMTimeRangeContainsTime(range, time: now) {
                return CMTimeGetSeconds(CMTimeRangeGetEnd(range)) - CMTimeGetSeconds(now)
            }
        }
        return 0
    }

    public override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey : Any]?, context: UnsafeMutableRawPointer?) {
        if keyPath == "rate" {
            if #available(iOS 10.0, *), let pipController = pipController, pipController.isPictureInPictureActive {
                if let last = lastAvPlayerTimeControlStatus, last == player.timeControlStatus {
                    return
                }
                if player.timeControlStatus == .paused {
                    lastAvPlayerTimeControlStatus = player.timeControlStatus
                    eventSink?(["event": "pause"])
                    return
                }
                if player.timeControlStatus == .playing {
                    lastAvPlayerTimeControlStatus = player.timeControlStatus
                    eventSink?(["event": "play"])
                }
            }

            if player.rate == 0 && CMTimeCompare(player.currentItem?.currentTime() ?? .zero, .zero) == 1 && (player.currentItem?.duration ?? .zero).isValid && CMTimeCompare(player.currentItem?.currentTime() ?? .zero, player.currentItem?.duration ?? .zero) == -1 && isPlaying {
                handleStalled()
            }
        }

        if context == &timeRangeContext {
            if let eventSink = eventSink, let item = object as? AVPlayerItem {
                var values: [[NSNumber]] = []
                for rangeValue in item.loadedTimeRanges {
                    let range = rangeValue.timeRangeValue
                    var start = NSNumber(value: BetterPlayerTimeUtils.cmTimeToMillis(range.start))
                    var end = NSNumber(value: BetterPlayerTimeUtils.cmTimeToMillis(range.start) + BetterPlayerTimeUtils.cmTimeToMillis(range.duration))
                    if let endTime = player.currentItem?.forwardPlaybackEndTime, !CMTIME_IS_INVALID(endTime) {
                        let endTimeMs = BetterPlayerTimeUtils.cmTimeToMillis(endTime)
                        if end.int64Value > endTimeMs { end = NSNumber(value: endTimeMs) }
                    }
                    values.append([start, end])
                }
                eventSink(["event": "bufferingUpdate", "values": values, "key": key as Any])
            }
            // Startup gate, ExoPlayer-style: start as soon as bufferForPlaybackDuration
            // is buffered instead of waiting for AVFoundation's (much more
            // conservative) isPlaybackLikelyToKeepUp. Stall recovery stays with
            // startStalledCheck, hence the isStalledCheckStarted guard.
            if isInitialized && isPlaying && player.rate == 0 && !isStalledCheckStarted && pendingSeeks == 0 && hasEnoughStartupBuffer() {
                gateLog(String(format: "start gate -> play ahead=%.1fs", bufferedAhead()))
                updatePlayingState()
            }
        } else if context == &presentationSizeContext {
            onReadyToPlay()
            emitQualityIfChanged()
        } else if context == &statusContext {
            if let item = object as? AVPlayerItem {
                switch item.status {
                case .failed:
                    NSLog("Failed to load video: \(String(describing: item.error?.localizedDescription))")
                    if let eventSink = eventSink {
                        let message = "Failed to load video: \(item.error?.localizedDescription ?? "unknown")"
                        let error = FlutterError(code: "VideoError", message: message, details: nil)
                        eventSink(error)
                    }
                case .unknown:
                    break
                case .readyToPlay:
                    onReadyToPlay()
                @unknown default:
                    break
                }
            }
        } else if context == &playbackLikelyToKeepUpContext {
            if player.currentItem?.isPlaybackLikelyToKeepUp == true {
                updatePlayingState()
                eventSink?(["event": "bufferingEnd", "key": key as Any])
            }
        } else if context == &playbackBufferEmptyContext {
            eventSink?(["event": "bufferingStart", "key": key as Any])
        } else if context == &playbackBufferFullContext {
            eventSink?(["event": "bufferingEnd", "key": key as Any])
        }
    }

    public func updatePlayingState() {
        guard isInitialized, key != nil else { return }
        if !observersAdded, let current = player.currentItem { addObservers(current) }
        if isPlaying {
            guard canStartPlayback else { return }
            // Each rate change is a sync XPC to mediaserverd; when it is slow the
            // main thread blocks reading rate state (app hangs, ALRIGHT-APP-11M).
            // One SetRate per play, none when already at the target rate.
            if player.rate != playerRate { player.playImmediately(atRate: playerRate) }
        } else if player.rate != 0 {
            // Warm slots land here on every readyToPlay/likelyToKeepUp while
            // already paused; skip the no-op SetRate.
            player.pause()
        }
    }

    public func onReadyToPlay() {
        guard let eventSink = eventSink, !isInitialized, key != nil else { return }
        guard player.currentItem != nil else { return }
        guard player.status == .readyToPlay else { return }

        let size = player.currentItem?.presentationSize ?? .zero
        var width = size.width
        var height = size.height

        // Tracks still loading; onVideoTrackLoaded calls back in.
        guard let hasVideo = assetHasVideo else { return }
        let onlyAudio = !hasVideo
        if !onlyAudio && height == .zero && width == .zero {
            return
        }
        let isLive = CMTIME_IS_INDEFINITE(player.currentItem!.duration)
        if !isLive && duration() == 0 { return }

        if let track = player.currentItem?.tracks.first?.assetTrack {
            let naturalSize = track.naturalSize
            let prefTrans = track.preferredTransform
            let realSize = naturalSize.applying(prefTrans)
            width = abs(realSize.width) != 0 ? abs(realSize.width) : width
            height = abs(realSize.height) != 0 ? abs(realSize.height) : height
        }

        let durMs = BetterPlayerTimeUtils.cmTimeToMillis(player.currentItem!.asset.duration)
        if overriddenDuration > 0 && durMs > Int64(overriddenDuration) {
            player.currentItem?.forwardPlaybackEndTime = CMTimeMake(value: Int64(overriddenDuration/1000), timescale: 1)
        }

        isInitialized = true
        if hasEnoughStartupBuffer() {
            updatePlayingState()
        }
        // else: leave playback paused for now. The playbackLikelyToKeepUp KVO
        // observer below already calls updatePlayingState() as soon as
        // AVFoundation reports enough buffer to keep up, so this state isn't
        // stuck — it just waits instead of starting on an empty buffer.
        eventSink(["event": "initialized",
                   "duration": NSNumber(value: duration()),
                   "width": NSNumber(value: Float(width)),
                   "height": NSNumber(value: Float(height)),
                   "key": key as Any])
    }

    // Live override of the create-time buffer targets (0 = none). The Dart
    // pool sets it when a prefetched warm slot is PROMOTED to the episode the
    // user is now watching: the already-buffered prefetch stays (instant
    // start), only the fetch-ahead targets grow. Cleared on every new data
    // source so a recycled slot falls back to its create-time (warm) targets.
    private var overrideMinForwardBuffer: TimeInterval = 0
    private var overrideMaxForwardBuffer: TimeInterval = 0

    public func setBufferTargets(minBuffer: TimeInterval, maxBuffer: TimeInterval) {
        overrideMinForwardBuffer = minBuffer
        overrideMaxForwardBuffer = maxBuffer
        gateLog(String(format: "buffer targets override min=%.1fs max=%.1fs", minBuffer, maxBuffer))
        applyForwardBufferTarget()
    }

    // AVPlayer stops fetching once `preferredForwardBufferDuration` is buffered,
    // so a playing item must carry the big (maxBufferMs) target or it sits idle
    // after ~minBufferMs and every next segment becomes a stall race. A paused
    // item (warm prefetch slot) keeps the small minBufferMs target so prefetch
    // stays ~one segment. Lowering the target never discards media already
    // buffered; it only stops further fetching.
    private func applyForwardBufferTarget(to newItem: AVPlayerItem? = nil) {
        guard let item = newItem ?? player.currentItem else { return }
        let minTarget =
            overrideMinForwardBuffer > 0 ? overrideMinForwardBuffer : preferredForwardBufferDuration
        let maxTarget =
            overrideMaxForwardBuffer > 0 ? overrideMaxForwardBuffer : maxForwardBufferDuration
        let playingTarget = maxTarget > 0 ? maxTarget : minTarget
        let target = isPlaying ? playingTarget : minTarget
        if target > 0, item.preferredForwardBufferDuration != target {
            item.preferredForwardBufferDuration = target
            gateLog(String(format: "buffer target -> %.1fs (%@)", target, isPlaying ? "playing" : "paused"))
        }
    }

    public func play() {
        stalledCount = 0
        isStalledCheckStarted = false
        isPlaying = true
        applyForwardBufferTarget()
        updatePlayingState()
    }

    public func pause() {
        isPlaying = false
        applyForwardBufferTarget()
        updatePlayingState()
    }

    public func position() -> Int64 {
        return BetterPlayerTimeUtils.cmTimeToMillis(player.currentTime())
    }

    public func absolutePosition() -> Int64 {
        let interval = player.currentItem?.currentDate()?.timeIntervalSince1970 ?? 0
        return BetterPlayerTimeUtils.timeIntervalToMillis(interval)
    }

    public func duration() -> Int64 {
        let time: CMTime
        if #available(iOS 13, *) {
            time = player.currentItem?.duration ?? .zero
        } else {
            time = player.currentItem?.asset.duration ?? .zero
        }
        if let endTime = player.currentItem?.forwardPlaybackEndTime, !CMTIME_IS_INVALID(endTime) {
            return BetterPlayerTimeUtils.cmTimeToMillis(endTime)
        }
        return BetterPlayerTimeUtils.cmTimeToMillis(time)
    }

    public func seekTo(_ location: Int) {
        let wasPlaying = isPlaying
        if wasPlaying { player.pause() }
        pendingSeeks += 1
        gateLog("seek start to=\(location)ms wasPlaying=\(wasPlaying) pendingSeeks=\(pendingSeeks)")
        // Called for every seek, also with finished=false when a newer seek supersedes it.
        player.seek(to: CMTimeMake(value: Int64(location), timescale: 1000), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            guard let self = self else { return }
            self.pendingSeeks = max(0, self.pendingSeeks - 1)
            self.gateLog("seek done finished=\(finished) pendingSeeks=\(self.pendingSeeks)")
            if wasPlaying && self.canStartPlayback { self.player.rate = self.playerRate }
        }
    }

    public func setVolume(_ volume: Double) {
        let v = max(0.0, min(1.0, volume))
        player.volume = Float(v)
    }

    public func setSpeed(_ speed: Double, result: FlutterResult) {
        if speed == 1.0 || speed == 0.0 {
            playerRate = 1
            result(nil)
        } else if speed < 0 || speed > 2.0 {
            result(FlutterError(code: "unsupported_speed", message: "Speed must be >= 0.0 and <= 2.0", details: nil))
        } else if (speed > 1.0 && (player.currentItem?.canPlayFastForward ?? false)) || (speed < 1.0 && (player.currentItem?.canPlaySlowForward ?? false)) {
            playerRate = Float(speed)
            result(nil)
        } else {
            if speed <= 1.0 {
                result(FlutterError(code: "unsupported_slow_forward", message: "This video cannot be played slow forward", details: nil))
            }
        }

        if isPlaying && canStartPlayback {
            if #available(iOS 16, *) {
                player.defaultRate = Float(speed)
            }
            player.rate = Float(speed)
        }
    }

    public func setTrackParameters(width: Int, height: Int, bitrate: Int) {
        // Same rules as Android's BetterPlayer.setTrackParameters.
        if width != 0 && height != 0 {
            maxResolution = CGSize(width: width, height: height)
        }
        if bitrate != 0 {
            peakBitRate = Double(bitrate)
        }
        if width == 0 && height == 0 && bitrate == 0 {
            maxResolution = .zero
            peakBitRate = 0
        }
        if let item = player.currentItem {
            applyTrackCap(item)
        }
    }

    /// Player state plus the current item's AVPlayer error log (HTTP status,
    /// timeouts, network loss): iOS counterpart of Android's diagnosticsSnapshot.
    /// The item owns its log, so a new source starts with an empty one.
    public func diagnosticsSnapshot() -> String {
        guard let item = player.currentItem else { return "no_item" }
        let buffered = item.loadedTimeRanges.last.map { Int(CMTimeGetSeconds(CMTimeRangeGetEnd($0.timeRangeValue)) * 1000) } ?? 0
        let bitrate = Int(item.accessLog()?.events.last?.indicatedBitrate ?? 0)
        let state = "status=\(item.status.rawValue) tcs=\(player.timeControlStatus.rawValue) " +
            "waiting=\(player.reasonForWaitingToPlay?.rawValue ?? "none") " +
            "keepUp=\(item.isPlaybackLikelyToKeepUp) bufEmpty=\(item.isPlaybackBufferEmpty) " +
            "nativeInit=\(isInitialized) pos=\(position()) buffered=\(buffered) " +
            "size=\(Int(item.presentationSize.width))x\(Int(item.presentationSize.height)) bitrate=\(bitrate) " +
            "err=\((item.error as NSError?).map { "\($0.domain)(\($0.code))" } ?? "none")"
        let df = ISO8601DateFormatter()
        let errors = (item.errorLog()?.events ?? []).suffix(10).map { e in
            "\(e.date.map { df.string(from: $0) } ?? "-") \(e.errorDomain)(\(e.errorStatusCode)) " +
                "\(e.errorComment ?? "") uri=\(e.uri ?? "-")"
        }
        return String("\(state) | errorLog=\(errors.joined(separator: " ; "))".prefix(2500))
    }

    private func gateLog(_ message: String) {
        // Both: stdout reaches `flutter run`, NSLog (os_log) survives a detached
        // run and shows up in Console / `log collect`.
        let line = "[BPGate] \(message) key=\(key ?? "-")"
        print(line)
        NSLog("%@", line)
    }

    private func applyTrackCap(_ item: AVPlayerItem) {
        item.preferredPeakBitRate = peakBitRate
        if #available(iOS 11.0, *) {
            item.preferredMaximumResolution = maxResolution
        }
    }

    public func setPictureInPicture(_ pictureInPicture: Bool) {
        self.pictureInPicture = pictureInPicture
        if #available(iOS 9.0, *) {
            if let pip = pipController, self.pictureInPicture && !pip.isPictureInPictureActive {
                DispatchQueue.main.async { pip.startPictureInPicture() }
            } else if let pip = pipController, !self.pictureInPicture && pip.isPictureInPictureActive {
                DispatchQueue.main.async { pip.stopPictureInPicture() }
            }
        }
    }

    public func setRestoreUserInterfaceForPIPStopCompletionHandler(_ restore: Bool) {
        restoreUIOnPipStop?(restore)
        restoreUIOnPipStop = nil
    }

    private func setupPipController() {
        if #available(iOS 9.0, *) {
            try? AVAudioSession.sharedInstance().setActive(true)
            UIApplication.shared.beginReceivingRemoteControlEvents()
            if pipController == nil, let layer = playerLayerRef, AVPictureInPictureController.isPictureInPictureSupported() {
                pipController = AVPictureInPictureController(playerLayer: layer)
                pipController?.delegate = self
            }
        }
    }

    public func enablePictureInPicture(_ frame: CGRect) {
        disablePictureInPicture()
        usePlayerLayer(frame)
    }

    private func usePlayerLayer(_ frame: CGRect) {
        let layer = AVPlayerLayer(player: player)
        if #available(iOS 13.0, *) {
            if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
               let window = windowScene.windows.first,
               let rootVC = window.rootViewController {
                layer.frame = frame
                layer.needsDisplayOnBoundsChange = true
                rootVC.view.layer.addSublayer(layer)
                rootVC.view.layer.needsDisplayOnBoundsChange = true
                playerLayerRef = layer
                pipController = nil
                setupPipController()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    self.setPictureInPicture(true)
                }
            }
        } else {
            if let window = UIApplication.shared.keyWindow ?? UIApplication.shared.windows.first,
               let rootVC = window.rootViewController {
                layer.frame = frame
                layer.needsDisplayOnBoundsChange = true
                rootVC.view.layer.addSublayer(layer)
                rootVC.view.layer.needsDisplayOnBoundsChange = true
                playerLayerRef = layer
                pipController = nil
                setupPipController()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    self.setPictureInPicture(true)
                }
            }
        }
    }

    public func disablePictureInPicture() {
        setPictureInPicture(true)
        if let layer = playerLayerRef {
            layer.removeFromSuperlayer()
            playerLayerRef = nil
            eventSink?(["event": "pipStop"])
        }
    }

    // MARK: - AVPictureInPictureControllerDelegate
    public func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        disablePictureInPicture()
    }

    public func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        eventSink?(["event": "pipStart"])
    }

    public func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        restoreUIOnPipStop = completionHandler
        setRestoreUserInterfaceForPIPStopCompletionHandler(true)
    }

    // MARK: - Audio & Tracks
    public func setAudioTrack(name: String, index: Int) {
        guard let group = player.currentItem?.asset.mediaSelectionGroup(forMediaCharacteristic: .audible) else { return }
        let options = group.options
        for audioTrackIndex in 0..<options.count {
            let option = options[audioTrackIndex]
            let metas = AVMetadataItem.metadataItems(from: option.commonMetadata, withKey: "title" as (NSCopying & NSObjectProtocol), keySpace: AVMetadataKeySpace(rawValue: "comn"))
            if let title = metas.first?.stringValue, title == name && audioTrackIndex == index {
                player.currentItem?.select(option, in: group)
            }
        }
    }

    public func setMixWithOthers(_ mixWithOthers: Bool) {
        if mixWithOthers {
            try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
        } else {
            try? AVAudioSession.sharedInstance().setCategory(.playback)
        }
    }

    // MARK: - FlutterStreamHandler
    public func onCancel(withArguments arguments: Any?) -> FlutterError? {
        eventSink = nil
        return nil
    }

    public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        eventSink = events
        onReadyToPlay()
        return nil
    }

    public func clear() {
        isInitialized = false
        isPlaying = false
        disposed = false
        failedCount = 0
        key = nil
        guard player.currentItem != nil else { return }
        removeObservers()
        player.currentItem?.asset.cancelLoading()
    }

    public func disposeSansEventChannel() {
        do {
            clear()
        }
    }

    public func dispose() {
        pause()
        disposeSansEventChannel()
        player.replaceCurrentItem(with: nil)
        eventChannel?.setStreamHandler(nil)
        eventSink = nil
        disablePictureInPicture()
        setPictureInPicture(false)
        disposed = true
    }
}
