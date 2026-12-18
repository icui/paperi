import Foundation
import PaperiCore

/// Live-mode configuration, read from
/// `~/Library/Application Support/Paperi/config.json` when present.
///
/// By default every regular (Dock-visible) application is considered. Which
/// *windows* are tiled is still decided per window by `WindowPolicy`
/// (standard, root, normal level, movable and resizable; popups, sheets,
/// dialogs, panels and menus are never tiled). This file only names apps to
/// skip, apps without native tabs, and windows that should stay floating.
public struct LiveConfig: Codable, Equatable, Sendable {
    public struct FloatRule: Codable, Equatable, Sendable {
        public var app: String
        /// Optional case-insensitive substring of the window title.
        public var titleContains: String?
        public init(app: String, titleContains: String? = nil) { self.app = app; self.titleContains = titleContains }
    }

    public enum SnapshotStyle: String, Codable, Equatable, Sendable {
        case native, simple
    }

    public enum VerticalSwipeMode: String, Codable, Equatable, Sendable { case animation, commands }

    /// The directional command assignments: six vertical swipes and turns,
    /// and four optional ⌘ + swipes. Raw values are their config keys.
    public enum SwipeSlot: String, CaseIterable, Sendable {
        case swipeUp, swipeUpRight, swipeUpLeft, swipeDown, swipeDownRight, swipeDownLeft
        case cmdSwipeLeft, cmdSwipeRight, cmdSwipeUp, cmdSwipeDown
        public static let commandSwipes: [Self] = [.cmdSwipeLeft, .cmdSwipeRight, .cmdSwipeUp, .cmdSwipeDown]
        /// Config key holding this slot's `keystroke` combination.
        public var keystrokeKey: String { rawValue + "Keystroke" }
    }

    public struct GestureConfig: Codable, Equatable, Sendable {
        public var swipeUpMode: VerticalSwipeMode
        public var swipeDownMode: VerticalSwipeMode
        public var swipeUp: SwipeDownAction
        public var swipeUpRight: SwipeDownAction
        public var swipeUpLeft: SwipeDownAction
        public var snapshotStyle: SnapshotStyle
        public var enabled: Bool
        public var fingers: Int
        /// Vertical finger travel (fraction of the trackpad) for a full close,
        /// pull or turn.
        public var travel: Double
        /// Horizontal finger travel for a full column.
        public var columnTravel: Double
        public var commitThreshold: Double
        public var flickVelocity: Double
        public var invert: Bool
        /// Swiping up closes the focused window (its front tab in a native
        /// tab group).
        public var swipeUpToClose: Bool
        /// Bundle IDs whose windows hold in-content tabs (e.g. Chrome): a
        /// swipe up closes the current tab with ⌘W instead of the window.
        public var tabCloseApps: [String]
        /// What swiping down does to the focused window.
        public var swipeDownApp: String?
        public var swipeDown: SwipeDownAction
        public var swipeDownRight: SwipeDownAction
        public var swipeDownLeft: SwipeDownAction
        /// What a quick tap with all `fingers` does.
        public var tap: TapAction
        /// The tray shows windows from every Space of its display, one row
        /// per Space, instead of only the current Space.
        public var trayAllSpaces: Bool = true
        /// Key combinations sent by slots assigned `keystroke`, stored as
        /// `swipeUpKeystroke`, `swipeDownLeftKeystroke`, etc.
        public var keystrokes: [SwipeSlot: KeyStroke] = [:]
        /// ⌘ + swipe in each direction; `none` (the default for all four)
        /// leaves ⌘ + swipes to behave like plain swipes.
        public var cmdSwipeLeft: SwipeDownAction = .none
        public var cmdSwipeRight: SwipeDownAction = .none
        public var cmdSwipeUp: SwipeDownAction = .none
        public var cmdSwipeDown: SwipeDownAction = .none
        /// Holding ⌘ turns a swipe into a command swipe.
        public var commandSwipesEnabled: Bool { SwipeSlot.commandSwipes.contains { action($0) != .none } }

        public func action(_ slot: SwipeSlot) -> SwipeDownAction {
            switch slot {
            case .swipeUp: return swipeUp
            case .swipeUpRight: return swipeUpRight
            case .swipeUpLeft: return swipeUpLeft
            case .swipeDown: return swipeDown
            case .swipeDownRight: return swipeDownRight
            case .swipeDownLeft: return swipeDownLeft
            case .cmdSwipeLeft: return cmdSwipeLeft
            case .cmdSwipeRight: return cmdSwipeRight
            case .cmdSwipeUp: return cmdSwipeUp
            case .cmdSwipeDown: return cmdSwipeDown
            }
        }

