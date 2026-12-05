import Foundation
import AVFoundation
import MediaPlayer
import Network
import UIKit

/// The native replacement for the WKWebView `<audio>` element.
///
/// Why it exists: `HTMLMediaElement.volume` is a silent no-op inside WKWebView on
/// iOS, so the in-app volume slider can't work from the web engine. `AVPlayer`'s
/// `volume` is a real per-app gain that works independent of the hardware ringer —
/// that's the whole reason we drop to native here. It also publishes to
/// `MPNowPlayingInfoCenter` / `MPRemoteCommandCenter`, the same native surface
/// CarPlay attaches to later.
///
/// It also owns **recovery**. A dropped stream, an interruption (a call, Siri), a
/// lost route or a lock-screen play/pause is handled here, on native clocks, never
/// by a round-trip through JS: while the app is backgrounded the WKWebView's JS
/// timers are suspended, so a reconnect scheduled in TypeScript never fires and
/// the stream stays dead in the listener's pocket until they reopen the app. That
/// was the "it stops playing after a while" bug — see docs/native-recovery.md.
/// The TS `NativePlaybackEngine` now mirrors the states emitted here.
final class WvvyPlayer: NSObject {
    /// What the JS mirror is told. `stopped` = native stopped on its own (remote
    /// control, interruption, route lost); `failed` = gave up reconnecting.
    enum State: String { case playing, buffering, reconnecting, stopped, failed }

    /// Playback state changed. `message` carries error text when relevant.
    var onState: ((State, String?) -> Void)?

    private var player: AVPlayer?
    private var item: AVPlayerItem?
    private var timeControlObs: NSKeyValueObservation?
    private var statusObs: NSKeyValueObservation?
    private var itemObservers: [NSObjectProtocol] = []
    private var artworkTask: URLSessionDataTask?
    private var volume: Float = 0.85

    // MARK: Recovery state
    //
    // Same budget as the JS and web engines: 6 attempts at min(2^n, 10)s —
    // 1, 2, 4, 8, 10, 10 ≈ 35s — then give up.
    static let offAirMessage = "station appears to be off air — try again later"
    private let maxReconnectAttempts = 6
    /// The listener wants audio. Set by play / remote play, cleared by any stop.
    private var wantPlay = false
    /// Retained so a reconnect or a lock-screen play can reload without JS.
    private var streamUrlString: String?
    private var reconnectAttempts = 0
    /// A dispatch timer, not a JS timer: it keeps firing while backgrounded.
    private var reconnectTimer: DispatchSourceTimer?
    /// Dropped with no network: wait for the path to come back instead of
    /// burning attempts against a dead interface.
    private var waitingForNetwork = false
    private var networkAvailable = true
    private let pathMonitor = NWPathMonitor()
    /// Background time to reconnect in. Under the `audio` background mode iOS only
    /// keeps the process running while audio is actually flowing; the moment a
    /// stream drops it suspends us, timers and all. A background task buys ~30s
    /// for the backoff to bring the stream back.
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// A call / Siri stopped us; resume if the system says to when it ends.
    private var resumeAfterInterruption = false

    // Now-playing metadata is polled natively so the lock screen / car / Bluetooth
    // keep advancing while the app is backgrounded and the WKWebView's JS timers are
    // suspended — which is exactly when the TS poller (nowplaying.svelte.ts) can't
    // run. The web layer only feeds metadata in the foreground; the native side owns
    // MPNowPlayingInfoCenter on iOS whenever the player is live.
    private var metadataUrl: URL?
    private var stationName = ""
    private var stationDesc = ""
    private var metadataTimer: DispatchSourceTimer?
    private var metadataTask: URLSessionDataTask?
    private var lastMetadataKey: String?
    private let metadataInterval: TimeInterval = 15

    override init() {
        super.init()
        configureRemoteCommands()
        observeAudioSession()
        observeNetwork()
    }

    // MARK: - Transport (called from JS)

    func play(urlString: String, volume: Float,
              nowPlayingUrl: String? = nil, stationName: String = "", stationDesc: String = "") {
        self.volume = volume
        self.stationName = stationName
        self.stationDesc = stationDesc
        self.metadataUrl = nowPlayingUrl.flatMap { URL(string: $0) }
        guard URL(string: urlString) != nil else {
            onState?(.failed, "invalid stream URL")
            return
        }
        streamUrlString = urlString
        resume()
    }

