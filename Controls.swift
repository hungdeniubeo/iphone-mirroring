import Foundation
import AppKit
import AVFoundation
import QuartzCore

// Main-thread-owned ordered input queue. Coalesce only pending move samples
// in the same gesture. Never coalesce press/release, keyboard, or paste jobs.
final class InputPump {
    struct Job {
        let data:Data, kind:String, gesture:Int?, queued:TimeInterval
        let response:((Data?)->Void)?
        let completion:((Bool)->Void)?
    }
    private let api:NativeAPI
    private var jobs=[Job](), running=false, generation=0
    private var task:URLSessionDataTask?
    var ready=false
    var onError:((String)->Void)?
    var onTiming:((Double,Double,Int)->Void)?
    init(api:NativeAPI){self.api=api}
    func discardMoves(_ gesture:Int) {
        jobs.removeAll { $0.kind=="move" && $0.gesture==gesture }
    }
    func reset() {
        generation+=1;task?.cancel();task=nil;running=false;ready=false
        let old=jobs;jobs.removeAll();old.forEach{$0.response?(nil);$0.completion?(false)}
    }
    func enqueue(_ payload:[String:Any],kind:String="edge",gesture:Int?=nil,response:((Data?)->Void)?=nil,completion:((Bool)->Void)?=nil) {
        guard ready,let bytes=try? JSONSerialization.data(withJSONObject:payload),bytes.count<=48000 else {response?(nil);completion?(false);return}
        let item=Job(data:bytes,kind:kind,gesture:gesture,queued:ProcessInfo.processInfo.systemUptime,response:response,completion:completion)
        if kind=="move",let last=jobs.last,last.kind=="move",last.gesture==gesture {
            jobs[jobs.count-1]=item;last.response?(nil);last.completion?(false)
        } else if kind=="autosync",let last=jobs.last,last.kind=="autosync" {
            jobs[jobs.count-1]=item;last.response?(nil);last.completion?(false)
        } else {
            // A dead connection must not store a second of clicks to replay.
            guard jobs.count<128 else{reset();response?(nil);completion?(false);onError?("Input backlog");return}
            jobs.append(item)
        }
        pump()
    }
    private func pump() {
        guard ready,!running,!jobs.isEmpty else{return}
        running=true;let item=jobs.removeFirst(),g=generation,start=ProcessInfo.processInfo.systemUptime
        task=api.send("/native-input",method:"POST",body:item.data,timeout:14) { [weak self] result in
            DispatchQueue.main.async {
                guard let self=self,self.generation==g else{return}
                self.running=false;self.task=nil
                let elapsed=(ProcessInfo.processInfo.systemUptime-start)*1000
                self.onTiming?((start-item.queued)*1000,elapsed,self.jobs.count)
                switch result {
                case .success(let data): item.response?(data);item.completion?(true);self.pump()
                case .failure(let e):
                    item.response?(nil)
                    // The system action explicitly declined before sending a
                    // gesture, or Settings launch was rejected. No stale input
                    // remains; do not disconnect an otherwise healthy stream.
                    if item.kind=="system",let refusal=e as? APIError,refusal.message=="HTTP 422" {
                        item.completion?(false);self.pump()
                    }else{
                        self.reset();item.completion?(false);self.onError?("Input failed: \(e.localizedDescription)")
                    }
                }
            }
        }
    }
}

