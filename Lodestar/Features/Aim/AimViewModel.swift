import Foundation
import LodestarKit
import Observation

/// The state and background work behind the Aim screen.
///
/// Only low-rate values are observable (the sky rebuilt every couple of seconds, the HUD rotation, the zoom, the
/// preview). What changes with every sensor sample is not published: the overlay and the readouts ask `engine` for the
/// frame when they draw, so the view tree is not invalidated 60 times a second.
///
/// With a `previewOffset` the sky, the target and the guidance are worked out for a later (or earlier) moment while the
/// phone's pointing stays live; the screen ends the preview (`leave()`) when the tab goes away or the app moves to the
/// background.
@MainActor
@Observable
final class AimViewModel {
    /// Seconds between sky rebuilds. The sky moves 15″ per second, far below what the screen can show.
    private static let skyRefreshInterval = 2.0
    /// Seconds between searches for the target's next rise.
    private static let riseRefreshInterval = 60.0
    /// A sky built for an instant this many seconds away from the preview's counts as built for it.
    private static let skyFreshInterval: TimeInterval = 30
    private static let loopInterval: Duration = .milliseconds(33)
    /// Where the zoom of the virtual sky is remembered, so it survives the screen being rebuilt (night mode starting
    /// at dusk rebuilds the tabs) and relaunches.
    private static let fieldOfViewKey = "lodestar.aim.virtualFieldOfView"
    /// Where the zoom of the camera picture is remembered.
    private static let cameraZoomKey = "lodestar.aim.cameraZoom"
    /// The zooms the zoom button steps through while the camera picture is on, widest first.
    static let cameraZoomPresets: [Double] = [1, 2, 4, 8]

    let app: AppModel
    let engine: AimFrameEngine

    /// Preferences and calibration in effect; the screen refreshes them whenever the app model changes.
    private(set) var configuration: AimConfiguration
    private(set) var skyContent: AimSkyContent?
    private(set) var riseInfo: AimRiseInfo?
    private(set) var hudRotation = AimHUDRotation.upright
    /// The field of view along the screen's long side without a camera picture, in degrees.
    private(set) var virtualFieldOfView: Double
    /// The zoom of the camera picture asked for; the camera may support less (`cameraZoom`).
    private var requestedCameraZoom: Double
    /// An object the alignment sheet asks to be guided to. While it is set it replaces the app's target, a followed
    /// satellite and the panels of a mosaic in progress, which lead again when it is dropped. Aligning compares the
    /// sky with the sensors now, so choosing one also ends a time preview.
    var alignmentTarget: CelestialObject? {
        didSet {
            if alignmentTarget != nil { endPreview() }
            refreshMosaicGuidance(force: true)
        }
    }
    /// How far from now the sky is previewed, in seconds: 0 is live, positive looks ahead, negative back, within
    /// ±48 hours (`AimPreview.limit`). Change it with `stepPreview`, `previewAt` and `endPreview`.
    private(set) var previewOffset: TimeInterval = 0
    /// Whether the time bar above the controls is showing.
    private(set) var isTimeBarOpen = false
    /// Whether the cards and the buttons at the bottom are slid out of the way, so the reticle and the sky behind them
    /// can be seen. Kept here, not in the display, so it survives the display turning with the phone.
    private(set) var isPanelHidden = false

    @ObservationIgnored private var hasHUDRotation = false
    /// Whether the engine is leading the guidance to a satellite.
    @ObservationIgnored private var hadSatellite = false
    @ObservationIgnored private var pinchStartFieldOfView: Double?
    @ObservationIgnored private var pinchStartCameraZoom: Double?
    /// Whether the last frame was on target; `nil` when the on-target state starts afresh (another target, panel or
    /// satellite, or no guidance). Spoken guidance starts a new session at the same moments.
    @ObservationIgnored private var wasOnTarget: Bool? {
        didSet { if wasOnTarget == nil { app.spokenGuidance.reset() } }
    }
    /// The session revision and clock second the mosaic guidance was last refreshed for.
    @ObservationIgnored private var lastMosaicRefresh: (revision: Int, date: Date)?