        public init(enabled: Bool = true, fingers: Int = 3, travel: Double = 0.4, columnTravel: Double = 0.3,
                    commitThreshold: Double = 0.5, flickVelocity: Double = 1.5, invert: Bool = false,
                    swipeUpToClose: Bool = true, tabCloseApps: [String] = [], swipeDown: SwipeDownAction = .newWindow,
                    swipeDownRight: SwipeDownAction = .splitRight, swipeDownLeft: SwipeDownAction = .minimize, swipeDownApp: String? = nil,
                    tap: TapAction = .tray, snapshotStyle: SnapshotStyle = .native,
                    swipeUpMode: VerticalSwipeMode = .animation, swipeDownMode: VerticalSwipeMode = .commands,
                    swipeUp: SwipeDownAction = .closeTab, swipeUpRight: SwipeDownAction = .none,
                    swipeUpLeft: SwipeDownAction = .none) {
            self.swipeUpMode = swipeUpMode
            self.swipeDownMode = swipeDownMode
            self.swipeUp = swipeUp
            self.swipeUpRight = swipeUpRight
            self.swipeUpLeft = swipeUpLeft
            self.snapshotStyle = snapshotStyle
            self.enabled = enabled
            self.fingers = fingers
            self.travel = travel
            self.columnTravel = columnTravel
            self.commitThreshold = commitThreshold
            self.flickVelocity = flickVelocity
            self.invert = invert
            self.swipeUpToClose = swipeUpToClose
            self.tabCloseApps = tabCloseApps
            self.swipeDownApp = swipeDownApp
            self.swipeDown = swipeDown
            self.swipeDownRight = swipeDownRight
            self.swipeDownLeft = swipeDownLeft
            self.tap = tap
        }

        enum CodingKeys: String, CodingKey {
            case swipeUpMode, swipeDownMode, swipeUp, swipeUpRight, swipeUpLeft
            case swipeDownApp, snapshotStyle
            case enabled, fingers, travel, columnTravel, commitThreshold, flickVelocity, invert, swipeUpToClose, tabCloseApps, swipeDown, swipeDownRight, swipeDownLeft, tap, trayAllSpaces
            /// Legacy boolean: `false` reads as `swipeDown: "none"`.
            case swipeDownToMinimize
            case swipeUpKeystroke, swipeUpRightKeystroke, swipeUpLeftKeystroke
            case swipeDownKeystroke, swipeDownRightKeystroke, swipeDownLeftKeystroke
            case cmdSwipeLeft, cmdSwipeRight, cmdSwipeUp, cmdSwipeDown
            case cmdSwipeLeftKeystroke, cmdSwipeRightKeystroke, cmdSwipeUpKeystroke, cmdSwipeDownKeystroke
        }

