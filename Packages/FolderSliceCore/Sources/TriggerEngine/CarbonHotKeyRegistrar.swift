import Carbon
import Foundation
import os

/// 基于 Carbon RegisterEventHotKey 的零 TCC 权限全局快捷键注册器（支持主面板与 Quick Jump 双槽位）。
@MainActor
public final class CarbonHotKeyRegistrar {
    public enum Slot: UInt32, Sendable, CaseIterable {
        case mainPanel = 1
        case quickJump = 2
    }

    private static let hotKeySignature: OSType = 0x4653_4C43 // 'FSLC'

    private final class HandlerBox {
        var pressedHandlers: [UInt32: @MainActor () -> Void] = [:]
        var releasedHandlers: [UInt32: @MainActor () -> Void] = [:]
    }

    private let logger = Logger(subsystem: "com.folderslice.app", category: "CarbonHotKey")
    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private var handlerBoxPtr: UnsafeMutableRawPointer?

    public var isRegistered: Bool {
        hotKeyRefs[Slot.mainPanel.rawValue] != nil
    }

    public var isQuickJumpRegistered: Bool {
        hotKeyRefs[Slot.quickJump.rawValue] != nil
    }

    public init() {}

    public func register(
        keyCode: UInt32,
        modifiers: UInt32,
        onPressed: @escaping @MainActor () -> Void,
        onReleased: (@MainActor () -> Void)? = nil
    ) -> Result<Void, TriggerEngineError> {
        register(
            slot: .mainPanel,
            keyCode: keyCode,
            modifiers: modifiers,
            onPressed: onPressed,
            onReleased: onReleased
        )
    }

    public func register(
        slot: Slot,
        keyCode: UInt32,
        modifiers: UInt32,
        onPressed: @escaping @MainActor () -> Void,
        onReleased: (@MainActor () -> Void)? = nil
    ) -> Result<Void, TriggerEngineError> {
        unregister(slot: slot)

        if let installErr = ensureEventHandlerInstalled() {
            return .failure(.hotKeyRegistrationFailed(installErr))
        }

        guard let ptr = handlerBoxPtr else {
            return .failure(.hotKeyRegistrationFailed(OSStatus(paramErr)))
        }
        let box = Unmanaged<HandlerBox>.fromOpaque(ptr).takeUnretainedValue()

        let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: slot.rawValue)
        var registeredRef: EventHotKeyRef?
        let registerStatus = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &registeredRef
        )

        guard registerStatus == noErr, let registeredRef else {
            logger.error("RegisterEventHotKey(slot=\(slot.rawValue, privacy: .public)) failed with OSStatus=\(registerStatus, privacy: .public)")
            tearDownHandlerIfNoSlotsRemain()
            return .failure(.hotKeyRegistrationFailed(registerStatus))
        }

        box.pressedHandlers[slot.rawValue] = onPressed
        if let onReleased {
            box.releasedHandlers[slot.rawValue] = onReleased
        } else {
            box.releasedHandlers.removeValue(forKey: slot.rawValue)
        }
        hotKeyRefs[slot.rawValue] = registeredRef
        return .success(())
    }

    public func unregister(slot: Slot) {
        if let ref = hotKeyRefs.removeValue(forKey: slot.rawValue) {
            UnregisterEventHotKey(ref)
        }
        if let ptr = handlerBoxPtr {
            let box = Unmanaged<HandlerBox>.fromOpaque(ptr).takeUnretainedValue()
            box.pressedHandlers.removeValue(forKey: slot.rawValue)
            box.releasedHandlers.removeValue(forKey: slot.rawValue)
        }
        tearDownHandlerIfNoSlotsRemain()
    }

    public func unregister() {
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let ptr = handlerBoxPtr {
            let box = Unmanaged<HandlerBox>.fromOpaque(ptr).takeUnretainedValue()
            box.pressedHandlers.removeAll()
            box.releasedHandlers.removeAll()
        }
        tearDownHandlerIfNoSlotsRemain()
    }

    private func ensureEventHandlerInstalled() -> OSStatus? {
        if eventHandlerRef != nil && handlerBoxPtr != nil {
            return nil
        }

        let box = HandlerBox()
        let retainedPtr = Unmanaged.passRetained(box).toOpaque()

        var eventTypes: [EventTypeSpec] = [
            EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyPressed)
            ),
            EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyReleased)
            ),
        ]

        let callback: EventHandlerUPP = { _, eventRef, userData in
            guard let eventRef, let userData else {
                return OSStatus(eventNotHandledErr)
            }
            var incomingID = EventHotKeyID()
            let err = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &incomingID
            )
            guard err == noErr,
                  incomingID.signature == CarbonHotKeyRegistrar.hotKeySignature
            else {
                return OSStatus(eventNotHandledErr)
            }

            let slotID = incomingID.id
            let eventKind = GetEventKind(eventRef)
            let isReleased = (eventKind == UInt32(kEventHotKeyReleased))
            let handlerBox = Unmanaged<HandlerBox>.fromOpaque(userData).takeUnretainedValue()
            Task { @MainActor in
                if isReleased {
                    handlerBox.releasedHandlers[slotID]?()
                } else {
                    handlerBox.pressedHandlers[slotID]?()
                }
            }
            return noErr
        }

        var installedHandler: EventHandlerRef?
        let installStatus = eventTypes.withUnsafeMutableBufferPointer { buffer in
            InstallEventHandler(
                GetApplicationEventTarget(),
                callback,
                buffer.count,
                buffer.baseAddress,
                retainedPtr,
                &installedHandler
            )
        }

        guard installStatus == noErr, let installedHandler else {
            Unmanaged<HandlerBox>.fromOpaque(retainedPtr).release()
            logger.error("InstallEventHandler failed with OSStatus=\(installStatus, privacy: .public)")
            return installStatus
        }

        self.handlerBoxPtr = retainedPtr
        self.eventHandlerRef = installedHandler
        return nil
    }

    private func tearDownHandlerIfNoSlotsRemain() {
        guard hotKeyRefs.isEmpty else { return }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        if let handlerBoxPtr {
            Unmanaged<HandlerBox>.fromOpaque(handlerBoxPtr).release()
            self.handlerBoxPtr = nil
        }
    }
}
