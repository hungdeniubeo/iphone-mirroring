import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// The pinned server transports [BE32 length including type][type][payload].
// Buffer only incomplete records, compact once per input chunk, never append
// decoded pixels to this path. Foundation-only so it is testable on Linux.
enum WireError: Error { case invalidLength, malformedConfig }
struct StreamRecord { let type: UInt8; let data: Data }
struct RecordParser {
    private var buffer = Data()
    private var cursor = 0
    private var storageHighWater = 0
    mutating func reset() { buffer = Data(); cursor = 0; storageHighWater = 0 }
    // Release only unused storage. A partial record must survive maintenance.
    // High-water size is not an RSS or reclaimed-memory measurement.
    mutating func trimIdleStorage() -> Bool {
        guard buffer.isEmpty, cursor == 0, storageHighWater >= 512 * 1024 else{return false}
        reset();return true
    }
    private static func parse(_ data: Data, from offset: Int) throws -> ([StreamRecord], Int) {
        var records: [StreamRecord] = [], end = offset
        while data.count - end >= 4 {
            let i = data.startIndex + end
            let n = (Int(data[i]) << 24) | (Int(data[i+1]) << 16) | (Int(data[i+2]) << 8) | Int(data[i+3])
            guard n >= 1 && n <= 32 * 1024 * 1024 else { throw WireError.invalidLength }
            guard data.count - end >= 4 + n else { break }
            records.append(StreamRecord(type: data[i+4], data: data.subdata(in: i+5 ..< i+4+n)))
            end += n+4
        }
        return (records,end)
    }
    mutating func append(_ data: Data) throws -> [StreamRecord] {
        // Parse directly from a fresh URLSession chunk. Only an incomplete
        // tail needs persistent storage; complete AUs never enter that buffer.
        // Payloads remain independent Data values with their original indices.
        if buffer.isEmpty && cursor == 0 {
            let (records,end) = try Self.parse(data,from:0)
            if end < data.count {
                if end == 0 {buffer.append(data)}
                else {buffer.append(data.suffix(data.count-end))}
                storageHighWater=max(storageHighWater,buffer.count)
            }
            return records
        }
        buffer.append(data);storageHighWater=max(storageHighWater,buffer.count)
        let (records,end) = try Self.parse(buffer,from:cursor)
        cursor=end
        if cursor == buffer.count { buffer.removeAll(keepingCapacity: true); cursor = 0 }
        else if cursor >= 65536 { buffer.removeFirst(cursor); cursor = 0 }
        return records
    }
}
struct DisplayInfo: Decodable { let width: Int; let height: Int; let rotation: Int? }
struct DecoderConfig: Decodable { let codec: String; let description: String; let display: DisplayInfo? }
struct HEVCConfig {
    let sets: [Data]
    init(_ data: Data) throws {
        let b = [UInt8](data)
        guard b.count >= 23, b[0] == 1, b[21]&3 == 3 else { throw WireError.malformedConfig }
        var p = 23, vps: [Data] = [], sps: [Data] = [], pps: [Data] = []
        func u16(_ i: Int) -> Int { Int(b[i]) << 8 | Int(b[i+1]) }
        for _ in 0..<Int(b[22]) {
            guard p+3 <= b.count else { throw WireError.malformedConfig }
            let kind = b[p]&63, count = u16(p+1); p += 3
            for _ in 0..<count {
                guard p+2 <= b.count else { throw WireError.malformedConfig }
                let n = u16(p); p += 2
                guard n >= 2, p+n <= b.count else { throw WireError.malformedConfig }
                let nal = Data(b[p..<p+n]); p += n
                if kind == 32 { vps.append(nal) }; if kind == 33 { sps.append(nal) }; if kind == 34 { pps.append(nal) }
            }
        }
        guard !vps.isEmpty, !sps.isEmpty, !pps.isEmpty else { throw WireError.malformedConfig }
        sets = vps+sps+pps
    }
}
func normalizedRotation(_ degrees: Int) -> Int { let d = (degrees%360+360)%360; return [0,90,180,270].contains(d) ? d : 0 }
// Dock feedback is independent of input dispatch and can be tested without AppKit.
struct DockFeedback:Equatable {
    let fill:CGFloat,outline:CGFloat
    static func make(enabled:Bool,hovered:Bool,pressed:Bool,selected:Bool,primary:Bool)->DockFeedback {
        if !enabled {return DockFeedback(fill:primary ? 0.035:0,outline:primary ? 0.10:0)}
        if pressed {return DockFeedback(fill:0.23,outline:0.22)}
        if hovered {return DockFeedback(fill:selected ? 0.20:0.15,outline:0.15)}
        if selected {return DockFeedback(fill:0.095,outline:primary ? 0.23:0.10)}
        return DockFeedback(fill:0,outline:0)
    }
}
// Fit a compact portrait window while reserving enough width for every control.
// Rename only the known legacy bundle; never overwrite a sibling app or
// a dangling symlink. Keep the bundle identifier and app data unchanged.
struct UnimirrorNameMigration {
    static func target(for app:URL, fm:FileManager = .default)->URL? {
        let source=app.standardizedFileURL
        guard source.isFileURL,source.lastPathComponent=="iPhoneMirror Unified.app",
              !source.path.contains("/AppTranslocation/"),
              source.resolvingSymlinksInPath().path==source.path,
              fm.fileExists(atPath:source.path) else{return nil}
        let parent=source.deletingLastPathComponent()
        let target=parent.appendingPathComponent("Unimirror.app",isDirectory:true)
        guard fm.isWritableFile(atPath:parent.path),!fm.fileExists(atPath:target.path),
              (try? fm.destinationOfSymbolicLink(atPath:target.path))==nil else{return nil}
        return target
    }
}
struct MirrorWindowLayout {
    static let defaultSize=CGSize(width:350,height:700)
    static let minimumSize=CGSize(width:265,height:440)
    static let landscapeMinimumSize=CGSize(width:265,height:290)
    static let stageSidePadding:CGFloat=1
    static let dockSidePadding:CGFloat=8
    static let dockMinimumWidth:CGFloat=249
    static let dockMaximumWidth:CGFloat=420
    static let dockMinimumHeight:CGFloat=64
    static let dockPreferredHeight:CGFloat=70
    static let dockGlyphSize:CGFloat=22
    static let dockMaximumButtonSize:CGFloat=36
    static let quickRowHeight:CGFloat=26
    static let quickFullTitleWidth:CGFloat=100
    struct LowerChromeFrames {
        let buttons:[CGRect], quick:[CGRect], divider:CGRect
        var fullNotificationTitle:Bool {quick[0].width>=MirrorWindowLayout.quickFullTitleWidth}
    }
    static func dockPanelWidth(windowWidth:CGFloat)->CGFloat {
        min(dockMaximumWidth,max(dockMinimumWidth,windowWidth-2*dockSidePadding))
    }
    // The host spans the actual window. Clamp only the visible panel, not
    // the host or root; no maximum-width constraint escapes into Auto Layout.
    static func dockPanelFrame(in host:CGRect)->CGRect? {
        guard host.origin.x.isFinite,host.origin.y.isFinite,host.width.isFinite,host.height.isFinite,
              host.width>=minimumSize.width-0.5,host.height>=dockMinimumHeight-0.5 else{return nil}
        let width=min(max(0,host.width-2*dockSidePadding),dockPanelWidth(windowWidth:host.width))
        return CGRect(x:host.midX-width/2,y:host.minY,width:width,height:host.height)
    }
    // Eight equal cells preserve bilateral symmetry; Home has the same center
    // pitch as its neighbors, and is distinguished by its circular treatment.
    // All controls are laid out in assigned bounds, not intrinsic button widths.
    static func lowerChromeFrames(in bounds:CGRect)->LowerChromeFrames? {
        guard bounds.origin.x.isFinite,bounds.origin.y.isFinite,bounds.width.isFinite,bounds.height.isFinite,
              bounds.width>=dockMinimumWidth-0.5,bounds.height>=dockMinimumHeight-0.5 else{return nil}
        let padding:CGFloat=6,inner=bounds.width-2*padding
        let quickY=bounds.maxY-3-quickRowHeight,dividerY=quickY-2
        let bottomY=bounds.minY+2,bottomHeight=dividerY-bottomY-2
        let pitch=inner/8,edge=min(dockMaximumButtonSize,min(pitch-3,bottomHeight))
        let icons=(0..<8).map { i in
            CGRect(x:bounds.minX+padding+(CGFloat(i)+0.5)*pitch-edge/2,
                   y:bottomY+(bottomHeight-edge)/2,width:edge,height:edge)
        }
        let quickPitch=inner/3
        let quick=(0..<3).map { i in
            CGRect(x:bounds.minX+padding+CGFloat(i)*quickPitch+1.5,y:quickY,width:quickPitch-3,height:quickRowHeight)
        }
        return LowerChromeFrames(buttons:icons,quick:quick,divider:CGRect(x:bounds.minX+padding,y:dividerY,width:inner,height:1))
    }
    static let headerButtonSize:CGFloat=22
    static let headerGlyphSize:CGFloat=16
    static let headerSpacing:CGFloat=6
    static let headerSidePadding:CGFloat=6
    static let headerStatusGap:CGFloat=8
    static let headerStatusMinimum:CGFloat=26
    static let headerStatusPreferred:CGFloat=86
    static let headerStatusTextThreshold:CGFloat=70
    static let headerUpdateWidth:CGFloat=70
    static let headerActionsWidth:CGFloat=5*headerButtonSize+headerUpdateWidth+5*headerSpacing
    static let headerMinimumWidth:CGFloat=2*headerSidePadding+headerStatusMinimum+headerStatusGap+headerActionsWidth
    // Layout the header inside an already assigned rectangle. No preferred
    // status width or child intrinsic size may enlarge the outer window.
    static func headerFrames(in bounds:CGRect)->(status:CGRect,actions:[CGRect])? {
        let available=bounds.width-headerActionsWidth-headerStatusGap
        guard bounds.origin.x.isFinite,bounds.origin.y.isFinite,
              bounds.width.isFinite,bounds.height.isFinite,
              available>=headerStatusMinimum,bounds.height>=26 else{return nil}
        let statusWidth=available<headerStatusTextThreshold ? headerStatusMinimum:min(headerStatusPreferred,available)
        let status=CGRect(x:bounds.minX,y:bounds.midY-12,width:statusWidth,height:24)
        let start=bounds.maxX-headerActionsWidth
        let icons=(0..<5).map { index in
            CGRect(x:start+CGFloat(index)*(headerButtonSize+headerSpacing),y:bounds.midY-headerButtonSize/2,width:headerButtonSize,height:headerButtonSize)
        }
        let update=CGRect(x:bounds.maxX-headerUpdateWidth,y:bounds.midY-13,width:headerUpdateWidth,height:26)
        return (status,icons+[update])
    }
    static func preferredSize(visible:CGSize)->CGSize {
        let w=visible.width.isFinite && visible.width>0 ? visible.width-24:defaultSize.width
        let h=visible.height.isFinite && visible.height>0 ? visible.height-74:defaultSize.height
        let height=min(defaultSize.height,max(minimumSize.height,h))
        let portrait=PhoneStageLayout.defaultSize
        let preferredWidth=ceil(defaultSize.width-(defaultSize.height-height)*portrait.width/portrait.height)
        return CGSize(width:max(minimumSize.width,min(preferredWidth,w)),height:height)
    }
    // Rendered orientation, not the sensor rotation: some HEVC frames
    // arrive already rotated and therefore need no additional transform.
    static func displayedAspect(size:CGSize,rotation:Int)->CGFloat? {
        guard size.width.isFinite,size.height.isFinite,size.width>0,size.height>0 else{return nil}
        let r=normalizedRotation(rotation),side=r==90 || r==270
        let ratio=side ? size.height/size.width:size.width/size.height
        return ratio.isFinite && ratio>0 ? ratio:nil
    }
    static func landscapeContentSize(stage:CGSize,size:CGSize,rotation:Int,chromeHeight:CGFloat,visible:CGSize)->CGSize? {
        guard let ratio=displayedAspect(size:size,rotation:rotation),ratio>1,
              stage.width.isFinite,stage.height.isFinite,stage.width>0,stage.height>0,
              chromeHeight.isFinite,chromeHeight>=0,
              visible.width.isFinite,visible.height.isFinite,
              visible.width>=landscapeMinimumSize.width,visible.height>=landscapeMinimumSize.height else{return nil}
        let horizontal=2*(PhoneStageLayout.inset+stageSidePadding)
        let vertical=2*PhoneStageLayout.inset
        let cap=min(visible.width-horizontal,(visible.height-chromeHeight-vertical)*ratio)
        guard cap.isFinite,cap>0 else{return nil}
        let desired=max(stage.width-2*PhoneStageLayout.inset,stage.height-2*PhoneStageLayout.inset,
                        landscapeMinimumSize.width-horizontal,(landscapeMinimumSize.height-chromeHeight-vertical)*ratio)
        let image=min(cap,desired)
        return CGSize(width:min(visible.width,max(landscapeMinimumSize.width,ceil(image+horizontal))),
                      height:min(visible.height,max(landscapeMinimumSize.height,ceil(image/ratio+chromeHeight+vertical))))
    }
    // Use the actual available stage, not the already aspect-fitted video
    // height. Include the outer padding once; preserve the whole source frame.
    static func fittedWidth(stageHeight:CGFloat,size:CGSize=PhoneStageLayout.defaultSize,rotation:Int=0,visibleWidth:CGFloat)->CGFloat? {
        guard stageHeight.isFinite,stageHeight>2*PhoneStageLayout.inset,
              visibleWidth.isFinite,visibleWidth>0,
              size.width.isFinite,size.height.isFinite,size.width>0,size.height>0 else{return nil}
        let r=normalizedRotation(rotation),side=r==90 || r==270
        let ratio=side ? size.height/size.width:size.width/size.height
        let width=ceil((stageHeight-2*PhoneStageLayout.inset)*ratio+2*(PhoneStageLayout.inset+stageSidePadding))
        guard width.isFinite else{return nil}
        return max(minimumSize.width,min(width,visibleWidth-20))
    }
}
// Shared point-based viewport for the live image, exterior phone shell and
// disconnected placeholder. The bezel is outside the rectangular image.
struct PhoneStageLayout {
    static let inset:CGFloat = 2
    static let bezel:CGFloat = 1
    static let defaultSize=CGSize(width:390,height:844)
    static func screen(in bounds:CGRect, size:CGSize=defaultSize, rotation:Int=0)->CGRect {
        guard bounds.origin.x.isFinite,bounds.origin.y.isFinite,
              bounds.width.isFinite,bounds.height.isFinite,
              bounds.width>2*inset,bounds.height>2*inset,
              size.width.isFinite,size.height.isFinite,size.width>0,size.height>0 else{return .zero}
        let r=normalizedRotation(rotation),side=r==90 || r==270
        let w=side ? size.height:size.width,h=side ? size.width:size.height
        let scale=min((bounds.width-2*inset)/w,(bounds.height-2*inset)/h)
        guard scale.isFinite,scale>0 else{return .zero}
        let width=w*scale,height=h*scale
        guard width.isFinite,height.isFinite,width>0,height>0 else{return .zero}
        return CGRect(x:bounds.midX-width/2,y:bounds.midY-height/2,width:width,height:height)
    }
    static func shell(for screen:CGRect)->CGRect {
        screen.isEmpty ? .zero:screen.insetBy(dx:-bezel,dy:-bezel)
    }
}