    init(app: AppModel) {
        self.app = app
        let configuration = AimConfiguration(app: app)
        self.configuration = configuration
        engine = AimFrameEngine(motion: app.motion, configuration: configuration)
        let stored = UserDefaults.standard.double(forKey: Self.fieldOfViewKey)
        let range = AimProjectionFactory.virtualFieldOfViewRange
        virtualFieldOfView = range.contains(stored) ? stored : AimProjectionFactory.defaultVirtualFieldOfView
        let storedZoom = UserDefaults.standard.double(forKey: Self.cameraZoomKey)
        requestedCameraZoom = (1...CameraEngine.maximumZoom).contains(storedZoom) ? storedZoom : 1
        #if DEBUG
        // The visual review photographs the screen with the panels put away (`panel=hidden`).
        isPanelHidden = ScreenshotMode.current?.hidesAimPanel ?? false
        #endif
    }

    // MARK: Derived state

    /// Whether the sky is shown for another moment than now.
    var isPreviewing: Bool { previewOffset != 0 }

    /// The instant the sky, the target, the planets and the guidance are worked out for: the app clock moved by the
    /// `previewOffset`. Reads the app clock, so a view that asks for it follows the clock's seconds.
    var date: Date { AimPreview.date(now: app.clock.now, offset: previewOffset) }

    /// Whether there is a preview and `skyContent` has been rebuilt for the moment it shows.
    var isSkyBuiltForPreview: Bool {
        guard isPreviewing, let built = skyContent?.snapshot.date else { return false }
        return abs(built.timeIntervalSince(date)) <= Self.skyFreshInterval
    }

    /// Whether the Sun is up at the previewed moment, or `nil` without a preview and while the sky is still being rebuilt
    /// for the moment that was just chosen.
    var isDaylightAtPreview: Bool? {
        guard isSkyBuiltForPreview,
              let sun = skyContent?.snapshot.bodies.first(where: { $0.object.category == .sun }) else { return nil }
        return AimPreview.isDaylight(sunAltitude: sun.horizontal.altitude)
    }

    /// The mosaic being shot, shared with the Sky chart.
    var mosaicSession: MosaicSession { MosaicSession.shared }

    /// Whether the guidance leads to the panels of the mosaic in progress. The alignment sheet's star takes over while
    /// it is chosen: the arrows have to lead to the star that Sync records, not to a panel.
    var isGuidingMosaic: Bool { mosaicSession.isActive && alignmentTarget == nil }

    /// The object guidance leads to: the alignment sheet's choice, else the app's target. There is none while a satellite
    /// is the target (`satelliteSource`).
    var guidanceTarget: CelestialObject? { alignmentTarget ?? (app.satelliteAim.source == nil ? app.target : nil) }

    /// The satellite, or the peak of its pass, that guidance leads to instead of an object. The alignment sheet's choice
    /// of a star comes first, and then a mosaic in progress replaces it as it replaces the target.
    var satelliteSource: SatelliteAimSource? { alignmentTarget == nil ? app.satelliteAim.source : nil }

    /// The Starlink streak warning for the framing: worked out about once a second.
    let streak = SatelliteStreakMonitor()

    /// The optics of the camera picture behind the sky, or `nil` when the virtual lens is in use: whenever the
    /// picture is not wanted or not running.
    var cameraGeometry: CameraGeometry? {
        configuration.wantsCameraPreview && app.camera.isRunning ? app.camera.geometry : nil
    }

    /// When the camera picture behind the sky was captured, in seconds on the sensors' clock; `nil` without one. The
    /// sky is drawn with the attitude of that moment (`AimFrameEngine.frame(capturedAt:)`).
    var cameraFrameTime: Double? {
        cameraGeometry == nil ? nil : app.camera.frameCapturedAt
    }