final class ClipboardSync {
    private let api:NativeAPI, pump:InputPump
    private var generation=0, seq:Int?, task:URLSessionDataTask?, timer:Timer?, pushTask:URLSessionDataTask?
    private var lastCount=NSPasteboard.general.changeCount
    private var localPushPending=0, reconcileNeeded=false
    private(set) var enabled=false
    private var connected=false
    var onStatus:((String)->Void)?
    init(api:NativeAPI,pump:InputPump){self.api=api;self.pump=pump}
    func setEnabled(_ on:Bool){if enabled != on {enabled=on;restart()}}
    func setConnected(_ on:Bool){if connected != on {connected=on;restart()}}
    private func restart(){
        generation+=1;task?.cancel();task=nil;pushTask?.cancel();pushTask=nil
        timer?.invalidate();timer=nil;seq=nil;localPushPending=0;reconcileNeeded=false
        lastCount=NSPasteboard.general.changeCount
        guard connected,enabled else{return}
        poll(generation)
        let t=Timer(timeInterval:0.1,repeats:true){[weak self] _ in self?.hostChanged()}
        t.tolerance=0.02;RunLoop.main.add(t,forMode:.common);timer=t
    }
    private func hostChanged(){
        guard connected,enabled,localPushPending==0 else{return}
        let pb=NSPasteboard.general
        guard pb.changeCount != lastCount else{return}
        lastCount=pb.changeCount
        // Explicitly enabled global sync; do not transfer concealed,
        // transient or application-internal pasteboards automatically.
        let blocked:Set<String>=["org.nspasteboard.ConcealedType","org.nspasteboard.TransientType","org.nspasteboard.AutoGeneratedType","com.agilebits.onepassword"]
        guard !(pb.types ?? []).contains(where:{blocked.contains($0.rawValue)}),
              let text=pb.string(forType:.string),!text.isEmpty,text.utf8.count<=40000,
              let data=try? JSONSerialization.data(withJSONObject:["op":"clipboard-set","text":text]),data.count<=48000 else{return}
        let g=generation;localPushPending+=1
        pushTask=api.send("/native-input",method:"POST",body:data,timeout:14,backgroundInput:true){[weak self] result in DispatchQueue.main.async {
            guard let self=self,self.generation==g else{return}
            self.pushTask=nil
            if case .success=result {self.finishWrite(g,true,"Text synced to iPhone")}
            else {self.finishWrite(g,false,"Clipboard sync failed · Cmd+V can retry")}
        }}
    }
    private func applyPhoneText(_ text:String){
        guard !text.isEmpty,text.utf8.count<=40000 else{return}
        let pb=NSPasteboard.general
        if pb.string(forType:.string) != text {pb.clearContents();guard pb.setString(text,forType:.string) else{lastCount=pb.changeCount;return}}
        // Record our own pasteboard write before the host watcher sees it.
        lastCount=pb.changeCount;onStatus?("Text copied from iPhone")
    }
    private func finishWrite(_ g:Int,_ ok:Bool,_ message:String){
        guard generation==g else{return}
        localPushPending=max(0,localPushPending-1);onStatus?(message)
        // Coalesce bursts to the latest Mac copy, not a queue of old text.
        hostChanged()
        guard enabled,localPushPending==0,reconcileNeeded else{return}
        reconcileNeeded=false
        // If copies crossed while a write was in flight, read the actual
        // final phone clipboard, rather than applying an old notification.
        let count=lastCount,s=seq
        readPhone(g,count:count,expectedSeq:s,quiet:true)
    }
    private func poll(_ g:Int){
        guard enabled,connected,generation==g else{return}
        let path=seq.map{"/clipboard/events?since=\($0)"} ?? "/clipboard/events"
        task=api.send(path,timeout:70){[weak self] result in DispatchQueue.main.async {
            guard let self=self,self.generation==g,self.enabled,self.connected else{return}
            self.task=nil
            if case .success(let data)=result,
               let j=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any],let s=j["seq"] as? Int {
                let fresh=self.seq != nil && self.seq != s;self.seq=s
                if fresh,let text=j["text"] as? String,!text.isEmpty {
                    if NSPasteboard.general.changeCount != self.lastCount {
                        // A new Mac copy was observed before this response.
                        self.hostChanged()
                    } else if self.localPushPending>0 {
                        self.reconcileNeeded=true
                    } else {self.applyPhoneText(text)}
                }
                self.poll(g)
            } else {
                // Retain the cursor on transient errors; do not lose a copy
                // just because the long-poll request timed out.
                DispatchQueue.main.asyncAfter(deadline:.now()+0.25){[weak self] in self?.poll(g)}
            }
        }}
    }
    func paste(_ text:String?=nil,onlySet:Bool=false){
        guard connected,let value=text ?? NSPasteboard.general.string(forType:.string),!value.isEmpty else{onStatus?("No text or iPhone not connected");return}
        let payload:[String:Any]=["op":onlySet ? "clipboard-set":"paste","text":value]
        guard value.utf8.count<=40000,let encoded=try? JSONSerialization.data(withJSONObject:payload),encoded.count<=48000 else{onStatus?("Text exceeds the 48 KB request limit");return}
        if text==nil {lastCount=NSPasteboard.general.changeCount}
        let g=generation;localPushPending+=1
        pump.enqueue(payload){[weak self] ok in
            guard let self=self else{return}
            self.finishWrite(g,ok,ok ? (onlySet ? "Text synced to iPhone":"Pasted to iPhone"):"Clipboard transfer failed")
        }
    }
    func copyFromPhone(){
        guard connected else{return}
        let g=generation,count=NSPasteboard.general.changeCount
        // The copy chord and its verified fresh text response are ordered
        // with HID input. Never pull an old clipboard after a failed copy.
        pump.enqueue(["op":"copy","capture":true],response:{[weak self] data in
            guard let self=self,self.generation==g,self.connected,
                  NSPasteboard.general.changeCount==count else{return}
            if let data=data,let j=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any],
               let text=j["text"] as? String,!text.isEmpty {
                self.applyPhoneText(text)
            } else if !self.enabled {self.onStatus?("No new readable iPhone text")}
        })
    }
    private func readPhone(_ g:Int,count:Int,expectedSeq:Int?,quiet:Bool){
        api.send("/clipboard",timeout:5){[weak self] result in DispatchQueue.main.async {
            guard let self=self,self.generation==g,self.connected,
                  NSPasteboard.general.changeCount==count,
                  !quiet || (self.enabled && self.seq==expectedSeq && self.localPushPending==0) else{return}
            if case .success(let data)=result,
               let j=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any],
               let text=j["text"] as? String,!text.isEmpty {self.applyPhoneText(text)}
            else if !quiet {self.onStatus?("No readable text on iPhone clipboard")}
        }}
    }
    func pull(){
        guard connected else{return}
        readPhone(generation,count:NSPasteboard.general.changeCount,expectedSeq:nil,quiet:false)
    }
}