    func stop() {
        wantPlay = false
        resumeAfterInterruption = false
        reconnectAttempts = 0
        haltTransport(.stopped)
    }

    func setVolume(_ v: Float) {
        volume = v
        player?.volume = v
    }

    // MARK: - Internal transport

    /// Start (or restart) from the retained URL with a fresh recovery budget.
    private func resume() {
        wantPlay = true
        resumeAfterInterruption = false
        reconnectAttempts = 0
        startStream()
        startMetadataPolling()
    }

    /// Stop natively and tell the JS mirror, for stops JS didn't ask for.
    private func stopFromNative(lockScreen: MPNowPlayingPlaybackState) {
        guard wantPlay else { return }
        wantPlay = false
        reconnectAttempts = 0
        haltTransport(lockScreen)
        onState?(.stopped, nil)
    }

    /// Load a fresh item. Each attempt gets a new `nocache` value — a reused URL
    /// can resume a stale buffered response, which AVPlayer is prone to.
    private func startStream() {
        guard wantPlay, let s = streamUrlString, let url = Self.freshUrl(s) else { return }
        cancelReconnect()
        // An interruption or a media-services reset can leave the session inactive.
        try? AVAudioSession.sharedInstance().setActive(true)
        teardownItem()
        if player?.status == .failed { player = nil } // a failed AVPlayer is unusable

        let item = AVPlayerItem(url: url)
        self.item = item

        let player = self.player ?? AVPlayer()
        player.volume = volume
        player.replaceCurrentItem(with: item)
        self.player = player

        observe(player: player, item: item)
        registerItemNotifications(item)

        if reconnectAttempts == 0 { onState?(.buffering, nil) }
        player.play()
        MPNowPlayingInfoCenter.default().playbackState = .playing
    }

    private func haltTransport(_ lockScreen: MPNowPlayingPlaybackState) {
        cancelReconnect()
        endBackgroundTask()
        stopMetadataPolling()
        lastMetadataKey = nil
        teardownItem()
        artworkTask?.cancel(); artworkTask = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        MPNowPlayingInfoCenter.default().playbackState = lockScreen
    }

    private static func freshUrl(_ s: String) -> URL? {
        guard var c = URLComponents(string: s) else { return nil }
        var q = (c.queryItems ?? []).filter { $0.name != "nocache" }
        q.append(URLQueryItem(name: "nocache", value: String(Int.random(in: 0..<1_000_000))))
        c.queryItems = q
        return c.url
    }

    // MARK: - Recovery

