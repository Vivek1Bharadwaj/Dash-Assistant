import AppKit
import Carbon.HIToolbox
import Foundation

final class HotkeyManager {
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var globalMonitor: Any?
    private var localMonitor: Any?

    private var rightOptionIsDown = false
    private var rightOptionPressTime: TimeInterval = 0
    private var rightOptionDirty = false
    private var dictationHoldTriggered = false
    private var lastTapReleaseTime: TimeInterval = 0
    private var lockedDictationActive = false
    private var suppressNextRightOptionRelease = false
    private var holdTimer: DispatchWorkItem?

    private var leftOptionIsDown = false
    private var leftOptionPressTime: TimeInterval = 0
    private var leftOptionDirty = false
    private var lastLeftTapReleaseTime: TimeInterval = 0
    private var suppressNextLeftOptionRelease = false

    private var loggedUntrusted = false

    private let holdThreshold: TimeInterval = 0.24
    private let doubleTapWindow: TimeInterval = 0.40

    var isTapInstalled: Bool {
        eventTap != nil
    }

    var onDictationHoldStart: (() -> Void)?
    var onDictationHoldEnd: (() -> Void)?
    var onDictationLockedToggle: (() -> Void)?
    var onDictationCancel: (() -> Void)?
    var onDictationAbortDirty: (() -> Void)?
    var onAlwaysAliveToggle: (() -> Void)?
    var onSpaceInterrupt: (() -> Bool)?
    var onDebugLog: ((String) -> Void)?

    func syncLockedDictationState(_ active: Bool) {
        lockedDictationActive = active
    }

    @discardableResult
    func cancelLockedDictationIfActiveForTest() -> Bool {
        processKeyDown(keyCode: kVK_Escape)
    }