// US physical key positions to USB HID usages. iOS chooses its own layout.
// The Unicode text sheet and clipboard bypass physical keyboard limitations.
let macHID:[UInt16:Int]=[
    0:4,1:22,2:7,3:9,4:11,5:10,6:29,7:27,8:6,9:25,11:5,12:20,13:26,14:8,15:21,16:28,17:23,
    18:30,19:31,20:32,21:33,22:35,23:34,24:46,25:38,26:36,27:45,28:37,29:39,30:48,31:18,32:24,
    33:47,34:12,35:19,36:40,37:15,38:13,39:52,40:14,41:51,42:49,43:54,44:56,45:17,46:16,47:55,
    48:43,49:44,50:53,51:42,53:41,65:99,67:85,69:87,71:83,75:84,76:88,78:86,81:103,82:98,83:89,
    84:90,85:91,86:92,87:93,88:94,89:95,91:96,92:97,96:62,97:63,98:64,99:60,100:65,101:66,
    103:68,109:67,111:69,115:74,116:75,117:76,118:61,119:77,120:59,121:78,122:58,123:80,124:79,125:81,126:82
]

final class PhoneView:NSView {
    let displayLayer=AVSampleBufferDisplayLayer()
    private let clipLayer=CALayer()
    var pump:InputPump?, clipboard:ClipboardSync?
    var geometry:VideoGeometry? {didSet{if geometry != oldValue {cancelInput();needsLayout=true}}}
    private(set) var contentRect=CGRect.zero
    // Keep the display layer attached and receiving HEVC while the standby
    // view is visible. Only the visual clip is hidden, never the input view.
    var showsVideo=false {didSet{updateVideoVisibility()}}
    private func updateVideoVisibility(){
        CATransaction.begin();CATransaction.setDisableActions(true)
        clipLayer.isHidden = !showsVideo || contentRect.isEmpty
        CATransaction.commit()
    }
    private var pressed=Set<Int>(),mods=Set<Int>()
    private var down=false,gesture=0,lastTouch:(Int,Int)?
    private var touchSteps=[TouchMacroStep](),macroGeometry:VideoGeometry?,touchOrigin:Double?,touchStarted=0.0,touchEpoch=0
    private(set) var recordingTouches=false,playingTouches=false
    var onTouchStatus:((String)->Void)?
    var hasTouchMacro:Bool {TouchMacro.valid(touchSteps) && macroGeometry==geometry}
    private var wheelTimer:Timer?,wheelStop:Timer?,wheelPoint:CGPoint?,wheelAxis=0,wheelAccum:Double=0
    private var wheelActive=false,wheelWaiting=false,wheelEpoch=0,wheelStep=0,wheelStart=CGPoint.zero,wheelEnd=CGPoint.zero,wheelSteps=7
    private var lastWheelTime:TimeInterval = -100,wheelDirection:Double=0
    override var acceptsFirstResponder:Bool {true}
    override init(frame frameRect:NSRect) {
        super.init(frame:frameRect);wantsLayer=true;layer=CALayer();layer?.backgroundColor=NSColor.clear.cgColor
        clipLayer.masksToBounds=true;clipLayer.backgroundColor=NSColor.black.cgColor;clipLayer.isHidden=true
        displayLayer.videoGravity = .resize
        // Preserve source pixels and use compositor interpolation on Retina.
        // No CPU upscaler, extra pixel-buffer copy, or changed touch geometry.
        displayLayer.magnificationFilter = .linear
        displayLayer.minificationFilter = .trilinear
        clipLayer.addSublayer(displayLayer);layer?.addSublayer(clipLayer)
        updateBackingScale()
    }
    required init?(coder:NSCoder){fatalError("init(coder:) not supported")}
    private func updateBackingScale(){
        let scale=window?.backingScaleFactor ?? 1
        CATransaction.begin();CATransaction.setDisableActions(true)
        clipLayer.contentsScale=scale;displayLayer.contentsScale=scale
        CATransaction.commit()
    }
    override func viewDidMoveToWindow(){super.viewDidMoveToWindow();updateBackingScale()}
    override func viewDidChangeBackingProperties(){super.viewDidChangeBackingProperties();updateBackingScale()}
    override func layout() {
        super.layout()
        guard let g=geometry else{contentRect = .zero;updateVideoVisibility();return}
        contentRect=PhoneStageLayout.screen(in:bounds,size:CGSize(width:g.contentW,height:g.contentH),rotation:g.rotation)
        guard !contentRect.isEmpty else{updateVideoVisibility();return}
        let side=g.rotation==90 || g.rotation==270
        let scale=Double(contentRect.width)/(side ? g.contentH:g.contentW)
        CATransaction.begin();CATransaction.setDisableActions(true)
        clipLayer.bounds=CGRect(x:0,y:0,width:g.contentW*scale,height:g.contentH*scale)
        clipLayer.position=CGPoint(x:contentRect.midX,y:contentRect.midY)
        // AppKit/layer geometry here is y-up, source orientation is clockwise.
        clipLayer.transform=CATransform3DMakeRotation(-CGFloat(g.rotation) * CGFloat.pi/180,0,0,1)
        displayLayer.frame=CGRect(x:0,y:(g.contentH-g.fullH)*scale,width:g.fullW*scale,height:g.fullH*scale)
        clipLayer.isHidden = !showsVideo
        CATransaction.commit()
    }
    private func uv(_ p:CGPoint,clamp:Bool=true)->CGPoint? {
        guard contentRect.width>0,contentRect.height>0 else{return nil}
        if !clamp && !contentRect.contains(p) {return nil}
        return CGPoint(x:min(1,max(0,(p.x-contentRect.minX)/contentRect.width)),y:min(1,max(0,(contentRect.maxY-p.y)/contentRect.height)))
    }
    func startTouchRecording()->Bool {
        guard pump?.ready==true,let geometry=geometry,!down,!playingTouches,!recordingTouches else{return false}
        cancelWheel();touchSteps=[];macroGeometry=geometry;touchOrigin=nil;touchStarted=ProcessInfo.processInfo.systemUptime
        recordingTouches=true;onTouchStatus?("● Recording manual touch gestures");return true
    }
    func finishTouchRecording(){
        guard recordingTouches else{return};recordingTouches=false
        if let last=touchSteps.last,!last.release,touchSteps.count<TouchMacro.maxSteps {
            touchSteps.append(TouchMacroStep(offset:min(TouchMacro.maxDuration,last.offset+0.05),release:true,x:last.x,y:last.y))
        }
        if !TouchMacro.valid(touchSteps){touchSteps=[];macroGeometry=nil}
        onTouchStatus?(touchSteps.isEmpty ? "No completed touch gestures":"Touch recording saved in memory · \(touchSteps.count) events")
    }
    private func rememberTouch(_ point:(Int,Int),release:Bool){
        guard recordingTouches,down,geometry==macroGeometry else{return}
        let now=ProcessInfo.processInfo.systemUptime
        if touchOrigin==nil{touchOrigin=now}
        if now-touchStarted>TouchMacro.maxDuration || touchSteps.count>=TouchMacro.maxSteps-1 {
            finishTouchRecording();return
        }
        touchSteps.append(TouchMacroStep(offset:now-(touchOrigin ?? now),release:release,x:point.0,y:point.1))
    }
    func playTouchMacro()->Bool {
        guard pump?.ready==true,!recordingTouches,!playingTouches,!down,hasTouchMacro,window?.isKeyWindow==true else{return false}
        cancelInput();playingTouches=true;touchEpoch+=1
        let epoch=touchEpoch,started=ProcessInfo.processInfo.systemUptime
        onTouchStatus?("Playing recorded touch gestures")
        playStep(0,epoch:epoch,started:started)
        return true
    }
    private func playStep(_ index:Int,epoch:Int,started:Double){
        guard playingTouches,touchEpoch==epoch else{return}
        guard pump?.ready==true,geometry==macroGeometry,window?.isKeyWindow==true,!down else{stopTouchPlayback();return}
        guard touchSteps.indices.contains(index) else{playingTouches=false;onTouchStatus?("Touch playback complete");return}
        let step=touchSteps[index],delay=max(0,started+step.offset-ProcessInfo.processInfo.systemUptime)
        DispatchQueue.main.asyncAfter(deadline:.now()+delay){[weak self] in
            guard let self=self,self.playingTouches,self.touchEpoch==epoch else{return}
            guard self.pump?.ready==true,self.geometry==self.macroGeometry,self.window?.isKeyWindow==true,!self.down else{self.stopTouchPlayback();return}
            self.pump?.enqueue(["op":"touch","type":step.release ? "release":"contact","x":step.x,"y":step.y]){[weak self] ok in
                guard let self=self,self.playingTouches,self.touchEpoch==epoch else{return}
                if ok{self.playStep(index+1,epoch:epoch,started:started)}else{self.stopTouchPlayback()}
            }
        }
    }
    func stopTouchPlayback(){
        guard playingTouches else{return}
        playingTouches=false;touchEpoch+=1
        if pump?.ready==true {pump?.enqueue(["op":"release-all"])}
        onTouchStatus?("Touch playback stopped")
    }
    private func contact(_ point:CGPoint,move:Bool=false) {
        guard let g=geometry else{return};let p=inverseTouch(Double(point.x),Double(point.y),rotation:g.rotation)
        if move,let old=lastTouch,old==p{return}
        lastTouch=p;rememberTouch(p,release:false);pump?.enqueue(["op":"touch","type":"contact","x":p.0,"y":p.1],kind:move ? "move":"edge",gesture:gesture)
    }
    private func release() {
        if let p=lastTouch {rememberTouch(p,release:true);pump?.enqueue(["op":"touch","type":"release","x":p.0,"y":p.1])};lastTouch=nil
    }
    override func mouseDown(with event:NSEvent) {
        stopTouchPlayback();window?.makeFirstResponder(self);cancelWheel();guard pump?.ready==true,let p=uv(convert(event.locationInWindow,from:nil),clamp:false) else{return}
        gesture+=1;down=true;contact(p)
    }
    override func mouseDragged(with event:NSEvent) {if down,let p=uv(convert(event.locationInWindow,from:nil)){contact(p,move:true)}}
    override func mouseUp(with event:NSEvent) {if down{if let p=uv(convert(event.locationInWindow,from:nil)){contact(p,move:true)};release();down=false}}
    override func rightMouseDown(with event:NSEvent){button("home")}
    func button(_ name:String){stopTouchPlayback();finishTouchRecording();cancelWheel();if down{release();down=false};pump?.enqueue(["op":"button","name":name])}
    func cancelInput() {
        stopTouchPlayback();cancelWheel();if down{release();down=false};finishTouchRecording();pressed.removeAll();mods.removeAll()
        if pump?.ready==true {pump?.enqueue(["op":"release-all"])}
    }
    override func resignFirstResponder()->Bool {cancelInput();return super.resignFirstResponder()}
    func stopInputLocally(){touchEpoch+=1;playingTouches=false;recordingTouches=false;touchSteps=[];macroGeometry=nil;touchOrigin=nil;cancelWheel(sendRelease:false);down=false;lastTouch=nil;pressed.removeAll();mods.removeAll()}
    private func reportKeys(){pump?.enqueue(["op":"key","usages":Array(pressed.union(mods)).sorted()])}
    private func updateModifiers(_ flags:NSEvent.ModifierFlags) {
        var next=Set<Int>();if flags.contains(.control){next.insert(224)};if flags.contains(.shift){next.insert(225)}
        if flags.contains(.option){next.insert(226)};if flags.contains(.command){next.insert(227)}
        if next != mods {mods=next;reportKeys()}
    }
    override func flagsChanged(with event:NSEvent){stopTouchPlayback();updateModifiers(event.modifierFlags)}
    private func command(_ event:NSEvent)->Bool {
        stopTouchPlayback();guard event.modifierFlags.contains(.command),!event.modifierFlags.contains(.option),!event.modifierFlags.contains(.control) else{return false}
        let key=event.charactersIgnoringModifiers?.lowercased()
        if key=="v" || key=="c" {
            if !event.isARepeat {cancelWheel();pressed.removeAll();mods.removeAll();reportKeys();if key=="v"{clipboard?.paste()}else{clipboard?.copyFromPhone()}}
            return true
        };return false
    }
    @objc func paste(_ sender:Any?){stopTouchPlayback();finishTouchRecording();cancelWheel();pressed.removeAll();mods.removeAll();reportKeys();clipboard?.paste()}
    @objc func copy(_ sender:Any?){stopTouchPlayback();finishTouchRecording();cancelWheel();pressed.removeAll();mods.removeAll();reportKeys();clipboard?.copyFromPhone()}
    @objc func cut(_ sender:Any?){cancelWheel();pump?.enqueue(["op":"key","usages":[227,27]]);pump?.enqueue(["op":"key","usages":[]])}
    @objc override func selectAll(_ sender:Any?){cancelWheel();pump?.enqueue(["op":"key","usages":[227,4]]);pump?.enqueue(["op":"key","usages":[]])}
    override func performKeyEquivalent(with event:NSEvent)->Bool {if command(event){return true};return super.performKeyEquivalent(with:event)}
    override func keyDown(with event:NSEvent) {
        stopTouchPlayback();finishTouchRecording();if command(event){return};guard let usage=macHID[event.keyCode] else{return}
        cancelWheel();updateModifiers(event.modifierFlags)
        if pressed.insert(usage).inserted{reportKeys()}
    }
    override func keyUp(with event:NSEvent){if let u=macHID[event.keyCode],pressed.remove(u) != nil{reportKeys()};updateModifiers(event.modifierFlags)}
    private func cancelWheel(sendRelease:Bool=true) {
        wheelTimer?.invalidate();wheelTimer=nil;wheelStop?.invalidate();wheelStop=nil;wheelAccum=0
        wheelEpoch+=1;wheelWaiting=false
        if wheelActive {pump?.discardMoves(gesture);if sendRelease{release()}};wheelActive=false;wheelDirection=0
    }
    override func scrollWheel(with event:NSEvent) {
        stopTouchPlayback();finishTouchRecording();guard pump?.ready==true,!down,let p=uv(convert(event.locationInWindow,from:nil),clamp:false) else{return}
        // Ignore native inertial tail: iOS supplies its own gesture inertia.
        if !event.momentumPhase.isEmpty{return}
        let dx=event.scrollingDeltaX,dy=event.scrollingDeltaY
        let axis=abs(dx)>abs(dy) ? 1:0
        let raw=Double(axis==1 ? dx:dy);guard abs(raw)>0.01 else{return}
        let direction=raw>0 ? 1.0:-1.0
        if (wheelActive || wheelWaiting) && (axis != wheelAxis || direction != wheelDirection){cancelWheel()}
        wheelAxis=axis;wheelDirection=direction;wheelPoint=p;lastWheelTime=ProcessInfo.processInfo.systemUptime
        // Trackpad reports pixels; wheel devices report coarse line steps.
        let fraction=event.hasPreciseScrollingDeltas ? raw/Double(max(1,axis==1 ? contentRect.width:contentRect.height)) : raw*0.065
        wheelAccum=min(0.5,max(-0.5,wheelAccum+fraction))
        if !wheelActive && !wheelWaiting{beginWheel()}
    }
    func swipe(_ direction:String) {
        stopTouchPlayback();finishTouchRecording();guard pump?.ready==true,!down else{return};cancelWheel();wheelPoint=CGPoint(x:0.5,y:0.5)
        wheelAxis=(direction=="left"||direction=="right") ? 1:0
        wheelDirection=swipeDirectionSign(direction)
        wheelAccum=wheelDirection*0.42;lastWheelTime=ProcessInfo.processInfo.systemUptime;beginWheel()
    }
    private func beginWheel() {
        guard !wheelActive,!wheelWaiting,!down,abs(wheelAccum)>0.001,let p=wheelPoint else{return}
        let d=wheelAccum>0 ? 1.0:-1.0,len=min(0.46,max(0.055,abs(wheelAccum)*1.35));wheelAccum=0
        let center=wheelAxis==1 ? Double(p.x):Double(p.y),cross=min(0.92,max(0.08,Double(wheelAxis==1 ? p.y:p.x)))
        let mid=min(0.92-len/2,max(0.08+len/2,center))
        // Positive scrollDeltaY moves the finger down (natural scroll).
        let a=mid-d*len/2,b=mid+d*len/2
        wheelStart=wheelAxis==1 ? CGPoint(x:a,y:cross):CGPoint(x:cross,y:a)
        wheelEnd=wheelAxis==1 ? CGPoint(x:b,y:cross):CGPoint(x:cross,y:b)
        wheelSteps=len>0.24 ? 8:5;wheelStep=0;gesture+=1;wheelActive=true;contact(wheelStart)
        let t=Timer(timeInterval:0.008,repeats:true){[weak self] _ in self?.wheelTick()}
        RunLoop.main.add(t,forMode:.common);wheelTimer=t
    }
    private func wheelTick() {
        guard wheelActive,!down,pump?.ready==true else{cancelWheel();return}
        wheelStep+=1;let t=min(1,Double(wheelStep)/Double(wheelSteps))
        contact(CGPoint(x:wheelStart.x+(wheelEnd.x-wheelStart.x)*t,y:wheelStart.y+(wheelEnd.y-wheelStart.y)*t),move:true)
        if wheelStep>=wheelSteps {
            wheelTimer?.invalidate();wheelTimer=nil;wheelActive=false;wheelWaiting=true
            let epoch=wheelEpoch
            let done: (Bool)->Void = { [weak self] ok in
                guard let self=self,self.wheelEpoch==epoch else{return}
                self.wheelWaiting=false
                if ok,abs(self.wheelAccum)>0.005,ProcessInfo.processInfo.systemUptime-self.lastWheelTime<0.12 {self.beginWheel()}else{self.wheelAccum=0}
            }
            if let p=lastTouch {lastTouch=nil;pump?.enqueue(["op":"touch","type":"release","x":p.0,"y":p.1],completion:done)}else{done(false)}
        }
    }
}