        /// Omitted keys keep their defaults.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = GestureConfig()
            swipeUpMode = try c.decodeIfPresent(VerticalSwipeMode.self, forKey: .swipeUpMode) ?? d.swipeUpMode
            swipeDownMode = try c.decodeIfPresent(VerticalSwipeMode.self, forKey: .swipeDownMode) ?? d.swipeDownMode
            swipeUp = try c.decodeIfPresent(SwipeDownAction.self, forKey: .swipeUp) ?? d.swipeUp
            swipeUpRight = try c.decodeIfPresent(SwipeDownAction.self, forKey: .swipeUpRight) ?? d.swipeUpRight
            swipeUpLeft = try c.decodeIfPresent(SwipeDownAction.self, forKey: .swipeUpLeft) ?? d.swipeUpLeft
            snapshotStyle = try c.decodeIfPresent(SnapshotStyle.self, forKey: .snapshotStyle) ?? d.snapshotStyle
            swipeDownApp = try c.decodeIfPresent(String.self, forKey: .swipeDownApp)
            if let app = swipeDownApp, app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw DecodingError.dataCorruptedError(forKey: .swipeDownApp, in: c, debugDescription: "expected an app bundle ID")
            }
            enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
            fingers = try c.decodeIfPresent(Int.self, forKey: .fingers) ?? d.fingers
            travel = try c.decodeIfPresent(Double.self, forKey: .travel) ?? d.travel
            columnTravel = try c.decodeIfPresent(Double.self, forKey: .columnTravel) ?? d.columnTravel
            commitThreshold = try c.decodeIfPresent(Double.self, forKey: .commitThreshold) ?? d.commitThreshold
            flickVelocity = try c.decodeIfPresent(Double.self, forKey: .flickVelocity) ?? d.flickVelocity
            invert = try c.decodeIfPresent(Bool.self, forKey: .invert) ?? d.invert
            swipeUpToClose = try c.decodeIfPresent(Bool.self, forKey: .swipeUpToClose) ?? d.swipeUpToClose
            if !c.contains(.swipeUpMode), !swipeUpToClose {
                swipeUpMode = .commands
                if !c.contains(.swipeUp) { swipeUp = .none }
            }
            tabCloseApps = try c.decodeIfPresent([String].self, forKey: .tabCloseApps) ?? d.tabCloseApps
            swipeDownRight = try c.decodeIfPresent(SwipeDownAction.self, forKey: .swipeDownRight) ?? d.swipeDownRight
            swipeDownLeft = try c.decodeIfPresent(SwipeDownAction.self, forKey: .swipeDownLeft) ?? d.swipeDownLeft
            tap = try c.decodeIfPresent(TapAction.self, forKey: .tap) ?? d.tap
            trayAllSpaces = try c.decodeIfPresent(Bool.self, forKey: .trayAllSpaces) ?? d.trayAllSpaces
            if let raw = try c.decodeIfPresent(String.self, forKey: .swipeDown) {
                guard let action = SwipeDownAction(rawValue: raw) else {
                    throw DecodingError.dataCorruptedError(forKey: .swipeDown, in: c,
                        debugDescription: "expected a supported directional swipe action, got \(raw)")
                }
                swipeDown = action
            } else if try c.decodeIfPresent(Bool.self, forKey: .swipeDownToMinimize) == false {
                swipeDown = .none
            } else {
                swipeDown = d.swipeDown
            }
            cmdSwipeLeft = try c.decodeIfPresent(SwipeDownAction.self, forKey: .cmdSwipeLeft) ?? d.cmdSwipeLeft
            cmdSwipeRight = try c.decodeIfPresent(SwipeDownAction.self, forKey: .cmdSwipeRight) ?? d.cmdSwipeRight
            cmdSwipeUp = try c.decodeIfPresent(SwipeDownAction.self, forKey: .cmdSwipeUp) ?? d.cmdSwipeUp
            cmdSwipeDown = try c.decodeIfPresent(SwipeDownAction.self, forKey: .cmdSwipeDown) ?? d.cmdSwipeDown
            if SwipeSlot.allCases.map(action).contains(where: \.opensApp), swipeDownApp == nil {
                throw DecodingError.dataCorruptedError(forKey: .swipeDownApp, in: c, debugDescription: "openApp/openAppWindow requires swipeDownApp (an app bundle ID)")
            }
            for slot in SwipeSlot.allCases {
                let key = CodingKeys(rawValue: slot.keystrokeKey)!
                if let raw = try c.decodeIfPresent(String.self, forKey: key) {
                    guard let stroke = KeyStroke(raw) else {
                        throw DecodingError.dataCorruptedError(forKey: key, in: c,
                            debugDescription: "expected a key combination such as \"ctrl-left\" or \"cmd-shift-leftbracket\", got \(raw)")
                    }
                    keystrokes[slot] = stroke
                }
                if action(slot) == .keystroke, keystrokes[slot] == nil {
                    throw DecodingError.dataCorruptedError(forKey: key, in: c,
                        debugDescription: "\(slot.rawValue): keystroke requires \(slot.keystrokeKey) (e.g. \"ctrl-left\")")
                }
            }
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(snapshotStyle, forKey: .snapshotStyle)
            try c.encode(swipeUpMode, forKey: .swipeUpMode)
            try c.encode(swipeDownMode, forKey: .swipeDownMode)
            try c.encode(swipeUp, forKey: .swipeUp)
            try c.encode(swipeUpRight, forKey: .swipeUpRight)
            try c.encode(swipeUpLeft, forKey: .swipeUpLeft)
            try c.encode(enabled, forKey: .enabled); try c.encode(fingers, forKey: .fingers)
            try c.encode(travel, forKey: .travel); try c.encode(columnTravel, forKey: .columnTravel)
            try c.encode(commitThreshold, forKey: .commitThreshold)
            try c.encode(flickVelocity, forKey: .flickVelocity); try c.encode(invert, forKey: .invert)
            try c.encode(swipeUpToClose, forKey: .swipeUpToClose); try c.encode(tabCloseApps, forKey: .tabCloseApps)
            try c.encodeIfPresent(swipeDownApp, forKey: .swipeDownApp)
            try c.encode(swipeDown.rawValue, forKey: .swipeDown)
            try c.encode(swipeDownRight, forKey: .swipeDownRight)
            try c.encode(swipeDownLeft, forKey: .swipeDownLeft)
            try c.encode(tap, forKey: .tap)
            try c.encode(trayAllSpaces, forKey: .trayAllSpaces)
            try c.encode(cmdSwipeLeft, forKey: .cmdSwipeLeft)
            try c.encode(cmdSwipeRight, forKey: .cmdSwipeRight)
            try c.encode(cmdSwipeUp, forKey: .cmdSwipeUp)
            try c.encode(cmdSwipeDown, forKey: .cmdSwipeDown)
            for (slot, stroke) in keystrokes {
                try c.encode(stroke.spec, forKey: CodingKeys(rawValue: slot.keystrokeKey)!)
            }
        }
    }

    /// Actions shared by all six directional swipe assignments.
    public enum SwipeDownAction: String, Codable, Equatable, Sendable, CaseIterable {
        case closeTab, minimize, newWindow, openApp, openAppWindow, none
        case focusLeft, focusRight, focusUp, focusDown, tray
        case swapLeft, swapRight, swapUp, swapDown
        case alignLeft, center, alignRight, split, splitRight, slurp, barf, float
        case widthIncrease, widthDecrease, heightIncrease, heightDecrease
        /// Sends the slot's configured key combination to the frontmost app.
        case keystroke

        public var command: [String]? {
            switch self {
            case .focusLeft: return ["focus", "left"]
            case .focusRight: return ["focus", "right"]
            case .focusUp: return ["focus", "up"]
            case .focusDown: return ["focus", "down"]
            case .swapLeft: return ["swap", "left"]
            case .swapRight: return ["swap", "right"]
            case .swapUp: return ["swap", "up"]
            case .swapDown: return ["swap", "down"]
            case .alignLeft: return ["align", "left"]
            case .alignRight: return ["align", "right"]
            case .splitRight: return ["split", "right"]
            case .widthIncrease: return ["width", "+"]
            case .widthDecrease: return ["width", "-"]
            case .heightIncrease: return ["height", "+"]
            case .heightDecrease: return ["height", "-"]
            case .tray, .center, .split, .slurp, .barf, .float: return [rawValue]
            case .closeTab, .minimize, .newWindow, .openApp, .openAppWindow, .none, .keystroke: return nil
            }
        }

        public var title: String {
            switch self {
            case .closeTab: return "Close Tab"
            case .minimize: return "Minimize Window"
            case .newWindow: return "New Window"
            case .openApp: return "Open Application"
            case .openAppWindow: return "Open New Application Window"
            case .none: return "None"
            case .keystroke: return "Send Keystroke"
            default: return HotKeyBindings.actionLabel(command!.joined(separator: " "))
            }
        }

        /// Acts on the app configured in `swipeDownApp`.
        public var opensApp: Bool { self == .openApp || self == .openAppWindow }

        public static var groups: [(String, [Self])] { [
            ("Window Actions", [.newWindow, .closeTab, .minimize, .openApp, .openAppWindow, .float]),
            ("Navigation", [.focusLeft, .focusRight, .focusUp, .focusDown, .tray]),
            ("Move Windows", [.swapLeft, .swapRight, .swapUp, .swapDown]),
            ("Column Layout", [.alignLeft, .center, .alignRight, .split, .splitRight, .slurp, .barf]),
            ("Size", [.widthDecrease, .widthIncrease, .heightDecrease, .heightIncrease]),
            ("Keyboard", [.keystroke])
        ] }
    }

    /// A gesture-finger tap shows the thumbnail tray centred on the pointer
    /// (`tray`), or does nothing (`none`).
    public enum TapAction: String, Codable, Equatable, Sendable, CaseIterable { case tray, none }

    /// Where focus goes when the focused tiled window closes: the column to
    /// the `left` (else right), to the `right` (else left), or wherever macOS
    /// puts it (`system`). A surviving tab or stacked window keeps the column.
    public enum FocusAfterClose: String, Codable, Equatable, Sendable, CaseIterable { case left, right, system }

    /// When set, only these bundle IDs are managed (the `--app` flag).
    public var include: [String]?
    /// Bundle IDs never managed, in addition to `defaultExclude`.
    public var exclude: [String]
    /// Apps without native macOS tabs whose tab bars are drawn in-content.
    public var singleton: [String]
    /// Built-in singleton apps opted back into native tab discovery.
    /// Explicit entries in `singleton` take precedence.
    public var singletonExclude: [String] = []
    public static let defaultSingleton: Set<String> = ["us.zoom.xos"]
    /// Apps whose windows are admitted under the original, strict tab rules:
    /// any direct `AXTabGroup` or empty AX role withholds the window. The
    /// fallback if the structural rules mistake an app's native tab bar for
    /// in-content tabs. `"*"` applies strict rules to every app.
    public var strictTabDetection: [String] = []
    /// Windows that stay floating (not tiled) while still managed for focus.
    public var float: [FloatRule]
    /// Windows tiled even though they look like utility windows (no
    /// fullscreen button), e.g. System Settings.
    public var tile: [FloatRule]
    /// Apps whose newly opened windows join a column holding a single window
    /// of a listed app on the same Space, stacked below it (at most two per
    /// column), instead of opening a column of their own.
    public var autoStack: [String] = []
    /// Focus-scroll duration in seconds; zero disables animation.
    public var autoCenter: Bool = true
    public var autoCenterThreshold: Double = 0.75
    public var focusScrollDuration: Double?
    public var focusAfterClose: FocusAfterClose
    public var gap: Double?
    /// Page dots shown always, never, or temporarily during horizontal swipes.
    public enum BottomDotsVisibility: String, Codable, CaseIterable, Sendable {
        case visible, hidden, auto
    }
    public var bottomDotsVisibility: BottomDotsVisibility = .auto
    public var outerGap: Double?
    /// Dragging the gap between two tiled windows resizes both; a handle
    /// appears only while the pointer is over the gap.
    public var gapResize: Bool = true
    /// Key spec → command (as accepted by `paperi msg`), merged over the
    /// built-in PaperWM bindings; `null` removes a default binding.
    public var hotkeys: [String: String?]
    /// Disable all global shortcuts without removing their bindings.
    public var hotkeysEnabled: Bool = true
    /// Mask over the column a dragged window would swap with, `#RRGGBB[AA]`.
    public var swapHighlight: String?
    public static let defaultSwapHighlight = "#0A84FF4D"
    public var swapHighlightColor: HexColor { swapHighlight.flatMap(HexColor.init) ?? HexColor(Self.defaultSwapHighlight)! }
    /// Trackpad swipe gesture configuration.
    public var gesture: GestureConfig

    public init(include: [String]? = nil, exclude: [String] = [], singleton: [String] = [], singletonExclude: [String] = [],
                float: [FloatRule] = [], tile: [FloatRule] = [], gap: Double? = nil, outerGap: Double? = nil,
                gesture: GestureConfig? = nil) {
        self.include = include; self.exclude = exclude; self.singleton = singleton
        self.singletonExclude = singletonExclude
        self.float = float; self.tile = tile; self.gap = gap; self.outerGap = outerGap
        self.hotkeys = [:]
        self.focusAfterClose = .left
        self.gesture = gesture ?? GestureConfig()
    }

    enum CodingKeys: String, CodingKey {
        case autoCenter, autoCenterThreshold, autoStack, bottomDotsVisibility, include, exclude, singleton, singletonExclude, strictTabDetection, float, tile, gap, outerGap, gapResize, hotkeys, hotkeysEnabled, swapHighlight, focusScrollDuration, focusAfterClose, gesture
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        include = try c.decodeIfPresent([String].self, forKey: .include)
        exclude = try c.decodeIfPresent([String].self, forKey: .exclude) ?? []
        singleton = try c.decodeIfPresent([String].self, forKey: .singleton) ?? []
        singletonExclude = try c.decodeIfPresent([String].self, forKey: .singletonExclude) ?? []
        strictTabDetection = try c.decodeIfPresent([String].self, forKey: .strictTabDetection) ?? []
        float = try c.decodeIfPresent([FloatRule].self, forKey: .float) ?? []
        tile = try c.decodeIfPresent([FloatRule].self, forKey: .tile) ?? []
        autoStack = try c.decodeIfPresent([String].self, forKey: .autoStack) ?? []
        autoCenter = try c.decodeIfPresent(Bool.self, forKey: .autoCenter) ?? true
        autoCenterThreshold = try c.decodeIfPresent(Double.self, forKey: .autoCenterThreshold) ?? 0.75
        guard autoCenterThreshold.isFinite, autoCenterThreshold > 0, autoCenterThreshold <= 1 else {
            throw DecodingError.dataCorruptedError(forKey: .autoCenterThreshold, in: c,
                debugDescription: "expected a width fraction greater than 0 and at most 1")
        }
        focusScrollDuration = try c.decodeIfPresent(Double.self, forKey: .focusScrollDuration)
        if let duration = focusScrollDuration, !duration.isFinite || duration < 0 || duration > 1 {
            throw DecodingError.dataCorruptedError(forKey: .focusScrollDuration, in: c, debugDescription: "expected seconds from 0 to 1")
        }
        if let raw = try c.decodeIfPresent(String.self, forKey: .focusAfterClose) {
            guard let value = FocusAfterClose(rawValue: raw) else {
                throw DecodingError.dataCorruptedError(forKey: .focusAfterClose, in: c,
                    debugDescription: "expected left, right or system, got \(raw)")
            }
            focusAfterClose = value
        } else {
            focusAfterClose = .left
        }
        if let visibility = try c.decodeIfPresent(BottomDotsVisibility.self, forKey: .bottomDotsVisibility) {
            bottomDotsVisibility = visibility
        } else {
            enum LegacyKeys: String, CodingKey { case bottom }
            let legacy = try decoder.container(keyedBy: LegacyKeys.self)
            switch try legacy.decodeIfPresent(String.self, forKey: .bottom) {
            case nil: bottomDotsVisibility = .auto
            case "dot", "dots", "thumbnail": bottomDotsVisibility = .visible
            case "none": bottomDotsVisibility = .hidden
            case let value:
                throw DecodingError.dataCorruptedError(forKey: .bottom, in: legacy,
                    debugDescription: "unknown bottom indicator: \(value ?? "")")
            }
        }
        gap = try c.decodeIfPresent(Double.self, forKey: .gap)
        outerGap = try c.decodeIfPresent(Double.self, forKey: .outerGap)
        gapResize = try c.decodeIfPresent(Bool.self, forKey: .gapResize) ?? true
        hotkeysEnabled = try c.decodeIfPresent(Bool.self, forKey: .hotkeysEnabled) ?? true
        hotkeys = try c.decodeIfPresent([String: String?].self, forKey: .hotkeys) ?? [:]
        swapHighlight = try c.decodeIfPresent(String.self, forKey: .swapHighlight)
        if let swapHighlight, HexColor(swapHighlight) == nil {
            throw DecodingError.dataCorruptedError(forKey: .swapHighlight, in: c,
                debugDescription: "expected #RRGGBB or #RRGGBBAA, got \(swapHighlight)")
        }
        if let g = try c.decodeIfPresent(GestureConfig.self, forKey: .gesture) {
            if g.fingers != 3 && g.fingers != 4 {
                throw DecodingError.dataCorruptedError(forKey: .gesture, in: c, debugDescription: "expected 3 or 4 fingers")
            }
            if !g.travel.isFinite || g.travel <= 0 || g.travel > 1 {
                throw DecodingError.dataCorruptedError(forKey: .gesture, in: c, debugDescription: "expected travel in (0, 1]")
            }
            if !g.columnTravel.isFinite || g.columnTravel <= 0 || g.columnTravel > 1 {
                throw DecodingError.dataCorruptedError(forKey: .gesture, in: c, debugDescription: "expected columnTravel in (0, 1]")
            }
            if !g.commitThreshold.isFinite || g.commitThreshold <= 0 || g.commitThreshold > 1 {
                throw DecodingError.dataCorruptedError(forKey: .gesture, in: c, debugDescription: "expected commitThreshold in (0, 1]")
            }
            if !g.flickVelocity.isFinite || g.flickVelocity <= 0 {
                throw DecodingError.dataCorruptedError(forKey: .gesture, in: c, debugDescription: "expected positive flickVelocity")
            }
            gesture = g
        } else {
            gesture = GestureConfig()
        }
    }

    /// System UI and agents whose windows must never be tiled, plus Paperi.
    public static let defaultExclude: Set<String> = [
        "com.apple.controlcenter", "com.apple.notificationcenterui", "com.apple.dock", "com.apple.systemuiserver",
        "com.apple.Spotlight", "com.apple.WindowManager", "com.apple.screencaptureui", "com.apple.PIPAgent",
        "com.apple.loginwindow", "com.apple.UserNotificationCenter", "com.apple.CoreServicesUIAgent",
        "com.apple.SecurityAgent", "com.apple.universalcontrol", "com.apple.TextInputMenuAgent",
        "dev.paperi.app",
    ]

    /// Starter file written by the menu's "Open Config…" when none exists.
    public static let template = """
    {
      "exclude": [],
      "float": [],
      "tile": [],
      "autoStack": [],
      "singleton": [],
      "singletonExclude": [],
      "strictTabDetection": [],
      "focusScrollDuration": 0.22,
      "autoCenter": true,
      "autoCenterThreshold": 0.75,
      "focusAfterClose": "left",
      "gap": 8,
      "outerGap": 8,
      "gapResize": true,
      "bottomDotsVisibility": "auto",
      "swapHighlight": "#0A84FF4D",
      "gesture": {
        "snapshotStyle": "native",
        "enabled": true,
        "fingers": 3,
        "travel": 0.4,
        "columnTravel": 0.3,
        "commitThreshold": 0.5,
        "flickVelocity": 1.5,
        "invert": false,
        "swipeUpMode": "animation",
        "swipeDownMode": "commands",
        "swipeUp": "closeTab",
        "swipeUpRight": "none",
        "swipeUpLeft": "none",
        "swipeUpToClose": true,
        "tabCloseApps": [],
        "swipeDown": "newWindow",
        "swipeDownRight": "splitRight",
        "swipeDownLeft": "minimize",
        "tap": "tray",
        "trayAllSpaces": true
      },
      "hotkeys": {
        "alt-cmd-j": "focus left",
        "alt-cmd-k": "focus right"
      }
    }

    """

    public static var defaultURL: URL { LiveManager.supportDirectory.appendingPathComponent("config.json") }

    public static func load(from url: URL = defaultURL) throws -> LiveConfig {
        guard FileManager.default.fileExists(atPath: url.path) else { return LiveConfig() }
        return try JSONDecoder().decode(LiveConfig.self, from: Data(contentsOf: url))
    }

    /// `regular` is `NSApplication.ActivationPolicy.regular`: accessory/agent
    /// apps are only managed when explicitly included.
    public func manages(bundleID: String?, regular: Bool) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        if Self.defaultExclude.contains(bundleID) || exclude.contains(bundleID) { return false }
        if let include { return include.contains(bundleID) }
        return regular
    }

    /// Zoom's meeting canvas exposes an AXTabGroup without AXTabs. Its
    /// windows are independent, so native AppKit tab discovery cannot admit it.
    public func usesSingletonWindows(bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        if singleton.contains(bundleID) { return true }
        return Self.defaultSingleton.contains(bundleID) && !singletonExclude.contains(bundleID)
    }

    public func usesStrictTabDetection(bundleID: String?) -> Bool {
        strictTabDetection.contains("*") || bundleID.map(strictTabDetection.contains) == true
    }

    public func autoStacks(bundleID: String?) -> Bool { bundleID.map(autoStack.contains) ?? false }

    public func floats(bundleID: String, title: String?) -> Bool { Self.matches(float, bundleID, title) }
    public func tiles(bundleID: String, title: String?) -> Bool { Self.matches(tile, bundleID, title) }

    /// Bundle IDs referenced by a `float` or `tile` rule that matches on window title.
    public var titleRuleBundleIDs: Set<String> {
        Set((float + tile).compactMap { rule in
            guard let needle = rule.titleContains, !needle.isEmpty else { return nil }
            return rule.app
        })
    }

    /// Whether any `float` or `tile` rule inspects window titles for `bundleID`.
    public func observesTitle(bundleID: String?) -> Bool {
        bundleID.map(titleRuleBundleIDs.contains) ?? false
    }

    private static func matches(_ rules: [FloatRule], _ bundleID: String, _ title: String?) -> Bool {
        rules.contains { rule in
            guard rule.app == bundleID else { return false }
            guard let needle = rule.titleContains, !needle.isEmpty else { return true }
            return title?.localizedCaseInsensitiveContains(needle) == true
        }
    }
}