    @discardableResult
    func start(promptAccessibility: Bool = false) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: promptAccessibility] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)

        if trusted {
            if let tap = eventTap {
                if !CGEvent.tapIsEnabled(tap: tap) {
                    CGEvent.tapEnable(tap: tap, enable: true)
                }
                return true
            }

            let mask = (1 << CGEventType.flagsChanged.rawValue)
                | (1 << CGEventType.keyDown.rawValue)
                | (1 << CGEventType.keyUp.rawValue)

            let userInfo = Unmanaged.passUnretained(self).toOpaque()
            if let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: CGEventMask(mask),
                callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                    guard let refcon else { return Unmanaged.passUnretained(event) }
                    let manager = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()
                    let consume = manager.handleCGEvent(type: type, event: event)
                    return consume ? nil : Unmanaged.passUnretained(event)
                },
                userInfo: userInfo
            ) {
                let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
                CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
                CGEvent.tapEnable(tap: tap, enable: true)
                eventTap = tap
                runLoopSource = source
                loggedUntrusted = false
                removeFallbackMonitors()
                onDebugLog?("Hotkey CGEventTap installed (trusted=true, mode=defaultTap)")
            } else {
                installFallbackMonitorsIfNeeded()
                onDebugLog?("Hotkey CGEventTap failed despite trusted=true; using NSEvent global+local monitors")
            }
        } else {
            installFallbackMonitorsIfNeeded()
            if !loggedUntrusted {
                loggedUntrusted = true
                onDebugLog?("Accessibility not yet trusted (trusted=false); using NSEvent global+local monitors")
            }
        }

        return trusted && eventTap != nil
    }

    func stop() {
        resetModifierState()
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
        removeFallbackMonitors()
    }

    private func resetModifierState() {
        holdTimer?.cancel()
        holdTimer = nil
        rightOptionIsDown = false
        rightOptionDirty = false
        dictationHoldTriggered = false
        suppressNextRightOptionRelease = false
        leftOptionIsDown = false
        leftOptionDirty = false
        suppressNextLeftOptionRelease = false
    }

    private func installFallbackMonitorsIfNeeded() {
        if globalMonitor == nil {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
                self?.handleNSEvent(event)
            }
        }
        if localMonitor == nil {
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
                guard let self else { return event }
                let consumed = self.handleNSEvent(event)
                return consumed ? nil : event
            }
        }
    }

    private func removeFallbackMonitors() {
        if let monitor = globalMonitor {
            NSEvent.removeMonitor(monitor)
            globalMonitor = nil
        }
        if let monitor = localMonitor {
            NSEvent.removeMonitor(monitor)
            localMonitor = nil
        }
    }

    @discardableResult
    private func handleNSEvent(_ event: NSEvent) -> Bool {
        if event.type == .flagsChanged {
            let flags = event.modifierFlags
            let rawFlags = UInt64(flags.rawValue)
            routeModifierFlags(
                keyCode: Int(event.keyCode),
                rawFlags: rawFlags,
                hasOption: flags.contains(.option),
                hasOtherMods: flags.contains(.command) || flags.contains(.control) || flags.contains(.shift),
                uptime: ProcessInfo.processInfo.systemUptime
            )
            return false
        } else if event.type == .keyDown {
            let flags = event.modifierFlags
            let hasMods = flags.contains(.command) || flags.contains(.control) || flags.contains(.option) || flags.contains(.shift)
            return processKeyDown(keyCode: Int(event.keyCode), hasMods: hasMods)
        }
        return false
    }

    private func handleCGEvent(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            resetModifierState()
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            onDebugLog?("Hotkey CGEventTap re-enabled after timeout/input disable")
            return false
        }

        let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags

        if type == .flagsChanged {
            let hasOtherMods = flags.contains(.maskCommand) || flags.contains(.maskControl) || flags.contains(.maskShift)
            routeModifierFlags(
                keyCode: keyCode,
                rawFlags: flags.rawValue,
                hasOption: flags.contains(.maskAlternate),
                hasOtherMods: hasOtherMods,
                uptime: ProcessInfo.processInfo.systemUptime
            )
            return false
        } else if type == .keyDown {
            let hasMods = flags.contains(.maskCommand) || flags.contains(.maskControl) || flags.contains(.maskAlternate) || flags.contains(.maskShift)
            return processKeyDown(keyCode: keyCode, hasMods: hasMods)
        }
        return false
    }

    func routeModifierFlags(
        keyCode: Int,
        rawFlags: UInt64,
        hasOption: Bool,
        hasOtherMods: Bool,
        uptime: TimeInterval
    ) {
        let leftAltMask = UInt64(0x00000020)
        let rightAltMask = UInt64(0x00000040)
        let hasDeviceAltBits = (rawFlags & (leftAltMask | rightAltMask)) != 0

        let isRightDown: Bool
        let isLeftDown: Bool
        if hasDeviceAltBits {
            isRightDown = hasOption && (rawFlags & rightAltMask) != 0
            isLeftDown = hasOption && (rawFlags & leftAltMask) != 0
        } else if !hasOption {
            isRightDown = false
            isLeftDown = false
        } else {
            isRightDown = keyCode == kVK_RightOption ? true : rightOptionIsDown
            isLeftDown = keyCode == kVK_Option ? true : leftOptionIsDown
        }

        if keyCode == kVK_RightOption || rightOptionIsDown || isRightDown != rightOptionIsDown {
            processFlagsChanged(
                keyCode: kVK_RightOption,
                isOptionDown: isRightDown,
                hasOtherMods: hasOtherMods,
                uptime: uptime
            )
        }
        if keyCode == kVK_Option || leftOptionIsDown || isLeftDown != leftOptionIsDown {
            processLeftOptionFlagsChanged(
                keyCode: kVK_Option,
                isOptionDown: isLeftDown,
                hasOtherMods: hasOtherMods,
                uptime: uptime
            )
        }
    }

    func processLeftOptionFlagsChanged(
        keyCode: Int,
        isOptionDown: Bool,
        hasOtherMods: Bool,
        uptime: TimeInterval
    ) {
        guard keyCode == kVK_Option || leftOptionIsDown else { return }

        if isOptionDown && !leftOptionIsDown && !hasOtherMods {
            leftOptionIsDown = true
            leftOptionDirty = false
            leftOptionPressTime = uptime

            if (uptime - lastLeftTapReleaseTime) <= doubleTapWindow {
                lastLeftTapReleaseTime = 0
                suppressNextLeftOptionRelease = true
                DispatchQueue.main.async { [weak self] in
                    self?.onDebugLog?("LeftOption double-press -> toggle listening")
                    self?.onAlwaysAliveToggle?()
                }
            }
        } else if !isOptionDown && leftOptionIsDown {
            leftOptionIsDown = false
            if suppressNextLeftOptionRelease {
                suppressNextLeftOptionRelease = false
                return
            }
            let heldSeconds = uptime - leftOptionPressTime
            if !leftOptionDirty && heldSeconds < 0.30 {
                lastLeftTapReleaseTime = uptime
            } else {
                lastLeftTapReleaseTime = 0
            }
        }
    }

    func processFlagsChanged(
        keyCode: Int,
        isOptionDown: Bool,
        hasOtherMods: Bool,
        uptime: TimeInterval
    ) {
        if keyCode == kVK_Option {
            processLeftOptionFlagsChanged(
                keyCode: keyCode,
                isOptionDown: isOptionDown,
                hasOtherMods: hasOtherMods,
                uptime: uptime
            )
            return
        }
        guard keyCode == kVK_RightOption || rightOptionIsDown else { return }

        if isOptionDown && !rightOptionIsDown && !hasOtherMods {
            rightOptionIsDown = true
            rightOptionDirty = false
            dictationHoldTriggered = false
            rightOptionPressTime = uptime

            if lockedDictationActive {
                lockedDictationActive = false
                suppressNextRightOptionRelease = true
                DispatchQueue.main.async { [weak self] in
                    self?.onDebugLog?("RightOption -> stop locked dictation")
                    self?.onDictationLockedToggle?()
                }
                return
            }

            if (uptime - lastTapReleaseTime) <= doubleTapWindow {
                lastTapReleaseTime = 0
                lockedDictationActive = true
                suppressNextRightOptionRelease = true
                DispatchQueue.main.async { [weak self] in
                    self?.onDebugLog?("RightOption double-press -> start locked dictation")
                    self?.onDictationLockedToggle?()
                }
                return
            }

            holdTimer?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.rightOptionIsDown, !self.rightOptionDirty, !self.lockedDictationActive else { return }
                self.dictationHoldTriggered = true
                self.onDebugLog?("RightOption hold -> start hold dictation")
                self.onDictationHoldStart?()
            }
            holdTimer = work
            DispatchQueue.main.asyncAfter(deadline: .now() + holdThreshold, execute: work)
        } else if !isOptionDown && rightOptionIsDown {
            rightOptionIsDown = false
            holdTimer?.cancel()
            holdTimer = nil

            if suppressNextRightOptionRelease {
                suppressNextRightOptionRelease = false
                dictationHoldTriggered = false
                return
            }

            let heldSeconds = uptime - rightOptionPressTime
            if !rightOptionDirty {
                if dictationHoldTriggered {
                    lastTapReleaseTime = 0
                    DispatchQueue.main.async { [weak self] in
                        self?.onDebugLog?("RightOption release -> finish hold dictation")
                        self?.onDictationHoldEnd?()
                    }
                } else if heldSeconds < holdThreshold {
                    lastTapReleaseTime = uptime
                } else {
                    lastTapReleaseTime = 0
                }
            } else if dictationHoldTriggered {
                DispatchQueue.main.async { [weak self] in
                    self?.onDictationAbortDirty?()
                }
            }
            dictationHoldTriggered = false
        }
    }

    func processKeyDown(keyCode: Int, hasMods: Bool = false) -> Bool {
        if keyCode == kVK_Space && !hasMods, let onSpaceInterrupt, onSpaceInterrupt() {
            onDebugLog?("Spacebar -> interrupt speaking")
            return true
        }
        if keyCode == kVK_Escape && lockedDictationActive {
            lockedDictationActive = false
            DispatchQueue.main.async { [weak self] in
                self?.onDebugLog?("Esc -> cancel locked dictation")
                self?.onDictationCancel?()
            }
            return true
        }
        processOtherKeyDownWhileHolding()
        return false
    }

    func processOtherKeyDownWhileHolding() {
        if leftOptionIsDown {
            leftOptionDirty = true
            lastLeftTapReleaseTime = 0
        }
        if rightOptionIsDown {
            rightOptionDirty = true
            holdTimer?.cancel()
            holdTimer = nil
            if dictationHoldTriggered {
                dictationHoldTriggered = false
                DispatchQueue.main.async { [weak self] in
                    self?.onDictationAbortDirty?()
                }
            }
        }
    }
}