    /// The field of view along the screen's long side in degrees: the camera's while its picture is behind the sky,
    /// else the virtual lens's.
    var fieldOfView: Double {
        cameraGeometry.map { max($0.portraitHorizontalFOV, $0.portraitVerticalFOV) } ?? virtualFieldOfView
    }

    /// The object under the reticle in `frame`, for looking around without a target.
    func nearbyObject(in frame: AimFrame) -> AimLookAround.Nearby? {
        guard let snapshot = skyContent?.snapshot else { return nil }
        return AimLookAround.nearest(to: frame.pointing.boresightVector, in: snapshot,
                                     within: AimLookAround.radius(fieldOfView: fieldOfView))
    }

    /// What the sky snapshot depends on, or `nil` while it cannot be built (no location, catalog not loaded).
    func skyInputs(for configuration: AimConfiguration) -> AimSkyInputs? {
        guard let context = app.observerContext, app.catalog.loadState == .loaded else { return nil }
        return AimSkyInputs(observer: context.observer, options: configuration.skyOptions, target: guidanceTarget,
                            horizon: context.horizon, mosaic: mosaicSession.plan, previewOffset: previewOffset)
    }

    // MARK: Configuration

    /// Takes over new preferences and calibration; nothing happens while they are unchanged.
    func apply(_ configuration: AimConfiguration) {
        guard configuration != self.configuration else { return }
        self.configuration = configuration
        engine.configure(configuration)
    }

    /// Points the engine at the current guidance target.
    func syncTarget() {
        engine.setTarget(id: guidanceTarget?.id)
        wasOnTarget = nil
    }

    /// Forgets where the target is until the next sky rebuild brings its place, and starts the on-target state afresh.
    /// Its place is out of date once the previewed moment changes or the screen has been away; with no guidance in
    /// between, the jump to the new place cannot be taken for reaching or losing the target.
    func dropTargetPosition() {
        engine.clearTargetPosition()
        wasOnTarget = nil
    }

    // MARK: Background work

    /// Rebuilds the sky for `inputs` now and then every few seconds until cancelled. Restart it (`.task(id:)`)
    /// whenever the inputs change; a build still running for older inputs is discarded.
    func keepSkyCurrent(_ inputs: AimSkyInputs?) async {
        guard let inputs else { return }
        while !Task.isCancelled {
            // Read again every round: the catalog is replaced when downloaded comets and asteroids arrive, which does
            // not restart this task. (It is never unloaded, so there is one whenever the inputs exist.)
            guard let catalog = app.catalog.catalog else { return }
            let date = AimPreview.date(now: app.clock.now, offset: inputs.previewOffset)
            let content = await Task.detached(priority: .userInitiated) {
                AimSkyContent.build(catalog: catalog, inputs: inputs, date: date)
            }.value
            guard !Task.isCancelled else { return }
            // The screen restarts this task with its next update, which can come after the preview was stepped; a sky
            // built for the moment just left must not put the old target position back.
            guard inputs.previewOffset == previewOffset else { return }
            skyContent = content
            engine.update(target: content.snapshot.target)
            try? await Task.sleep(for: .seconds(Self.skyRefreshInterval))
        }
    }

    /// Keeps `riseInfo` (when the target next rises, counted from the previewed moment) current while there is a target.
    func keepRiseInfoCurrent(_ inputs: AimSkyInputs?) async {
        guard let inputs, let target = inputs.target else {
            riseInfo = nil
            return
        }
        let observer = inputs.observer
        while !Task.isCancelled {
            let date = AimPreview.date(now: app.clock.now, offset: inputs.previewOffset)
            let info = await Task.detached(priority: .utility) {
                AimRiseInfo.compute(for: target, observer: observer, from: date)
            }.value
            guard !Task.isCancelled else { return }
            riseInfo = info
            try? await Task.sleep(for: .seconds(Self.riseRefreshInterval))
        }
    }