func inverseTouch(_ u: Double, _ v: Double, rotation: Int) -> (Int,Int) {
    let x: Double, y: Double
    switch normalizedRotation(rotation) {
    case 90: x=v; y=1-u
    case 180: x=1-u; y=1-v
    case 270: x=1-v; y=u
    default: x=u; y=v
    }
    return (Int((min(1,max(0,x))*65535).rounded()),Int((min(1,max(0,y))*65535).rounded()))
}

// Explicit menu swipes describe finger motion in top-left source coordinates.
func swipeDirectionSign(_ direction: String) -> Double {
    direction == "up" || direction == "left" ? -1 : 1
}

// Strict three-part versions: no pre-release, paths or shell fragments.
func stableVersion(_ raw: String) -> [Int]? {
    let s = raw.hasPrefix("v") ? String(raw.dropFirst()) : raw
    let parts = s.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else { return nil }
    var numbers = [Int]()
    for part in parts {
        guard !part.isEmpty, part.count <= 8, part.utf8.allSatisfy({ (48...57).contains($0) }),
              let n = Int(part), String(n) == String(part) else { return nil }
        numbers.append(n)
    }
    return numbers
}

// Local screenshot files preserve the bytes supplied by the device's DVT service.
struct ScreenshotPNG {
    static let maximumBytes = 32 * 1024 * 1024
    static func dimensions(_ data:Data) -> (Int,Int)? {
        guard data.count >= 33, data.count <= maximumBytes else{return nil}
        let b=Array(data.prefix(24))
        guard Array(b.prefix(16)) == [137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82] else{return nil}
        func number(_ i:Int)->Int {Int(b[i])<<24 | Int(b[i+1])<<16 | Int(b[i+2])<<8 | Int(b[i+3])}
        let w=number(16),h=number(20)
        guard w>0,h>0,w<=16384,h<=16384,w*h<=64_000_000 else{return nil}
        return (w,h)
    }
    static func save(_ data:Data,in folder:URL,now:Date=Date()) throws -> URL {
        guard dimensions(data) != nil else{throw CocoaError(.fileReadCorruptFile)}
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let formatter=DateFormatter();formatter.locale=Locale(identifier:"en_US_POSIX");formatter.dateFormat="yyyy-MM-dd_HH-mm-ss"
        let filename="iPhone_"+formatter.string(from:now)+"_"+UUID().uuidString+".png"
        let url=folder.appendingPathComponent(filename,isDirectory:false)
        // Write privately, then publish a complete file. moveItem refuses to replace
        // an existing destination. A failed disk write leaves no partial PNG.
        let stage=folder.appendingPathComponent(".capture-"+UUID().uuidString,isDirectory:true)
        let fm=FileManager.default
        try fm.createDirectory(at:stage,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer {try? fm.removeItem(at:stage)}
        let temporary=stage.appendingPathComponent("image.png")
        try data.write(to:temporary,options:.atomic)
        try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:temporary.path)
        try fm.moveItem(at:temporary,to:url)
        return url
    }
}

