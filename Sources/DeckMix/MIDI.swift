import CoreMIDI
import Foundation

/// Finds the DDJ-400 among the MIDI ports, reads its messages and sends LED updates back.
final class MIDIManager {
    private var client = MIDIClientRef()
    private var inPort = MIDIPortRef()
    private var outPort = MIDIPortRef()
    private var source: MIDIEndpointRef = 0
    private(set) var destination: MIDIEndpointRef = 0
    private(set) var deviceName: String?
    private var runningStatus: UInt8 = 0

    /// Called on the CoreMIDI thread.
    var onMessage: ((UInt8, UInt8, UInt8) -> Void)?
    /// Called on the main thread when the controller appears or goes away.
    var onConnectionChange: ((String?) -> Void)?

    static let match = ["DDJ-400", "DDJ400", "DDJ"]

    init() {
        MIDIClientCreateWithBlock("DeckMix" as CFString, &client) { [weak self] note in
            if note.pointee.messageID == .msgSetupChanged {
                DispatchQueue.main.async { self?.connect() }
            }
        }
        MIDIInputPortCreateWithBlock(client, "DeckMix In" as CFString, &inPort) { [weak self] list, _ in
            self?.receive(list)
        }
        MIDIOutputPortCreate(client, "DeckMix Out" as CFString, &outPort)
    }

    static func name(_ obj: MIDIObjectRef) -> String {
        var s: Unmanaged<CFString>?
        if MIDIObjectGetStringProperty(obj, kMIDIPropertyDisplayName, &s) == noErr, let s {
            return s.takeRetainedValue() as String
        }
        return ""
    }

    static func allSources() -> [String] {
        (0..<MIDIGetNumberOfSources()).map { name(MIDIGetSource($0)) }
    }

    func connect() {
        if source != 0 { MIDIPortDisconnectSource(inPort, source); source = 0 }
        destination = 0
        var found: String?
        for i in 0..<MIDIGetNumberOfSources() {
            let s = MIDIGetSource(i)
            let n = MIDIManager.name(s)
            if MIDIManager.match.contains(where: { n.localizedCaseInsensitiveContains($0) }) {
                MIDIPortConnectSource(inPort, s, nil)
                source = s; found = n
                break
            }
        }
        for i in 0..<MIDIGetNumberOfDestinations() {
            let d = MIDIGetDestination(i)
            let n = MIDIManager.name(d)
            if MIDIManager.match.contains(where: { n.localizedCaseInsensitiveContains($0) }) { destination = d; break }
        }
        if found != deviceName {
            deviceName = found
            onConnectionChange?(found)
        }
        if found != nil {
            // Ask the DDJ to send the current position of every knob and fader,
            // so the app matches the hardware without touching each control.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.requestControlPositions() }
        }
    }

    private func receive(_ list: UnsafePointer<MIDIPacketList>) {
        for packet in list.unsafeSequence() {
            let len = Int(packet.pointee.length)
            let dataOffset = MemoryLayout<MIDIPacket>.offset(of: \MIDIPacket.data)!
            let bytes = UnsafeRawPointer(packet).advanced(by: dataOffset).assumingMemoryBound(to: UInt8.self)
            var i = 0
            while i < len {
                var status = bytes[i]
                if status >= 0xF0 {          // sysex / realtime: skip
                    if status == 0xF0 { while i < len && bytes[i] != 0xF7 { i += 1 } }
                    i += 1; continue
                }
                if status & 0x80 != 0 { runningStatus = status; i += 1 } else { status = runningStatus }
                let type = status & 0xF0
                let size = (type == 0xC0 || type == 0xD0) ? 1 : 2
                guard i + size <= len else { break }
                let d1 = bytes[i], d2 = size == 2 ? bytes[i + 1] : 0
                i += size
                onMessage?(status, d1, d2)
            }
        }
    }

    static let positionQuery: [UInt8] = [0xF0, 0x00, 0x40, 0x05, 0x00, 0x00, 0x02, 0x06, 0x00, 0x03, 0x01, 0xF7]

    func requestControlPositions() { sendRaw(MIDIManager.positionQuery) }

    func sendRaw(_ bytes: [UInt8]) {
        guard destination != 0 else { return }
        var list = MIDIPacketList()
        withUnsafeMutablePointer(to: &list) { lp in
            let pkt = MIDIPacketListInit(lp)
            _ = MIDIPacketListAdd(lp, MemoryLayout<MIDIPacketList>.size, pkt, 0, bytes.count, bytes)
            MIDISend(outPort, destination, lp)
        }
    }