    /// Runs the aiming logic about 30 times a second until cancelled: the HUD rotation, the audio ticks, the spoken
    /// guidance, the Apple Watch and the haptics for reaching and leaving the target.
    func runLoop() async {
        while !Task.isCancelled {
            step()
            try? await Task.sleep(for: Self.loopInterval)
        }
    }

    private func step() {
        refreshMosaicGuidance(force: false)
        refreshSatelliteGuidance()
        streak.tick(model: self)
        guard let frame = engine.frame() else { return }
        updateHUDRotation(gravity: frame.sample.gravity)
        guard let guidance = frame.guidance else {
            if wasOnTarget != nil { stopFeedback() }
            return
        }
        app.feedback.guidanceTick(separation: guidance.separation)
        app.spokenGuidance.update(guidance)
        if app.settings.aimOnWatch {
            WatchAimLink.shared.send(guidance, targetName: watchTargetName, isNight: app.isNightModeActive)
        }
        let isOnTarget = guidance.state == .onTarget
        if let wasOnTarget, wasOnTarget != isOnTarget {
            if isOnTarget {
                app.feedback.targetAcquired()
            } else {
                app.feedback.targetLost()
            }
        }
        wasOnTarget = isOnTarget
    }

    private func updateHUDRotation(gravity: Vector3) {
        let rotation = AimHUDRotation.updated(from: hasHUDRotation ? hudRotation : nil, gravity: gravity,
                                              mount: configuration.mount)
        hasHUDRotation = true
        if rotation != hudRotation { hudRotation = rotation }
    }

    /// Silences the guidance audio and the spoken guidance; call when the screen goes away.
    func stopFeedback() {
        app.feedback.stopGuidanceAudio()
        app.spokenGuidance.stop()
        wasOnTarget = nil
    }

    /// What the watch shows as the target: the mosaic's progress, the satellite or the object the guidance leads to.
    private var watchTargetName: String {
        if isGuidingMosaic { return mosaicSession.progressText }
        if let source = satelliteSource { return source.title }
        return guidanceTarget.map(SmallBodyText.displayName) ?? ""
    }

    // MARK: Time preview

    /// Shows or hides the time bar. Hiding it does not end a preview; the chip at the top does that.
    func toggleTimeBar() {
        isTimeBarOpen.toggle()
    }

    // MARK: Panels

    /// Slides the cards and the buttons out of the way, or brings them back. Nothing they show stops: a preview, a
    /// mosaic or a followed satellite goes on, the arrow still leads to it, and a preview keeps its chip at the top.
    func togglePanel() {
        isPanelHidden.toggle()
    }

    /// Moves the previewed moment by `step`, from now when the sky is live; a step back to now ends the preview.
    func stepPreview(_ step: AimPreview.Step) {
        setPreviewOffset(previewOffset + step.seconds)
    }

    /// Shows the sky at `date` (held within 48 hours of now).
    func previewAt(_ date: Date) {
        setPreviewOffset(AimPreview.offset(to: date, from: app.clock.now))
    }

    /// Back to the live sky.
    func endPreview() {
        setPreviewOffset(0)
    }

    /// Back to the live sky and out of the time bar: the Aim tab went away, so nothing stale is left on return.
    func leave() {
        endPreview()
        if isTimeBarOpen { isTimeBarOpen = false }
    }

    private func setPreviewOffset(_ seconds: TimeInterval) {
        let offset = AimPreview.normalized(seconds)
        guard offset != previewOffset else { return }
        // Looking ahead needs a sky that stands still for the moment: a followed satellite is dropped.
        if offset != 0 { app.satelliteAim.stop() }
        previewOffset = offset
        // The target jumps with the clock: reaching or losing it because of that is not worth a buzz.
        dropTargetPosition()
        // The panel of a mosaic moves with it.
        refreshMosaicGuidance(force: true)
    }

    // MARK: Mosaic

    /// Starts shooting `plan`: the guidance leads to its first panel.
    func startMosaic(plan: MosaicPlan, title: String) {
        mosaicSession.start(plan: plan, title: title)
        refreshMosaicGuidance(force: true)
    }

