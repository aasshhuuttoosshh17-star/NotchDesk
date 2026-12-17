import CoreAudio
import Foundation

/// Output volume for Quick Settings.
/// The default output device's volume IS directly controllable:
/// CoreAudio exposes it as a scalar 0...1, no permission or
/// accessibility grant needed. The old panel only offered a
/// Shortcut into System Settings and claimed macOS would not
/// allow direct control — that was wrong for volume, so the
/// slider below is a real control.
/// How it works: the default output device is read first, then
/// the volume scalar on the master element (element 0). Some
/// devices (notably some USB headsets) expose no master volume —
/// only per-channel volumes — so when element 0 has no volume
/// property the service falls back to channel 1 for reading and
/// sets channels 1 and 2 for writing, rolling the first back
/// if the second fails. Mute follows the same rule:
/// Both channels on a per-channel device.
/// Honest limits, recorded here rather than hidden:
/// - There is no device-change listener: if the user switches
/// output device in System Settings, the slider still shows
/// the old device until the panel reappears (refresh on
/// appear) or a set re-reads the device. A set always reads
/// the current default device first, so it never adjusts a
/// stale device.
/// - A set that fails leaves `lastError` set and the published
/// volume/mute re-read from the device (or rolled back) — the
/// slider never shows a value the device does not have.
/// - A failed mute read in refresh keeps the previous mute
/// state instead of confidently reporting "unmuted".
/// - This is output volume only. Input gain (microphone level)
/// Has no equivalent user-facing API, so the microphone row
/// stays a deep link into Sound → Input.
/// @unchecked Sendable: state is written on the main
/// queue; background callbacks hop there before
/// touching state (the discipline every service follows).
final class VolumeService: ObservableObject, @unchecked Sendable {
    /// Current output volume, 0...1. 0 when unavailable.
    @Published private(set) var volume: Float = 0
    /// Whether the default output device is muted.
    @Published private(set) var isMuted: Bool = false
    /// True once a default output device with a volume property
    /// has been read. False means "no usable output device" —
    /// the panel shows the slider disabled, not a fake 0%.
    @Published private(set) var isAvailable: Bool = false
    /// The last CoreAudio failure, in plain words. Nil on success.
    @Published private(set) var lastError: String?

    /// Re-reads the default output device's volume and mute
    /// state. Called when the panel appears and before every
    /// set, so a device switch is picked up at the next touch.
    func refresh() {
        guard let device = Self.defaultOutputDevice() else {
            isAvailable = false
            lastError = "No output device found — check Sound settings."
            return
        }
        let element = Self.volumeElement(for: device)
        guard let value = Self.scalarVolume(device: device, element: element) else {
            isAvailable = false
            lastError = "This output device doesn't expose a volume control."
            return
        }
        volume = value
        // A failed mute read must not confidently report
        // "unmuted" — keep the previous state instead.
        if let muted = Self.isMuted(device: device, element: element) { isMuted = muted }
        isAvailable = true
        lastError = nil
    }

    /// Sets the output volume to `newValue` (clamped 0...1).
    /// Re-reads the default device first, so a device switch
    /// since the last refresh cannot adjust the wrong device.
    /// On failure the published volume is left as it was — or,
    /// on a per-channel device, rolled back and re-read, so the
    /// slider never shows a value the device does not have.
    func setVolume(_ newValue: Float) {
        let clamped = min(1, max(0, newValue))
        guard let device = Self.defaultOutputDevice() else {
            lastError = "No output device found — check Sound settings."
            return
        }
        let element = Self.volumeElement(for: device)
        if element == kAudioObjectPropertyElementMain {
            guard Self.setScalarVolume(device: device, element: element, value: clamped) else {
                lastError = "Couldn't set the volume on this output device."
                return
            }
        } else {
            // No master volume: set both stereo channels so the
            // left and right levels cannot drift apart.
            // The old code set channel 1, then channel 2
            // with `&&` — if channel 2 failed, channel 1 was left
            // at the new value while the published volume stayed
            // old (stale vs. reality, and the channels unbalanced).
            // Now both channels must expose the property before
            // either is touched, and a failure on the second
            // channel rolls the first back to its previous level;
            // the published volume is the re-read actual level,
            // never the requested one.
            guard Self.hasVolumeProperty(device: device, element: 1),
                  Self.hasVolumeProperty(device: device, element: 2),
                  let previous = Self.scalarVolume(device: device, element: 1) else {
                lastError = "Couldn't set the volume on this output device."
                return
            }
            let ch1OK = Self.setScalarVolume(device: device, element: 1, value: clamped)
            let ch2OK = ch1OK && Self.setScalarVolume(device: device, element: 2, value: clamped)
            guard ch1OK && ch2OK else {
                if ch1OK { _ = Self.setScalarVolume(device: device, element: 1, value: previous) }
                lastError = "Couldn't set the volume on this output device."
                volume = Self.scalarVolume(device: device, element: 1) ?? volume
                return
            }
        }
        // Publish the actual level, read back — a driver may
        // clamp the value it accepts, so the slider shows what
        // the device really has, not what was asked for.
        volume = Self.scalarVolume(device: device, element: element) ?? clamped
        lastError = nil
    }