    func send(_ status: UInt8, _ d1: UInt8, _ d2: UInt8) {
        guard destination != 0 else { return }
        var list = MIDIPacketList()
        let bytes: [UInt8] = [status, d1, d2]
        withUnsafeMutablePointer(to: &list) { lp in
            let pkt = MIDIPacketListInit(lp)
            _ = MIDIPacketListAdd(lp, MemoryLayout<MIDIPacketList>.size, pkt, 0, 3, bytes)
            MIDISend(outPort, destination, lp)
        }
    }
}

/// Pioneer DDJ-400 messages (deck 1 on MIDI channel 1, deck 2 on channel 2,
/// mixer/browser on channel 7, pads on channels 8-11).
///
/// EQ re-mapping for the 4-band Xone-style EQ:
///   FILTER knob → LOW,  LOW knob → LO MID,  MID knob → HI MID,  HIGH knob → HIGH
enum DDJ400 {
    // deck channel (0xB0/0xB1) CCs, 14-bit (MSB, LSB = +0x20)
    static let tempo: UInt8 = 0x00
    static let trim: UInt8 = 0x04
    static let knobHigh: UInt8 = 0x07
    static let knobMid: UInt8 = 0x0B
    static let knobLow: UInt8 = 0x0F
    static let channelFader: UInt8 = 0x13
    // deck channel jog (relative, 64 = still)
    static let jogRing: UInt8 = 0x21
    static let jogPlatterVinyl: UInt8 = 0x22
    /// Sent to the DDJ (note on the deck channel): vinyl mode on, so touching the platter top scratches
    /// (0x22 + touch) instead of bending the pitch. rekordbox sends it too.
    static let vinylMode: UInt8 = 0x17
    static let jogPlatter: UInt8 = 0x23
    static let jogShift: UInt8 = 0x29
    static let vuMeter: UInt8 = 0x02          // LED out
    // channel 7 (0xB6) CCs
    static let filterCh1: UInt8 = 0x17
    static let filterCh2: UInt8 = 0x18
    static let crossfader: UInt8 = 0x1F
    static let headphoneMix: UInt8 = 0x0C
    static let headphoneLevel: UInt8 = 0x0D
    static let browse: UInt8 = 0x40
    // deck notes
    static let play: UInt8 = 0x0B
    static let cue: UInt8 = 0x0C
    static let loopIn: UInt8 = 0x10
    static let loopOut: UInt8 = 0x11
    static let jogTouch: UInt8 = 0x36
    static let jogTouchShift: UInt8 = 0x67
    static let quickJumpFwd: UInt8 = 0x3D
    static let quickJumpBack: UInt8 = 0x3E
    static let shift: UInt8 = 0x3F
    static let shiftCue: UInt8 = 0x48
    static let reloopExit: UInt8 = 0x4D
    static let reloopStop: UInt8 = 0x50
    static let callLeft: UInt8 = 0x51
    static let callRight: UInt8 = 0x53
    static let headphoneCue: UInt8 = 0x54
    static let sync: UInt8 = 0x58
    static let shiftSync: UInt8 = 0x60
    // PAD MODE buttons (deck channel notes)
    static let modeHotCue: UInt8 = 0x1B
    static let modeBeatLoop: UInt8 = 0x6D
    static let modeBeatJump: UInt8 = 0x20
    static let modeSampler: UInt8 = 0x22      // SAMPLER (pads then send 0x30-0x37; SHIFT + pad = stop)
    static let syncLong: UInt8 = 0x5C   // BEAT SYNC held: set as tempo master
    static let quantize: UInt8 = 0x68
    // channel 7 notes
    static let browsePress: UInt8 = 0x41
    static let browseShift: UInt8 = 0x42
    static let loadDeck1: UInt8 = 0x46
    static let loadDeck2: UInt8 = 0x47
    // BEAT FX section (channel 5: 0xB4 / 0x94)
    static let beatFxLevel: UInt8 = 0x02          // LEVEL/DEPTH, 14-bit
    static let beatFxCh1: UInt8 = 0x10, beatFxCh2: UInt8 = 0x11, beatFxMaster: UInt8 = 0x14   // CH SELECT switch
    static let beatFxOn: UInt8 = 0x47, beatFxShiftOn: UInt8 = 0x43   // ON/OFF (also its light)
    static let beatLeft: UInt8 = 0x4A, beatRight: UInt8 = 0x4B
    // pad channels
    static let padsDeck1: UInt8 = 7, padsDeck1Shift: UInt8 = 8
    static let padsDeck2: UInt8 = 9, padsDeck2Shift: UInt8 = 10
}