// Audio wire format: BE32 byte length followed by interleaved s16le
// 48 kHz stereo PCM. Zero-length records are harmless keepalives.
struct PCMRecordParser {
    private var buffer=Data()
    mutating func reset(){buffer.removeAll(keepingCapacity:false)}
    mutating func append(_ bytes:Data)throws->[Data]{
        buffer.append(bytes);var consumed=0,output=[Data]()
        while buffer.count-consumed>=4 {
            let i=buffer.startIndex+consumed
            let n=(Int(buffer[i])<<24)|(Int(buffer[i+1])<<16)|(Int(buffer[i+2])<<8)|Int(buffer[i+3])
            guard n<=65536,n%4==0 else{throw WireError.invalidLength}
            guard buffer.count-consumed>=4+n else{break}
            if n>0{output.append(buffer.subdata(in:i+4..<i+4+n))}
            consumed+=4+n
        }
        if consumed>0{buffer.removeFirst(consumed)}
        guard buffer.count<=65540 else{throw WireError.invalidLength}
        return output
    }
}


// Local display queue only. Explicit Low Latency always takes precedence.
// Adapt only to observed congestion, never to low FPS or idle content.
enum VideoQueueMode:String {
    case balanced="Balanced", adaptive="Adaptive", manual="Manual low latency"
    // Headroom absorbs a burst without adding an intentional playback delay.
    var maximumPending:Int {switch self {case .balanced:return 8;case .adaptive:return 6;case .manual:return 3}}
    var maximumAge:TimeInterval {switch self {case .balanced:return 0.14;case .adaptive:return 0.10;case .manual:return 0.06}}
    // When compressed data must be skipped, retain only a recent independent
    // key and its complete following suffix. Never retain orphan deltas.
    func recoveryStart(types:[UInt8],times:[TimeInterval],now:TimeInterval)->Int? {
        guard types.count==times.count,
              let key=types.lastIndex(where:{$0==0 || $0==2}),
              types.count-key<=maximumPending,
              now-times[key]<=maximumAge else{return nil}
        return key
    }
}
struct SmartPerformancePolicy {
    private(set) var constrained=false
    private var pressure=0,calm=0
    mutating func reset(){constrained=false;pressure=0;calm=0}
    mutating func observe(eligible:Bool,congested:Bool){
        guard eligible else{reset();return}
        if congested {
            calm=0;pressure=min(3,pressure+1)
            if pressure>=3{constrained=true}
        } else {
            pressure=0;calm=min(8,calm+1)
            if calm>=8{constrained=false}
        }
    }
    func mode(enabled:Bool,manual:Bool,recording:Bool)->VideoQueueMode {
        if manual{return .manual}
        return enabled && !recording && constrained ? .adaptive:.balanced
    }
}

