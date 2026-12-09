import Foundation
import AppCore

public struct CallContext: Sendable {
    public var server: ServerPolicy
    public var settings: UserSettings
    public var network: NetworkType
    /// False for message-request senders and unknown contacts, so relay privacy treats them as strangers.
    public var isContact: Bool
    /// Early video: strictly a saved contact and not blocked. Unlike `isContact` there is no lenient default for an
    /// unknown contact; false means no preview in either direction.
    public var isSavedContact: Bool
    /// Early video: this device can show the caller's video right now (iPhone: app open and unlocked; Mac: the
    /// incoming card is visible). Pushed with `.contextChanged` whenever it changes.
    public var canShowPreview: Bool
    /// This device's own ID: a `previewAnswer` or caller candidate addressed to another device is dropped.
    public var deviceID: String
    public init(server: ServerPolicy, settings: UserSettings, network: NetworkType, isContact: Bool,
                isSavedContact: Bool = false, canShowPreview: Bool = false, deviceID: String = "") {
        self.server = server; self.settings = settings; self.network = network; self.isContact = isContact
        self.isSavedContact = isSavedContact; self.canShowPreview = canShowPreview; self.deviceID = deviceID
    }
}

public enum CallInput: Sendable {
    case start(contact: Contact, video: Bool, callID: String)
    case incoming(callID: String, contact: Contact, fromDeviceID: String, ring: CallSignalPayload)
    case answer(video: Bool), decline, hangup
    case setPreference(ModePreference), setVideo(Bool), setMuted(Bool), setSpeaker(Bool)
    case server(CallServerEvent)                 // events with payloads only after `remote`
    /// An opened payload from the expected contact. `fromDeviceID` is the server-reported sender device.
    /// `senderDeviceID` is the device part of the sender's MLS credential identity (`<accountID>/<deviceID>`);
    /// a payload whose credential device differs from `fromDeviceID` is dropped (docs/protocol/calls.md, check 2).
    /// Nil only when the sealer cannot tell; the machine then trusts `fromDeviceID`.
    case remote(CallSignalPayload, fromDeviceID: String, senderDeviceID: String? = nil)
    /// A payload from `fromDeviceID` that failed to open. Only the answering device can end the call this way.
    case remoteRejected(CallSealError, fromDeviceID: String)
    case media(MediaEvent)
    /// Caller, early video: an event from one callee device's preview connection.
    case previewMedia(device: String, MediaEvent)
    /// Caller, early video: the engine's answer to a `.previewAccept`.
    case previewLocalAnswer(device: String, String)
    /// Caller, early video: that device's preview connection could not be made. The device then takes the normal path.
    case previewFailed(device: String)
    case localOffer(String)
    case localAnswer(String)
    case stats(MediaStats)
    case pathChanged
    /// Media, ICE or sealing failed on this device. Ends as failed; a ringing callee does not touch the server.
    case localFailure
    case tick
    case contextChanged(CallContext)
    /// The engine reports whether the server gave a relay for this call (and the call is not already relay-only).
    case relayAvailable(Bool)
}