    /// Mutes or unmutes the default output device.
    func setMuted(_ muted: Bool) {
        guard let device = Self.defaultOutputDevice() else {
            lastError = "No output device found — check Sound settings."
            return
        }
        let element = Self.volumeElement(for: device)
        if element == kAudioObjectPropertyElementMain {
            guard Self.setMuted(device: device, element: element, muted: muted) else {
                lastError = "Couldn't \(muted ? "mute" : "unmute") this output device."
                return
            }
        } else {
            // No master volume — the old code muted only
            // channel 1 (the `volumeElement` fallback), so on a
            // USB headset with no master volume the right channel
            // kept playing while the UI said muted. Mute both
            // channels; a failure on one rolls the other back,
            // so mute is never half-applied. Channel 2 is not
            // attempted when channel 1 already failed (same rule
            // as setVolume).
            let ch1OK = Self.setMuted(device: device, element: 1, muted: muted)
            let ch2OK = ch1OK && Self.setMuted(device: device, element: 2, muted: muted)
            guard ch1OK && ch2OK else {
                // No channel-2 rollback here — it can never be
                // needed. ch2OK is false only when channel 1 failed
                // (channel 2 never attempted) or channel 2's own set
                // failed (channel 2 never changed), so channel 2 is
                // never left set on this path. Only channel 1 can be
                // left set, and only it is rolled back.
                if ch1OK { _ = Self.setMuted(device: device, element: 1, muted: !muted) }
                lastError = "Couldn't \(muted ? "mute" : "unmute") this output device."
                isMuted = Self.isMuted(device: device, element: 1) ?? isMuted
                return
            }
        }
        // Publish the actual mute state, read back from the
        // device, rather than trusting the request.
        if let actual = Self.isMuted(device: device, element: element) { isMuted = actual }
        lastError = nil
    }

    // MARK: - CoreAudio plumbing

    /// the system's default output device, or nil when CoreAudio
    /// cannot report one.
    private static func defaultOutputDevice() -> AudioDeviceID? {
        var device = AudioDeviceID(0)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        guard status == noErr, device != 0 else { return nil }
        return device
    }

    /// The element to read/write volume on: the master element
    /// when the device has one, otherwise channel 1.
    private static func volumeElement(for device: AudioDeviceID) -> AudioObjectPropertyElement {
        hasVolumeProperty(device: device, element: kAudioObjectPropertyElementMain)
            ? kAudioObjectPropertyElementMain : 1
    }

    /// Whether the device exposes a volume scalar on an element.
    private static func hasVolumeProperty(device: AudioDeviceID,
                                          element: AudioObjectPropertyElement) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element)
        return AudioObjectHasProperty(device, &address)
    }

    /// Sets the mute flag on one element. True when CoreAudio
    /// accepted the write.
    private static func setMuted(device: AudioDeviceID,
                                 element: AudioObjectPropertyElement,
                                 muted: Bool) -> Bool {
        var value: UInt32 = muted ? 1 : 0
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element)
        let status = AudioObjectSetPropertyData(
            device, &address, 0, nil,
            UInt32(MemoryLayout<UInt32>.size), &value)
        return status == noErr
    }

    private static func scalarVolume(device: AudioDeviceID,
                                     element: AudioObjectPropertyElement) -> Float? {
        var value: Float32 = 0
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element)
        var size = UInt32(MemoryLayout<Float32>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value)
        guard status == noErr else { return nil }
        return value
    }

    private static func setScalarVolume(device: AudioDeviceID,
                                        element: AudioObjectPropertyElement,
                                        value: Float) -> Bool {
        var scalar = Float32(min(1, max(0, value)))
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element)
        let status = AudioObjectSetPropertyData(
            device, &address, 0, nil,
            UInt32(MemoryLayout<Float32>.size), &scalar)
        return status == noErr
    }

    private static func isMuted(device: AudioDeviceID,
                                element: AudioObjectPropertyElement) -> Bool? {
        var value: UInt32 = 0
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element)
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value)
        guard status == noErr else { return nil }
        return value != 0
    }
}