// Manual, in-memory touch macro. No keyboard, clipboard or background capture.
struct TouchMacroStep:Equatable {
    let offset:Double, release:Bool, x:Int, y:Int
}
struct TouchMacro {
    static let maxSteps=1024, maxDuration=120.0
    static func valid(_ steps:[TouchMacroStep])->Bool {
        guard !steps.isEmpty,steps.count<=maxSteps,steps.first?.release==false,steps.last?.release==true else{return false}
        var down=false,previous=0.0
        for step in steps {
            guard step.offset.isFinite,step.offset>=previous,step.offset<=maxDuration,(0...65535).contains(step.x),(0...65535).contains(step.y) else{return false}
            if step.release && !down{return false}
            down = !step.release;previous=step.offset
        }
        return !down
    }
}

// User-defined native command-option shortcuts, with the existing defaults
// preserved when a field is blank. Reject ambiguous or duplicate bindings.
struct ShortcutPolicy {
    static func normalized(_ values:[String])->[String]? {
        let keys=values.map{$0.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()}
        let nonempty=keys.filter{!$0.isEmpty}
        guard Set(nonempty).count==nonempty.count,nonempty.allSatisfy({$0.utf8.count==1 && $0.utf8.allSatisfy{(97...122).contains($0)||(48...57).contains($0)}}) else{return nil}
        return keys
    }
}