    // A live Icecast stream should never legitimately stall, fail, or "end" — any
    // of these is a dropped connection. Reconnect with backoff, natively.
    private func handleDrop(_ reason: String) {
        guard wantPlay, reconnectTimer == nil, !waitingForNetwork else { return }
        NSLog("[WVVY] stream dropped: %@ (attempt %d)", reason, reconnectAttempts)
        teardownItem() // the dead item must not report again
        beginBackgroundTask()
        if !networkAvailable {
            waitingForNetwork = true
            onState?(.reconnecting, nil)
            return
        }
        if reconnectAttempts >= maxReconnectAttempts {
            giveUp()
            return
        }
        let delay = min(pow(2.0, Double(reconnectAttempts)), 10)
        reconnectAttempts += 1
        onState?(.reconnecting, nil)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + delay)
        timer.setEventHandler { [weak self] in
            self?.reconnectTimer = nil
            self?.startStream()
        }
        timer.resume()
        reconnectTimer = timer
    }

    private func giveUp() {
        let message = networkAvailable ? Self.offAirMessage : "offline — no network connection"
        wantPlay = false
        reconnectAttempts = 0
        haltTransport(.stopped)
        onState?(.failed, message)
    }

    private func cancelReconnect() {
        reconnectTimer?.cancel(); reconnectTimer = nil
        waitingForNetwork = false
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "wvvy-reconnect") { [weak self] in
            // Out of background time and still silent: stop cleanly so the lock
            // screen shows stopped rather than a frozen "playing" over dead air.
            guard let self = self else { return }
            if self.wantPlay && self.player?.timeControlStatus != .playing { self.giveUp() }
            self.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func observeNetwork() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let ok = path.status == .satisfied
            DispatchQueue.main.async { self?.networkChanged(ok) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "org.wvvy.app.path"))
    }

    private func networkChanged(_ ok: Bool) {
        let was = networkAvailable
        networkAvailable = ok
        // Network came back mid-recovery: go now with a fresh budget rather than
        // waiting out the backoff.
        guard ok, !was, wantPlay, waitingForNetwork || reconnectTimer != nil else { return }
        reconnectAttempts = 0
        startStream()
    }

    // MARK: - Audio session events

    private func observeAudioSession() {
        let nc = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        nc.addObserver(forName: AVAudioSession.interruptionNotification, object: session,
                       queue: .main) { [weak self] n in self?.handleInterruption(n) }
        nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: session,
                       queue: .main) { [weak self] n in self?.handleRouteChange(n) }
        nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session,
                       queue: .main) { [weak self] _ in self?.handleMediaServicesReset() }
    }

    // A phone call, Siri, an alarm or another app's audio pauses AVPlayer without
    // any item notification. Previously nothing noticed: the UI said "playing" over
    // silence, and nothing resumed after the call.
    private func handleInterruption(_ n: Notification) {
        guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            guard wantPlay else { return }
            stopFromNative(lockScreen: .paused)
            resumeAfterInterruption = true
        case .ended:
            let rawOpts = n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: rawOpts).contains(.shouldResume)
            let resumeNow = resumeAfterInterruption && shouldResume
            resumeAfterInterruption = false
            // Live radio: reload fresh rather than resume a minutes-old buffer.
            if resumeNow { resume() }
        @unknown default:
            break
        }
    }

    // Headphones unplugged / Bluetooth or car disconnected: AVPlayer pauses itself
    // (so it doesn't blare from the speaker). Reflect that as a stop.
    private func handleRouteChange(_ n: Notification) {
        guard let raw = n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
        stopFromNative(lockScreen: .paused)
    }

    // The media server crashed: every AVFoundation object is dead. Rebuild.
    private func handleMediaServicesReset() {
        teardownItem()
        player = nil
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default,
                                                         policy: .longFormAudio, options: [])
        guard wantPlay else { return }
        reconnectAttempts = 0
        startStream()
    }

    // MARK: - Observation

    private func observe(player: AVPlayer, item: AVPlayerItem) {
        // `timeControlStatus` is the truest "is audio actually flowing" signal:
        // `.playing` means bytes are decoding, `.waitingToPlayAtSpecifiedRate`
        // means we're buffering or re-buffering. KVO can fire off-main; hop over
        // and ignore anything from an item we've since replaced.
        timeControlObs = player.observe(\.timeControlStatus, options: [.new]) { [weak self, weak item] p, _ in
            let status = p.timeControlStatus
            DispatchQueue.main.async {
                guard let self = self, let item = item, item === self.item, self.wantPlay else { return }
                switch status {
                case .playing:
                    self.reconnectAttempts = 0
                    self.endBackgroundTask()
                    self.onState?(.playing, nil)
                case .waitingToPlayAtSpecifiedRate:
                    if self.reconnectAttempts == 0 { self.onState?(.buffering, nil) }
                default:
                    break
                }
            }
        }
        statusObs = item.observe(\.status, options: [.new]) { [weak self] it, _ in
            guard it.status == .failed else { return }
            let message = it.error?.localizedDescription ?? "item failed"
            DispatchQueue.main.async {
                guard let self = self, it === self.item else { return }
                self.handleDrop(message)
            }
        }
    }

    private func registerItemNotifications(_ item: AVPlayerItem) {
        let nc = NotificationCenter.default
        let drops: [(Notification.Name, String)] = [
            (AVPlayerItem.playbackStalledNotification, "stream stalled"),
            (AVPlayerItem.failedToPlayToEndTimeNotification, "stream failed"),
            (AVPlayerItem.didPlayToEndTimeNotification, "stream ended")
        ]
        itemObservers = drops.map { name, reason in
            nc.addObserver(forName: name, object: item, queue: .main) { [weak self, weak item] _ in
                guard let self = self, let item = item, item === self.item else { return }
                self.handleDrop(reason)
            }
        }
    }

    private func teardownItem() {
        timeControlObs?.invalidate(); timeControlObs = nil
        statusObs?.invalidate(); statusObs = nil
        for o in itemObservers { NotificationCenter.default.removeObserver(o) }
        itemObservers = []
        item = nil
    }

    // MARK: - Now Playing / lock-screen metadata

    func updateNowPlaying(title: String, artist: String, album: String, artworkUrl: String?) {
        // Skip the round-trip when the track hasn't actually moved — the poll below
        // and any foreground push from JS both funnel through here, so this also
        // stops the two from fighting over the same unchanged song.
        let key = "\(artist)|\(title)"
        if key == lastMetadataKey { return }
        lastMetadataKey = key
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: artist,
            MPMediaItemPropertyAlbumTitle: album,
            // No timeline: this is what keeps the scrubber off the lock screen.
            MPNowPlayingInfoPropertyIsLiveStream: true
        ]
        // Keep the current artwork visible while the new one downloads, so the
        // lock screen doesn't flash blank on every track change.
        if let existing = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] {
            info[MPMediaItemPropertyArtwork] = existing
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        loadArtwork(artworkUrl)
    }

    private func loadArtwork(_ urlString: String?) {
        artworkTask?.cancel()
        guard let s = urlString, let url = URL(string: s) else { return }
        let task = URLSession.shared.dataTask(with: url) { data, _, _ in
            guard let data = data, let image = UIImage(data: data) else { return }
            let art = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            DispatchQueue.main.async {
                var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                info[MPMediaItemPropertyArtwork] = art
                MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            }
        }
        artworkTask = task
        task.resume()
    }

    // MARK: - Metadata polling

    // The station reports the current song over its AzuraCast API, not inline in the
    // Icecast byte stream, so we poll it. A dispatch timer on the main queue keeps
    // firing while the app is backgrounded (the process stays alive under the `audio`
    // background mode), which is precisely when the JS poller is frozen and the lock
    // screen would otherwise stick on the song that was playing at lock time.
    private func startMetadataPolling() {
        stopMetadataPolling()
        guard metadataUrl != nil else { return }
        fetchMetadata()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + metadataInterval, repeating: metadataInterval)
        timer.setEventHandler { [weak self] in self?.fetchMetadata() }
        timer.resume()
        metadataTimer = timer
    }

    private func stopMetadataPolling() {
        metadataTimer?.cancel(); metadataTimer = nil
        metadataTask?.cancel(); metadataTask = nil
    }

    private func fetchMetadata() {
        guard let url = metadataUrl else { return }
        metadataTask?.cancel()
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let task = URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self = self, let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }
            let song = (json["now_playing"] as? [String: Any])?["song"] as? [String: Any]
            func field(_ key: String) -> String {
                ((song?[key] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            // Mirror the fallbacks the JS engine applies (src/lib/playback/native.ts)
            // so the lock screen reads identically whichever layer wrote it last.
            let title = field("title")
            let artist = field("artist")
            let album = field("album")
            let art = field("art")
            DispatchQueue.main.async {
                self.updateNowPlaying(
                    title: title.isEmpty ? "Live Stream" : title,
                    artist: artist.isEmpty ? self.stationName : artist,
                    album: album.isEmpty ? self.stationDesc : album,
                    artworkUrl: art.isEmpty ? nil : art
                )
            }
        }
        metadataTask = task
        task.resume()
    }

    private func configureRemoteCommands() {
        let c = MPRemoteCommandCenter.shared()
        // Actuated here, not round-tripped through JS: a backgrounded webview may be
        // frozen, and then lock-screen play would do nothing. The JS mirror learns
        // the outcome from the state events (`playing` / `stopped`).
        c.playCommand.addTarget { [weak self] _ in self?.remotePlay() ?? .commandFailed }
        c.pauseCommand.addTarget { [weak self] _ in
            self?.stopFromNative(lockScreen: .paused); return .success
        }
        c.stopCommand.addTarget { [weak self] _ in
            self?.stopFromNative(lockScreen: .stopped); return .success
        }
        // Headphone / AirPods button.
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            if self.wantPlay { self.stopFromNative(lockScreen: .paused); return .success }
            return self.remotePlay()
        }
        // A live stream has no timeline, so keep every scrub/skip control off the
        // lock screen and car head unit — mirrors the web engine declining the
        // same Media Session actions.
        let disabled: [MPRemoteCommand] = [
            c.nextTrackCommand, c.previousTrackCommand, c.changePlaybackPositionCommand,
            c.skipForwardCommand, c.skipBackwardCommand, c.seekForwardCommand, c.seekBackwardCommand
        ]
        for cmd in disabled { cmd.isEnabled = false }
    }

    private func remotePlay() -> MPRemoteCommandHandlerStatus {
        if wantPlay { return .success }
        guard streamUrlString != nil else { return .noActionableNowPlayingItem }
        resume()
        return .success
    }
}