    /// The current panel has been shot: guidance moves on to the next one.
    func mosaicShotTaken() {
        mosaicSession.advance()
        refreshMosaicGuidance(force: true)
    }

    /// Goes back to the previous panel.
    func mosaicPrevious() {
        mosaicSession.goBack()
        refreshMosaicGuidance(force: true)
    }

    /// Ends the mosaic; guidance leads to the target again.
    func finishMosaic() {
        mosaicSession.finish()
        refreshMosaicGuidance(force: true)
    }

    /// Points the guidance at the current panel's place in the sky at the previewed moment (the clock's time while
    /// live). A panel of an equatorial plan moves with the stars, so this runs about once a second while a mosaic is
    /// shot, and at once when the panel changes. It costs microseconds: one panel, not the plan. The panel is put
    /// aside while the alignment sheet's star is chosen (`isGuidingMosaic`) and taken up again when it is dropped.
    private func refreshMosaicGuidance(force: Bool) {
        let session = mosaicSession
        guard let plan = session.plan, alignmentTarget == nil else {
            if lastMosaicRefresh != nil {
                lastMosaicRefresh = nil
                engine.setMosaic(active: false, aim: nil)
                wasOnTarget = nil
            }
            return
        }
        let now = date
        if !force, let last = lastMosaicRefresh, last.revision == session.revision, last.date == now { return }
        // A new panel starts without a remembered on-target state, so reaching it does not buzz for the old one.
        if lastMosaicRefresh?.revision != session.revision { wasOnTarget = nil }
        lastMosaicRefresh = (session.revision, now)
        guard let panel = session.currentPanel, let context = app.observerContext else {
            engine.setMosaic(active: true, aim: nil)
            return
        }
        let pointing = MosaicGuidance.pointing(of: panel, in: plan, frame: SkyFrame(date: now, observer: context.observer))
        engine.setMosaic(active: true, aim: AimMosaicAim(
            panelIndex: panel.index, horizontal: pointing.direction, roll: pointing.roll,
            orientation: plan.orientation, isAboveHorizon: pointing.isAboveHorizon,
            lowestAltitude: pointing.lowestAltitude, onTargetThreshold: AimMosaicAim.onTargetThreshold(for: plan)))
    }

    // MARK: Satellite

    /// Points the guidance at the satellite (or the peak of its pass) at the present moment. A followed satellite moves
    /// across the sky, so this runs with every sensor tick: one `SatelliteSkyContext` and one look, a few microseconds.
    /// Real time rather than the clock's second, which would make the target jump.
    private func refreshSatelliteGuidance() {
        guard let source = satelliteSource else {
            if hadSatellite {
                hadSatellite = false
                engine.setSatellite(nil, sourceID: nil)
                wasOnTarget = nil
            }
            return
        }
        // A new source starts without a remembered on-target state, so reaching it does not buzz for the old one.
        if !hadSatellite || engine.satelliteSourceID != source.id { wasOnTarget = nil }
        hadSatellite = true
        engine.setSatellite(source.fix(at: Date()), sourceID: source.id)
    }

    // MARK: Zoom

    /// How far the camera picture is zoomed in, as the camera applies it: 1 is its full field of view.
    var cameraZoom: Double { min(requestedCameraZoom, app.camera.maximumZoom) }

    /// The camera zooms the zoom button steps through: the presets the camera supports, then its strongest zoom if
    /// that lies between presets.
    private var cameraZoomSteps: [Double] {
        let limit = app.camera.maximumZoom
        let presets = Self.cameraZoomPresets.filter { $0 <= limit + 0.05 }
        guard let strongest = presets.last, strongest + 0.05 >= limit else { return presets + [limit] }
        return presets
    }