// PCM packets carry samples, not device presentation timestamps. Estimate
// their placement on the same monotonic host clock as the video recording.
// Smooth short network jitter, preserve substantial gaps and trim pre-roll.
struct RecordingAudioPlacement:Equatable {
    let startFrame:Int64, skipFrames:Int, frameCount:Int
}
struct RecordingAudioTimeline {
    static let rate:Int64=48000
    static let jitterFrames:Int64=5760 // 120 ms
    static let limitFrames:Int64=rate*3600
    private(set) var nextFrame:Int64=0
    mutating func place(frames:Int,endingAt elapsed:Double)->RecordingAudioPlacement? {
        guard frames>0,frames<=16384,elapsed.isFinite,elapsed>0,elapsed<=3601 else{return nil}
        let observedEnd=Int64((elapsed*Double(Self.rate)).rounded())
        let observedStart=observedEnd-Int64(frames)
        let trimmed=Int(min(Int64(frames),max(0,-observedStart)))
        guard trimmed<frames,observedEnd+Self.jitterFrames>=nextFrame else{return nil}
        let start=max(0,observedStart)
        let position=nextFrame==0 || start>nextFrame+Self.jitterFrames ? max(start,nextFrame):nextFrame
        let count=Int(min(Int64(frames-trimmed),Self.limitFrames-position))
        guard count>0 else{return nil}
        nextFrame=position+Int64(count)
        return RecordingAudioPlacement(startFrame:position,skipFrames:trimmed,frameCount:count)
    }
}


