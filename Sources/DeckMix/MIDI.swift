import CoreMIDI
import Foundation

/// Finds the DDJs (one or two) among the MIDI ports, reads their messages and sends LED updates back.
final class MIDIManager {
    private var client = MIDIClientRef()
    private var inPort = MIDIPortRef()
    private var outPort = MIDIPortRef()
    /// Up to two controllers. Slot 0 plays decks 1 / 2, slot 1 decks 3 / 4. A controller keeps its slot
    /// while it is plugged in, so plugging in the other one never moves its decks.
    private let sources = UnsafeMutablePointer<MIDIEndpointRef>.allocate(capacity: 2)   // read on the MIDI thread
    private var destinations: [MIDIEndpointRef] = [0, 0]
    private(set) var names: [String?] = [nil, nil]
    private var runningStatus: [UInt8] = [0, 0]

    /// Controller slot and message. Called on the CoreMIDI thread.
    var onMessage: ((Int, UInt8, UInt8, UInt8) -> Void)?
    /// Called on the main thread when a controller appears or goes away.
    var onConnectionChange: (() -> Void)?
    /// Called on the main thread just before a controller is asked for its knob and fader positions.
    var onPositionQuery: ((Int) -> Void)?

    static let match = ["DDJ-400", "DDJ400", "DDJ"]

    init() {
        sources.initialize(repeating: 0, count: 2)
        MIDIClientCreateWithBlock("DeckMix" as CFString, &client) { [weak self] note in
            if note.pointee.messageID == .msgSetupChanged {
                DispatchQueue.main.async { self?.connect() }
            }
        }
        MIDIInputPortCreateWithBlock(client, "DeckMix In" as CFString, &inPort) { [weak self] list, ref in
            guard let self, let ref else { return }
            let src = MIDIEndpointRef(UInt(bitPattern: ref))
            guard let unit = (0..<2).first(where: { self.sources[$0] == src }) else { return }
            self.receive(list, from: unit)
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

    private static func id(_ obj: MIDIObjectRef) -> Int32 {
        var v: Int32 = 0
        MIDIObjectGetIntegerProperty(obj, kMIDIPropertyUniqueID, &v)
        return v
    }

    /// The output that belongs to an input: the same device's, or (without one) the first DDJ output.
    private static func destination(for source: MIDIEndpointRef) -> MIDIEndpointRef {
        var entity = MIDIEntityRef()
        if MIDIEndpointGetEntity(source, &entity) == noErr, MIDIEntityGetNumberOfDestinations(entity) > 0 {
            return MIDIEntityGetDestination(entity, 0)
        }
        return (0..<MIDIGetNumberOfDestinations()).map { MIDIGetDestination($0) }.first { isDDJ($0) } ?? 0
    }

    private static func isDDJ(_ obj: MIDIObjectRef) -> Bool {
        let n = name(obj)
        return match.contains { n.localizedCaseInsensitiveContains($0) }
    }

    /// Takes in controllers that were plugged in and lets go of those that were unplugged; the others are left alone.
    func connect() {
        let present = (0..<MIDIGetNumberOfSources()).map { MIDIGetSource($0) }.filter { MIDIManager.isDDJ($0) }
        var changed = false
        for u in 0..<2 where sources[u] != 0 && !present.contains(sources[u]) {
            MIDIPortDisconnectSource(inPort, sources[u])
            sources[u] = 0; destinations[u] = 0; names[u] = nil
            changed = true
        }
        var new = present.filter { $0 != sources[0] && $0 != sources[1] }
        if new.count > 1, let first = UserDefaults.standard.object(forKey: "firstController") as? Int,
           let i = new.firstIndex(where: { Int(MIDIManager.id($0)) == first }) {
            new.insert(new.remove(at: i), at: 0)
        }
        var added: [Int] = []
        for s in new {
            guard let u = (0..<2).first(where: { sources[$0] == 0 }) else { break }
            sources[u] = s
            destinations[u] = MIDIManager.destination(for: s)
            names[u] = MIDIManager.name(s)
            runningStatus[u] = 0
            MIDIPortConnectSource(inPort, s, UnsafeMutableRawPointer(bitPattern: UInt(s)))
            added.append(u)
            changed = true
        }
        if changed { onConnectionChange?() }
        // Ask a new DDJ to send the current position of every knob and fader,
        // so the app matches the hardware without touching each control.
        for u in added {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.requestControlPositions(u) }
        }
    }

    /// CoreMIDI's lasting number for the controller in each slot (0 = none).
    var ids: [Int] { (0..<2).map { sources[$0] == 0 ? 0 : Int(MIDIManager.id(sources[$0])) } }

    /// Exchanges the two controllers' decks, and remembers which one comes first.
    func swap() {
        (sources[0], sources[1]) = (sources[1], sources[0])
        destinations.swapAt(0, 1); names.swapAt(0, 1); runningStatus.swapAt(0, 1)
        if sources[0] != 0 { UserDefaults.standard.set(Int(MIDIManager.id(sources[0])), forKey: "firstController") }
        onConnectionChange?()
        for u in 0..<2 { requestControlPositions(u) }
    }

    private func receive(_ list: UnsafePointer<MIDIPacketList>, from unit: Int) {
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
                if status & 0x80 != 0 { runningStatus[unit] = status; i += 1 } else { status = runningStatus[unit] }
                let type = status & 0xF0
                let size = (type == 0xC0 || type == 0xD0) ? 1 : 2
                guard i + size <= len else { break }
                let d1 = bytes[i], d2 = size == 2 ? bytes[i + 1] : 0
                i += size
                onMessage?(unit, status, d1, d2)
            }
        }
    }

    /// "Report all your positions". Bytes 7 and 8 name the model; a controller ignores another model's request.
    static func positionQuery(_ name: String) -> [UInt8] {
        let model: [UInt8] = name.localizedCaseInsensitiveContains("FLX4") ? [0x04, 0x05] : [0x02, 0x06]
        return [0xF0, 0x00, 0x40, 0x05, 0x00, 0x00] + model + [0x00, 0x03, 0x01, 0xF7]
    }

    func requestControlPositions(_ unit: Int) {
        guard destinations[unit] != 0 else { return }
        onPositionQuery?(unit)
        send(unit, MIDIManager.positionQuery(names[unit] ?? ""))
    }

    func send(_ unit: Int, _ bytes: [UInt8]) {
        guard destinations[unit] != 0 else { return }
        var list = MIDIPacketList()
        withUnsafeMutablePointer(to: &list) { lp in
            let pkt = MIDIPacketListInit(lp)
            _ = MIDIPacketListAdd(lp, MemoryLayout<MIDIPacketList>.size, pkt, 0, bytes.count, bytes)
            MIDISend(outPort, destinations[unit], lp)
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

/// Where the DDJ-FLX4 differs from the DDJ-400; everything else sends the same messages.
/// Its 0x4D key is 4 BEAT/EXIT instead of RELOOP/EXIT, and its second pad mode key PAD FX1 instead of BEAT LOOP.
enum FLX4 {
    static let shiftPlay: UInt8 = 0x0E
    static let padFX1: UInt8 = 0x1E
    static let shiftTempo: UInt8 = 0x05        // CC, 14-bit
    static let shiftBrowse: UInt8 = 0x64       // CC on channel 7, relative
    static let micLevel: UInt8 = 0x05          // CC on channel 7, 14-bit (heard from the knob; not in rekordbox's map)
    static let fxSelect: UInt8 = 0x63, fxSelectBack: UInt8 = 0x64
}