    /// Zooms by a pinch's `magnification`, counted from the zoom when the pinch began: the camera picture while it
    /// is behind the sky, else the virtual sky.
    func updatePinch(magnification: Double) {
        guard magnification.isFinite, magnification > 0 else { return }
        if cameraGeometry != nil {
            let start = pinchStartCameraZoom ?? cameraZoom
            pinchStartCameraZoom = start
            setCameraZoom(start * magnification)
        } else {
            let start = pinchStartFieldOfView ?? virtualFieldOfView
            pinchStartFieldOfView = start
            setVirtualFieldOfView(start / magnification)
        }
    }

    func endPinch() {
        pinchStartFieldOfView = nil
        pinchStartCameraZoom = nil
        UserDefaults.standard.set(virtualFieldOfView, forKey: Self.fieldOfViewKey)
        UserDefaults.standard.set(cameraZoom, forKey: Self.cameraZoomKey)
    }

    /// Whether the zoom button's next step zooms in (rather than back out to the widest preset).
    var nextZoomStepZoomsIn: Bool {
        cameraGeometry != nil ? nextCameraZoomPreset > cameraZoom : nextFieldOfViewPreset < virtualFieldOfView
    }

    /// The preset the zoom button goes to next with the virtual sky: the next narrower one, and from the narrowest
    /// back to the widest.
    var nextFieldOfViewPreset: Double {
        let presets = AimProjectionFactory.virtualFieldOfViewPresets
        return presets.first { $0 < virtualFieldOfView - 0.5 } ?? presets[0]
    }

    /// The preset the zoom button goes to next with the camera picture: the next stronger zoom, and from the
    /// strongest back to 1×.
    var nextCameraZoomPreset: Double {
        let steps = cameraZoomSteps
        return steps.first { $0 > cameraZoom + 0.05 } ?? steps.first ?? 1
    }

    /// Zooms the camera picture, or the virtual sky without it, to the next preset.
    func stepZoom() {
        if cameraGeometry != nil {
            setCameraZoom(nextCameraZoomPreset)
            UserDefaults.standard.set(cameraZoom, forKey: Self.cameraZoomKey)
        } else {
            setVirtualFieldOfView(nextFieldOfViewPreset)
            UserDefaults.standard.set(virtualFieldOfView, forKey: Self.fieldOfViewKey)
        }
    }

    private func setVirtualFieldOfView(_ degrees: Double) {
        let range = AimProjectionFactory.virtualFieldOfViewRange
        virtualFieldOfView = AstroMath.clamp(degrees, range.lowerBound, range.upperBound)
    }

    /// Gives the shared camera this screen's zoom while the Aim tab is showing, and its full field of view otherwise,
    /// so that the camera's other user (the skyline recorder) does not inherit a zoom it cannot see the reason for.
    /// The camera keeps the zoom while it is stopped and applies it when it starts.
    func useCameraZoom(isShowing: Bool) {
        app.camera.setZoom(isShowing ? requestedCameraZoom : 1)
    }

    /// Asks for a camera zoom within what the camera supports, so the shown, saved and applied zooms agree.
    private func setCameraZoom(_ factor: Double) {
        requestedCameraZoom = AstroMath.clamp(factor, 1, app.camera.maximumZoom)
        app.camera.setZoom(requestedCameraZoom)
    }

    // MARK: Controls

    /// Turns the camera picture on or off. At night the separate "camera at night" preference decides, so
    /// switching it off does not change the daytime choice.
    func toggleCameraPreview() {
        let store = app.settingsStore
        if !app.isNightModeActive {
            store.settings.cameraPreviewEnabled = !configuration.wantsCameraPreview
        } else if configuration.wantsCameraPreview {
            store.settings.cameraPreviewAtNight = false
        } else {
            store.settings.cameraPreviewEnabled = true
            store.settings.cameraPreviewAtNight = true
        }
    }

    /// Cycles night mode: off, on, after sunset.
    func cycleNightMode() {
        switch app.settings.nightMode {
        case .off: app.settingsStore.settings.nightMode = .on
        case .on: app.settingsStore.settings.nightMode = .automatic
        case .automatic: app.settingsStore.settings.nightMode = .off
        }
    }
}