// Recovery is based on complete wire records (including idle heartbeats),
// not FPS. A short-lived reconnection does not erase the failure budget.
// The parent must not attach to a stale HTTP endpoint while waiting for the
// old session's recovery handshake, even when its status is rewritten.
struct WarmRecoveryGate {
    static let requestTimeout:TimeInterval=4
    static let cleanupTimeout:TimeInterval=10
    static func expired(since:TimeInterval?,now:TimeInterval,limit:TimeInterval)->Bool {
        since.map{now-$0>=limit} ?? false
    }
    static func blocksStatus(lostSession:String?,acknowledged:Bool,nextSession:String?,nextState:String)->Bool {
        guard let lost=lostSession else{return false}
        if !acknowledged{return true}
        return nextSession==lost || (nextSession==nil && nextState != "waiting" && nextState != "blocked")
    }
}

enum ConnectionHelpState {
    case waiting, retrying, deviceBusy, controlsPending, issue, setup, developerMode, paused, connected
    init(title:String,heldPreview:Bool=false) {
        switch title {
        case "Connected":self = .connected
        case "Paused":self = .paused
        case "Setup required","Preparing iPhone":self = .setup
        case "Developer Mode required":self = .developerMode
        case "Reconnecting","Recovering":self = .retrying
        case "Connection issue":self = .issue
        default:self = heldPreview ? .retrying:.waiting
        }
    }
    var title:String {
        switch self {
        case .waiting:return "Connect an iPhone"
        case .retrying:return "Unimirror is trying to reconnect"
        case .deviceBusy:return "Wait for the device operation to finish"
        case .controlsPending:return "Connecting iPhone controls"
        case .issue:return "Connection needs attention"
        case .setup:return "Complete developer service setup"
        case .developerMode:return "Developer Mode needs attention"
        case .paused:return "Resume the iPhone screen"
        case .connected:return "Video and controls are ready"
        }
    }
    var steps:[String] {
        switch self {
        case .waiting:
            return ["Use a USB cable that supports data and unlock your iPhone.",
                    "Confirm Trust This Computer on iPhone if asked.",
                    "If the iPhone still is not visible, try a direct USB port or another data cable."]
        case .retrying:
            return ["The last image may stay visible. Wait for new video and controls before tapping.",
                    "Keep the same iPhone connected. If it keeps dropping, try another cable or direct USB port.",
                    "Open Stream Diagnostics to see whether USB, video or controls are still waiting."]
        case .deviceBusy:
            return ["Leave the iPhone connected while the current device operation finishes.",
                    "Unimirror will continue reconnecting when it can safely do so."]
        case .controlsPending:
            return ["The iPhone is connected. Keep it unlocked and follow any prompts.",
                    "Wait for fresh video and controls before tapping.",
                    "If this does not progress, open Stream Diagnostics."]
        case .issue:
            return ["Check the current status for details.",
                    "Open Stream Diagnostics to see what Unimirror observed."]
        case .setup:
            return ["Keep the iPhone connected, unlocked and trusted.",
                    "First-time developer setup may need Internet; let it finish before retrying.",
                    "If setup stays blocked, open Stream Diagnostics to see what the Mac observed."]
        case .developerMode:
            return ["On iPhone, open Settings → Privacy & Security → Developer Mode.",
                    "Follow the iPhone’s restart and confirmation prompts.",
                    "Once enabled, reconnect the same trusted iPhone."]
        case .paused:
            return ["Unlock the iPhone and leave its screen on.",
                    "Wait for a new image before using the Mac controls.",
                    "If the image stays paused, open Stream Diagnostics."]
        case .connected:
            return ["You can use the existing toolbar and keyboard shortcuts.",
                    "If video or controls stop later, open Stream Diagnostics before restarting."]
        }
    }
}

// Use only explicit observations here; do not pass raw bridge text, IDs or paths.
struct StreamDiagnosticTimeline {
    enum Event:String {
        case usbAbsent="iPhone not visible on USB"
        case usbSeen="iPhone seen · checking USB stability"
        case usbStable="USB presence stable"
        case tunnelReady="USB tunnel ready · waiting for video"
        case videoReady="Fresh video received"
        case controlsReady="Controls ready"
        case mediaRecovery="Recovering video or controls"
        case bridgeRestart="Restarting the local bridge"
        case setupBlocked="iPhone setup needs attention"
        case interrupted="Connection interrupted · cause not confirmed"

        init?(phase:String?) {
            switch phase {
            case "usb-absent":self = .usbAbsent
            case "usb-seen":self = .usbSeen
            case "usb-stable":self = .usbStable
            case "tunnel-ready":self = .tunnelReady
            case "media-recovery":self = .mediaRecovery
            case "interrupted":self = .interrupted
            default:return nil
            }
        }

        var startsRecovery:Bool {
            self == .usbAbsent || self == .mediaRecovery || self == .interrupted || self == .bridgeRestart
        }
    }
    struct Entry {
        let event:Event
        let elapsed:TimeInterval
        let sinceLoss:TimeInterval?
    }
    static let capacity=24
    private var first:TimeInterval?
    private var recoveryStart:TimeInterval?
    private(set) var entries=[Entry]()
    mutating func record(_ event:Event,at now:TimeInterval) {
        guard now.isFinite,now>=0,entries.last?.event != event else{return}
        if first==nil {first=now}
        if event.startsRecovery && recoveryStart==nil {recoveryStart=now}
        let elapsed=max(entries.last?.elapsed ?? 0,now-(first ?? now))
        entries.append(.init(event:event,elapsed:elapsed,sinceLoss:recoveryStart.map{max(0,now-$0)}))
        if entries.count>Self.capacity {entries.removeFirst(entries.count-Self.capacity)}
        if event == .controlsReady {recoveryStart=nil}
    }
    func lines()->[String] {
        entries.map { entry in
            let at=String(format:"+%.1fs",entry.elapsed)
            let interval=entry.sinceLoss.flatMap { duration in
                [.usbSeen,.usbStable,.videoReady,.controlsReady].contains(entry.event)
                    ? String(format:" · %.1fs into recovery",duration):nil
            } ?? ""
            return at+"  "+entry.event.rawValue+interval
        }
    }
    func report(version:String,recoveries:Int,restarts:Int)->String {
        let safeVersion=version.range(of:#"^[0-9]{1,8}(\.[0-9]{1,8}){2}$"#,options:.regularExpression) != nil ? " "+version:""
        return (["Unimirror"+safeVersion+" · Stream Diagnostics",
                 "Recovery requests: \(max(0,recoveries)) · Bridge restarts: \(max(0,restarts))",""]
            + (entries.isEmpty ? ["No stream activity yet."]:lines())).joined(separator:"\n")
    }
}

struct USBRecoveryBudget {
    private(set) var failures=0
    private(set) var firstFailure:TimeInterval?
    private(set) var readySince:TimeInterval?
    mutating func ready(at now:TimeInterval) {
        if readySince==nil {readySince=now}
    }
    mutating func unavailable(at now:TimeInterval) {
        if let ready=readySince,now-ready>=60 {failures=0;firstFailure=nil}
        readySince=nil
    }
    mutating func failed(at now:TimeInterval) {
        unavailable(at:now)
        if firstFailure==nil {firstFailure=now}
        failures=min(failures+1,16)
    }
    func shouldRestartBridge(at now:TimeInterval,previouslyLive:Bool=false)->Bool {
        // Previously working media is not a cold developer-service startup.
        // Allow one local retry, then replace a stale session sooner.
        failures >= (previouslyLive ? 2:3) && firstFailure.map{now-$0 >= (previouslyLive ? 5:18)}==true
    }
    var streamDelay:TimeInterval {min(3,0.25*pow(1.6,Double(max(0,failures-1))))}
    var bridgeDelay:TimeInterval {min(6,0.4*pow(1.8,Double(max(0,failures-1))))}
    static func transportExpired(lastRecord:TimeInterval?,now:TimeInterval)->Bool {
        lastRecord.map{now-$0>=12} ?? false
    }
    static func devicePauseExpired(since:TimeInterval?,now:TimeInterval)->Bool {
        since.map{now-$0>=45} ?? false
    }
}
