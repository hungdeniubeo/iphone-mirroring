import AppKit
import Foundation
import QuartzCore
import UserNotifications
import ServiceManagement
import Darwin

// The original supplied artwork is loaded directly, rather than trusting
// an icon cached by Launch Services under the old app filename.
private enum UnimirrorBrand {
    static var icon:NSImage? {
        guard let url=Bundle.main.url(forResource:"UnimirrorIcon",withExtension:"icns") else{return nil}
        return NSImage(contentsOf:url)
    }
    static var version:String {
        Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? ""
    }
    static let accent=NSColor(name:nil){ appearance in
        appearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua
            ? NSColor(srgbRed:0.72,green:0.65,blue:1,alpha:1)
            : NSColor(srgbRed:0.34,green:0.23,blue:0.77,alpha:1)
    }
    static let chrome = adaptive(0xf5f3fa,0x222034)
    static let panel = adaptive(0xfdfcff,0x2b283f)
    static let quickStrip = adaptive(0xebe8f5,0x38334e)
    static let outline = adaptive(0xe0dced,0x48415c)
    static let glyph = adaptive(0x242042,0xeae6fa)
    static let updateFill = adaptive(0x5132ed,0x6445ea)
    static let standby = rgb(0x17132a)
    static let standbyText = rgb(0xd1c6f2)
    static func rgb(_ value:UInt32)->NSColor {
        NSColor(srgbRed:CGFloat((value>>16)&255)/255,green:CGFloat((value>>8)&255)/255,
                blue:CGFloat(value&255)/255,alpha:1)
    }
    private static func adaptive(_ light:UInt32,_ dark:UInt32)->NSColor {
        NSColor(name:nil){ appearance in
            rgb(appearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua ? dark:light)
        }
    }
    private static let skip="--skip-unimirror-name-migration"
    private static let mode="--unimirror-migrate-name"
    static func beginMigration()->Bool {
        let args=ProcessInfo.processInfo.arguments
        guard !args.contains(skip),Bundle.main.bundleIdentifier=="local.iphonemirror.unified",
              UnimirrorNameMigration.target(for:Bundle.main.bundleURL) != nil,
              let executable=Bundle.main.executableURL else{return false}
        // Start a non-GUI helper of the same verified bundle. The helper
        // waits until this process exits before moving the bundle.
        let helper=Process();helper.executableURL=executable
        helper.arguments=[mode,String(ProcessInfo.processInfo.processIdentifier)]+Array(args.dropFirst())
        do {try helper.run();return true}
        catch {return false}
    }
    static func helperResult(_ args:[String])->Int32? {
        guard args.count>1,args[1]==mode else{return nil}
        guard args.count>=3,let pid=Int32(args[2]),pid>1,pid != getpid(),
              Bundle.main.bundleIdentifier=="local.iphonemirror.unified" else{return 2}
        let old=Bundle.main.bundleURL.standardizedFileURL
        guard old.lastPathComponent=="iPhoneMirror Unified.app" else{return 2}
        for _ in 0..<200 {
            if kill(pid,0) != 0 && errno==ESRCH {break}
            usleep(100_000)
        }
        guard kill(pid,0) != 0,errno==ESRCH else{return 1}
        let originalArgs=Array(args.dropFirst(3))
        func openApp(_ url:URL)->Bool {
            let p=Process();p.executableURL=URL(fileURLWithPath:"/usr/bin/open")
            p.arguments=["-n",url.path,"--args",skip]+originalArgs
            do {try p.run();p.waitUntilExit();return p.terminationStatus==0}
            catch {return false}
        }
        guard let target=UnimirrorNameMigration.target(for:old) else{return openApp(old) ? 0:1}
        let fm=FileManager.default
        do {try fm.moveItem(at:old,to:target)}
        catch {return openApp(old) ? 0:1}
        if openApp(target) {return 0}
        // A failed immediate launch may be rolled back, but never overwrite
        // a different file that has appeared at the original location.
        do {try fm.moveItem(at:target,to:old)}
        catch {return 1}
        return openApp(old) ? 0:1
    }
}

// Round the outer macOS window backing without clipping the view hierarchy:
// the display layer must retain its original rectangular frame and hit testing.
// Keep AppKit's title bar, traffic lights, resizing, sheets and full-screen support.
private final class MirrorWindowFrame:NSView {
    static let radius:CGFloat = 14
    override init(frame:NSRect) {
        super.init(frame:frame)
        wantsLayer=true
        layer?.cornerCurve = .continuous
        refreshFrame()
    }
    required init?(coder:NSCoder){fatalError("init(coder:) not supported")}
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow();refreshFrame()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance();refreshFrame()
    }
    func refreshFrame(fullScreen:Bool? = nil) {
        let full = fullScreen ?? (window?.styleMask.contains(.fullScreen) ?? false)
        guard let surface=layer else{return}
        effectiveAppearance.performAsCurrentDrawingAppearance {
            surface.backgroundColor=UnimirrorBrand.chrome.cgColor
            // AppKit already draws the native window edge. Do not add a second accent outline.
        }
        surface.cornerRadius=full ? 0 : Self.radius
        surface.borderWidth=0
        // This is a rounded BACKGROUND, not a mask applied to any content.
        surface.masksToBounds=false
    }
}

// Lightweight, appearance-aware AppKit chrome. No per-frame drawing or blur.
private class MirrorSurface: NSView {
    var radius: CGFloat = 12
    var outlined = true
    var outline: NSColor = .separatorColor
    var fill: NSColor = .controlBackgroundColor
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        fill.setFill(); path.fill()
        if outlined { outline.setStroke(); path.lineWidth = 1; path.stroke() }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

// Reserve the complete action group first. On narrow windows show just
// the connection dot, instead of squeezing the buttons or a clipped word.
private final class MirrorStatusChip:MirrorSurface {
    private let dot:NSView, text:NSTextField
    init(dot:NSView,text:NSTextField){
        self.dot=dot;self.text=text
        super.init(frame:.zero)
        radius=12;outlined=false;fill = .quaternaryLabelColor
        addSubview(dot);addSubview(text)
    }
    required init?(coder:NSCoder){fatalError("init(coder:) not supported")}
    override func setFrameSize(_ newSize:NSSize){
        super.setFrameSize(newSize);needsLayout=true
    }
    override func layout(){
        super.layout()
        let compact=bounds.width<MirrorWindowLayout.headerStatusTextThreshold
        text.isHidden=compact
        let x:CGFloat=compact ? floor((bounds.width-7)/2):6
        dot.frame=NSRect(x:x,y:floor((bounds.height-7)/2),width:7,height:7)
        text.frame=NSRect(x:17,y:floor((bounds.height-16)/2),width:max(0,bounds.width-23),height:16)
    }
}

// The outer header participates in Auto Layout, but its children are
// positioned inside its assigned bounds. In particular, the full status chip
// must not impose a preferred/minimum window width through nested constraints.
private final class MirrorHeaderView:NSView {
    private let status:MirrorStatusChip, actions:[NSButton]
    init(status:MirrorStatusChip,actions:[NSButton]){
        self.status=status;self.actions=actions
        super.init(frame:.zero)
        for view in [status as NSView]+actions.map({$0 as NSView}) {
            view.translatesAutoresizingMaskIntoConstraints=true
            view.autoresizingMask=[]
            addSubview(view)
        }
    }
    required init?(coder:NSCoder){fatalError("init(coder:) not supported")}
    override func setFrameSize(_ newSize:NSSize){
        super.setFrameSize(newSize);needsLayout=true
    }
    override func layout(){
        super.layout()
        guard let frames=MirrorWindowLayout.headerFrames(in:bounds),frames.actions.count==actions.count else{return}
        if status.frame != frames.status {status.frame=frames.status}
        for (button,frame) in zip(actions,frames.actions) {
            if button.frame != frame {button.frame=frame}
        }
    }
}

// AppKit's button alignment rect may be smaller than its actual frame.
// Use the real frame for chrome layout so controls cannot extend into video.
private class MirrorFrameButton: NSButton {
    override var alignmentRectInsets: NSEdgeInsets {
        NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
    }
}

// Original, resolution-independent outline artwork. Dock and header glyphs
// share a 24-unit grid, optical scale, rounded caps and the same stroke weight.
// Template rendering preserves native disabled, light and dark appearances.
private enum MirrorDockGlyph:String,CaseIterable {
    case lock,switcher="app-switcher",rotate,home,clipboard,audio,performance="smart-performance",more
    case reconnect,capture,captureBusy="capture-busy",pin,pinned,ipa,manager,update
    func image(size:CGFloat=18)->NSImage {
        let glyph=self
        let result=NSImage(size:NSSize(width:size,height:size),flipped:true){ rect in
            let scale=min(rect.width,rect.height)/24
            func point(_ x:CGFloat,_ y:CGFloat)->NSPoint {NSPoint(x:rect.midX+(x-12)*scale,y:rect.midY+(y-12)*scale)}
            func box(_ x:CGFloat,_ y:CGFloat,_ w:CGFloat,_ h:CGFloat)->NSRect {
                let origin=point(x,y);return NSRect(origin:origin,size:NSSize(width:w*scale,height:h*scale))
            }
            let path=NSBezierPath()
            path.lineWidth=1.9*scale;path.lineCapStyle = .round;path.lineJoinStyle = .round
            func move(_ x:CGFloat,_ y:CGFloat){path.move(to:point(x,y))}
            func line(_ x:CGFloat,_ y:CGFloat){path.line(to:point(x,y))}
            func curve(_ x:CGFloat,_ y:CGFloat,_ a:CGFloat,_ b:CGFloat,_ c:CGFloat,_ e:CGFloat){
                path.curve(to:point(x,y),controlPoint1:point(a,b),controlPoint2:point(c,e))
            }
            func rounded(_ x:CGFloat,_ y:CGFloat,_ w:CGFloat,_ h:CGFloat,_ r:CGFloat){
                path.appendRoundedRect(box(x,y,w,h),xRadius:r*scale,yRadius:r*scale)
            }
            switch glyph {
            case .lock:
                rounded(5,10,14,11,2.4)
                move(8,10);line(8,7);curve(12,3,8,4.7,9.8,3);curve(16,7,14.2,3,16,4.7);line(16,10)
                move(12,14.5);line(12,17)
            case .switcher:
                rounded(7,7,14,13,2.3)
                move(3,15);line(3,5.5);curve(5.5,3,3,4,4,3);line(15,3)
            case .rotate:
                rounded(3,9,17,11,2.3)
                move(9,17);line(13,17)
                move(8,5);curve(18,5,10,1.5,16,1.5);line(20,7)
                move(16,7);line(20,7);line(20,3)
            case .home:
                move(3,11);line(12,3.5);line(21,11)
                move(5.5,9.5);line(5.5,20);line(10,20);line(10,14);line(14,14);line(14,20);line(18.5,20);line(18.5,9.5)
            case .clipboard:
                move(8,5);line(6,5);curve(4,7,4.7,5,4,5.7);line(4,19);curve(6,21,4,20.3,4.7,21);line(18,21);curve(20,19,19.3,21,20,20.3);line(20,7);curve(18,5,20,5.7,19.3,5);line(16,5)
                rounded(8,3,8,5,1.4)
                move(8,12);line(16,12);move(8,16);line(14,16)
            case .audio:
                move(3,9);line(7,9);line(12,5);line(12,19);line(7,15);line(3,15);path.close()
                move(15.5,8);curve(15.5,16,18,10,18,14)
                move(19,5);curve(19,19,23,8,23,16)
            case .performance:
                move(4,18);curve(3,13,3.3,16.5,3,14.8)
                curve(12,4,3,8,7,4);curve(21,13,17,4,21,8)
                curve(20,18,21,14.8,20.7,16.5)
                move(6,13);line(7.5,13);move(12,7);line(12,8.5);move(18,13);line(16.5,13)
                move(12,15);line(16.5,10);move(9,19);line(15,19)
            case .reconnect:
                move(20,9);curve(12,3,18.8,5.3,15.8,3)
                curve(3,12,7,3,3,7);curve(12,21,3,17,7,21)
                curve(20,15,16,21,19,18)
                move(20,3);line(20,9);line(14,9)
            case .capture:
                move(8,6);line(9.5,3.5);line(14.5,3.5);line(16,6);line(19,6)
                curve(21,8,20.1,6,21,6.9);line(21,18)
                curve(19,20,21,19.1,20.1,20);line(5,20)
                curve(3,18,3.9,20,3,19.1);line(3,8)
                curve(5,6,3,6.9,3.9,6);line(8,6);path.close()
                path.appendOval(in:box(8,9,8,8))
            case .captureBusy:
                move(6,3);line(18,3);move(6,21);line(18,21)
                move(8,3);line(8,7);line(16,17);line(16,21)
                move(16,3);line(16,7);line(8,17);line(8,21)
            case .pin,.pinned:
                move(8,3);line(16,3);line(15,9);line(19,14);line(5,14);line(9,9);line(8,3);path.close()
                move(12,14);line(12,21)
                if glyph == .pinned {move(9,6);line(15,6);move(8,11);line(16,11)}
            case .ipa:
                move(12,3);line(21,8);line(21,17);line(12,22);line(3,17);line(3,8);path.close()
                move(3,8);line(12,13);line(21,8)
                move(12,13);line(12,22);move(7.5,5.5);line(16.5,10.5)
            case .manager:
                rounded(3,3,7,7,1.6);rounded(14,3,7,7,1.6)
                rounded(3,14,7,7,1.6);rounded(14,14,7,7,1.6)
            case .update:
                move(12,3);line(12,15);move(7,10);line(12,15);line(17,10)
                move(5,20);line(19,20)
            case .more:
                for x:CGFloat in [5,12,19] {
                    path.appendOval(in:box(x-1.4,10.6,2.8,2.8))
                }
            }
            NSColor.black.setStroke();NSColor.black.setFill()
            if glyph == .more {path.fill()} else {path.stroke()}
            return true
        }
        result.isTemplate=true
        return result
    }
}

private final class MirrorToolButton: MirrorFrameButton {
    private var tracking: NSTrackingArea?
    private var hovering = false, pressing = false
    var accent = false {didSet{if oldValue != accent {needsDisplay=true}}}
    var primary = false {didSet{if oldValue != primary {needsDisplay=true}}}
    var circular = false {didSet{if oldValue != circular {needsDisplay=true}}}
    var headerTile = false {didSet{needsDisplay=true}}
    var dockTile = false {didSet{needsDisplay=true;updateTrackingAreas()}}
    private var dockFeedback:DockFeedback {
        DockFeedback.make(enabled:isEnabled,hovered:hovering,pressed:pressing,selected:accent || primary,primary:primary)
    }
    override var isEnabled:Bool {
        didSet {
            if oldValue != isEnabled {
                if !isEnabled {pressing=false;layer?.removeAnimation(forKey:"dockPress");layer?.removeAnimation(forKey:"chromeFeedback")}
                needsDisplay=true
                window?.invalidateCursorRects(for:self)
            }
        }
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        if dockTile && isEnabled {addCursorRect(bounds,cursor:.pointingHand)}
    }
    #if MIRROR_UI_TESTS
    func testDockFeedback(hovered:Bool,pressed:Bool)->DockFeedback {
        let previous=(hovering,pressing)
        hovering=hovered;pressing=pressed
        defer {hovering=previous.0;pressing=previous.1;needsDisplay=true}
        return dockFeedback
    }
    #endif
    private func feedback(from opacity:Float) {
        guard isEnabled,!NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,let layer=layer else{return}
        let fade=CABasicAnimation(keyPath:"opacity");fade.fromValue=opacity;fade.toValue=1;fade.duration=0.14
        layer.add(fade,forKey:"chromeFeedback")
    }
    func successFeedback(){feedback(from:0.55)}
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = tracking { removeTrackingArea(area) }
        let activity:NSTrackingArea.Options=dockTile ? .activeInActiveApp:.activeInKeyWindow
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, activity, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area); tracking = area
        if dockTile,let window=window {
            hovering=window.isKeyWindow && bounds.contains(convert(window.mouseLocationOutsideOfEventStream,from:nil))
            needsDisplay=true
        }
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true;if isEnabled {feedback(from:dockTile ? 0.93:0.84)} }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
    override func mouseDown(with event:NSEvent) {
        guard isEnabled else{return}
        pressing=true;needsDisplay=true;displayIfNeeded()
        super.mouseDown(with:event)
        pressing=false
        if dockTile,let window=window {
            hovering=window.isKeyWindow && bounds.contains(convert(window.mouseLocationOutsideOfEventStream,from:nil))
        }
        needsDisplay=true;feedback(from:dockTile ? 0.90:0.78)
        if (dockTile || circular),isEnabled,!NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,let layer=layer {
            let bounce=CAKeyframeAnimation(keyPath:"transform.scale")
            bounce.values=[0.92,1.015,1.0];bounce.keyTimes=[0,0.55,1];bounce.duration=0.17
            layer.add(bounce,forKey:"dockPress")
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        if dockTile {
            let state=dockFeedback,tint=(accent || identifier?.rawValue=="home") ? UnimirrorBrand.accent:UnimirrorBrand.glyph
            let rect=bounds.insetBy(dx:1,dy:1)
            if state.fill>0 && rect.width>0 && rect.height>0 {
                let path=circular ? NSBezierPath(ovalIn:rect):NSBezierPath(roundedRect:rect,xRadius:9,yRadius:9)
                tint.withAlphaComponent(state.fill).setFill();path.fill()
                tint.withAlphaComponent(state.outline).setStroke();path.lineWidth=1;path.stroke()
            }
            super.draw(dirtyRect);return
        }
        if identifier?.rawValue=="update" {
            let rect=bounds.insetBy(dx:0.5,dy:0.5)
            UnimirrorBrand.updateFill.withAlphaComponent(isEnabled ? (pressing ? 0.79 : 1):0.57).setFill()
            NSBezierPath(roundedRect:rect,xRadius:rect.height/2,yRadius:rect.height/2).fill()
            super.draw(dirtyRect);return
        }
        // Neutral header controls stay unfilled until hovered or pressed.
        // Only meaningful active states and Update keep an accent background.
        if accent || (!headerTile && primary) || (isEnabled && (hovering || pressing)) {
            let tint=accent ? (identifier?.rawValue=="update" ? UnimirrorBrand.accent:NSColor.controlAccentColor):NSColor.labelColor
            let opacity:CGFloat
            if headerTile {
                opacity=isEnabled ? (pressing ? 0.15 : (hovering ? 0.09 : 0.075)):0.025
            } else {
                opacity=isEnabled ? (pressing ? 0.19 : (hovering ? 0.12 : (primary ? 0.065 : 0.10))):0.035
            }
            tint.withAlphaComponent(opacity).setFill()
            if circular {
                let inset:CGFloat=pressing ? 3:1
                let circle=NSBezierPath(ovalIn:bounds.insetBy(dx:inset,dy:inset))
                circle.fill()
                tint.withAlphaComponent(isEnabled ? (pressing ? 0.6:0.36):0.12).setStroke()
                circle.lineWidth=1;circle.stroke()
            } else {
                let radius:CGFloat=headerTile ? 6:9
                NSBezierPath(roundedRect:bounds.insetBy(dx:1,dy:1),xRadius:radius,yRadius:radius).fill()
            }
        }
        super.draw(dirtyRect)
    }
}

// Own both dock rows in the same adaptive panel. A manual layout prevents
// title/intrinsic size from expanding the existing minimum window.
private final class MirrorDockPanel:MirrorSurface {
    private let buttons:[NSButton],quick:[NSButton]
    init(buttons:[NSButton],quick:[NSButton]){
        self.buttons=buttons;self.quick=quick
        super.init(frame:.zero)
        radius=14;outlined=true;fill=UnimirrorBrand.panel;outline=UnimirrorBrand.outline
        for button in buttons+quick {
            button.translatesAutoresizingMaskIntoConstraints=true;button.autoresizingMask=[]
            (button as? MirrorToolButton)?.dockTile=true
            addSubview(button)
        }
    }
    required init?(coder:NSCoder){fatalError("init(coder:) not supported")}
    override func setFrameSize(_ newSize:NSSize){
        let changed=frame.size != newSize
        super.setFrameSize(newSize)
        if changed {needsLayout=true;needsDisplay=true}
    }
    override func layout(){
        super.layout()
        guard let frames=MirrorWindowLayout.lowerChromeFrames(in:bounds),frames.buttons.count==buttons.count,frames.quick.count==quick.count else{return}
        for (button,rect) in zip(buttons,frames.buttons) {if button.frame != rect {button.frame=rect}}
        for (button,rect) in zip(quick,frames.quick) {if button.frame != rect {button.frame=rect}}
        let title=frames.fullNotificationTitle ? "Notifications":"Alerts"
        if quick[0].title != title {quick[0].title=title;quick[0].setAccessibilityLabel("Notifications")}
    }
    override func draw(_ dirtyRect:NSRect){
        super.draw(dirtyRect)
        if let frames=MirrorWindowLayout.lowerChromeFrames(in:bounds) {
            let row=frames.quick.first!.union(frames.quick.last!).insetBy(dx:-1.5,dy:0)
            UnimirrorBrand.quickStrip.setFill()
            NSBezierPath(roundedRect:row,xRadius:9,yRadius:9).fill()
        }
    }
}

// The host occupies the full window width, with only its height participating
// in dock sizing constraints. The 420pt panel cap is an internal layout
// decision, never a constraint relating the panel to the window's root width.
private final class MirrorDockHost:NSView {
    private let panel:MirrorDockPanel
    init(panel:MirrorDockPanel){
        self.panel=panel
        super.init(frame:.zero)
        panel.translatesAutoresizingMaskIntoConstraints=true
        panel.autoresizingMask=[]
        addSubview(panel)
    }
    required init?(coder:NSCoder){fatalError("init(coder:) not supported")}
    override func setFrameSize(_ newSize:NSSize){
        let changed=frame.size != newSize
        super.setFrameSize(newSize)
        if changed {needsLayout=true}
    }
    override func layout(){
        super.layout()
        guard let frame=MirrorWindowLayout.dockPanelFrame(in:bounds) else{return}
        if panel.frame != frame {panel.frame=frame}
    }
}

// Standby is a separate native view: its rounded corners never mask the video.
private final class MirrorStandbyView:NSView {
    private let symbol=NSImageView()
    private let help=NSButton()
    var onHelp:(()->Void)?
    private let brand=NSTextField(labelWithString:"Unimirror")
    private let headline=NSTextField(labelWithString:"Waiting for iPhone")
    private var detailHint="Connect via USB. Unlock and trust this Mac."
    private let hint=NSTextField(labelWithString:"Connect via USB. Unlock and trust this Mac.")
    override init(frame:NSRect) {
        super.init(frame:frame);wantsLayer=true
        let icon=UnimirrorBrand.icon
        symbol.image=icon ?? NSImage(systemSymbolName:"iphone",accessibilityDescription:"iPhone")?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize:38,weight:.light))
        if icon==nil {symbol.contentTintColor=NSColor.white.withAlphaComponent(0.80)}
        symbol.imageScaling = .scaleProportionallyDown
        brand.font = .systemFont(ofSize:23,weight:.semibold)
        brand.textColor=NSColor.white
        brand.maximumNumberOfLines=1
        for field in [brand,headline,hint] {
            field.alignment = .center;field.lineBreakMode = .byWordWrapping;field.isSelectable=false
            addSubview(field)
        }
        headline.textColor=UnimirrorBrand.standbyText;headline.maximumNumberOfLines=2
        hint.textColor=NSColor.white.withAlphaComponent(0.76);hint.maximumNumberOfLines=3
        help.title="Connection help";help.bezelStyle = .regularSquare;help.isBordered=false;help.wantsLayer=true
        help.layer?.cornerRadius=12
        help.layer?.backgroundColor=NSColor.white.withAlphaComponent(0.07).cgColor
        help.layer?.borderColor=UnimirrorBrand.standbyText.withAlphaComponent(0.37).cgColor
        help.layer?.borderWidth=1
        help.font = .systemFont(ofSize:11,weight:.semibold)
        help.contentTintColor=NSColor.white.withAlphaComponent(0.9)
        help.toolTip="See what to check for the current USB connection"
        help.setAccessibilityLabel("Connection Help")
        help.target=self;help.action=#selector(openHelp(_:))
        addSubview(symbol);addSubview(help)
    }
    required init?(coder:NSCoder){fatalError("init(coder:) not supported")}
    @objc private func openHelp(_ sender:Any?){onHelp?()}
    func update(title:String,subtitle:String,detail:String){
        let changed=headline.stringValue != title || detailHint != subtitle
        if changed {headline.stringValue=title;detailHint=subtitle;needsLayout=true}
        if toolTip != detail {toolTip=detail;headline.toolTip=detail;hint.toolTip=detail}
    }
    override func layout(){
        super.layout()
        // Compact text at minimum window size and in landscape. All frames
        // remain inside this screen rather than spanning the whole window.
        let compact=bounds.width<148 || bounds.height<170
        let width=max(0,min(248,bounds.width-20))
        let showBrand=width>=116 && bounds.height>=230
        let icon:CGFloat=showBrand ? 76:(compact ? 28:44)
        let titleH:CGFloat=compact ? 32:38,hintH:CGFloat=44
        let iconSize=max(0,min(icon,min(bounds.width,bounds.height)))
        let brandH:CGFloat=showBrand ? 28:0
        headline.font = .systemFont(ofSize:compact ? 12:15,weight:.semibold)
        hint.font = .systemFont(ofSize:compact ? 10:11)
        hint.stringValue=compact && headline.stringValue=="Connecting" ? "Unlock your iPhone to continue.":detailHint
        let brandSpace=showBrand ? brandH+8:0
        let showText=bounds.height>=iconSize+brandSpace+titleH+12 && width>=54
        let showHint=showText && bounds.height>=iconSize+brandSpace+titleH+hintH+22
        let showHelp=showHint && width>=132 && bounds.height>=iconSize+brandSpace+titleH+hintH+52
        brand.isHidden = !showBrand;headline.isHidden = !showText;hint.isHidden = !showHint;help.isHidden = !showHelp
        let height=iconSize+brandSpace+(showText ? titleH+6:0)+(showHint ? hintH+4:0)+(showHelp ? 28:0)
        var top=bounds.midY+height/2
        symbol.frame=CGRect(x:bounds.midX-iconSize/2,y:top-iconSize,width:iconSize,height:iconSize)
        top-=iconSize
        if showBrand {
            top-=8;brand.frame=CGRect(x:bounds.midX-width/2,y:top-brandH,width:width,height:brandH);top-=brandH
        }else{brand.frame = .zero}
        top-=6
        headline.frame=showText ? CGRect(x:bounds.midX-width/2,y:top-titleH,width:width,height:titleH):.zero
        top-=titleH+4
        hint.frame=showHint ? CGRect(x:bounds.midX-width/2,y:top-hintH,width:width,height:hintH):.zero
        let helpWidth=min(148,width)
        help.frame=showHelp ? CGRect(x:bounds.midX-helpWidth/2,y:top-hintH-28,width:helpWidth,height:24):.zero
    }
    #if MIRROR_UI_TESTS
    var helpVisible:Bool {!help.isHidden}
    func activateHelpForTest(){help.performClick(nil)}
    var contentFits:Bool {subviews.filter{!$0.isHidden}.allSatisfy{bounds.insetBy(dx:-0.5,dy:-0.5).contains($0.frame)}}
    #endif
}

// The shell is decorative and sits BEHIND the full input canvas. Only the
// standby surface is rounded; live HEVC keeps all four source-image corners.
private final class MirrorPhoneStage:NSView {
    let phone:PhoneView
    let shell=NSView(frame:.zero)
    let standby=MirrorStandbyView(frame:.zero)
    let standbyBackground=MirrorSurface(frame:.zero)
    private(set) var screenRect=CGRect.zero
    init(phone:PhoneView){
        self.phone=phone
        super.init(frame:.zero);wantsLayer=true
        shell.wantsLayer=true;shell.layer?.cornerRadius=4;shell.layer?.cornerCurve = .continuous
        shell.layer?.borderWidth=0.5;shell.layer?.masksToBounds=false
        shell.layer?.shadowOpacity=0
        phone.autoresizingMask=[.width,.height]
        standbyBackground.radius=13;standbyBackground.outlined=false;standbyBackground.fill=UnimirrorBrand.standby
        addSubview(shell);addSubview(phone);addSubview(standbyBackground);addSubview(standby)
        refreshAppearance()
    }
    required init?(coder:NSCoder){fatalError("init(coder:) not supported")}
    private func refreshAppearance(){
        effectiveAppearance.performAsCurrentDrawingAppearance {
            shell.layer?.backgroundColor=NSColor.controlBackgroundColor.cgColor
            shell.layer?.borderColor=NSColor.separatorColor.cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance(){super.viewDidChangeEffectiveAppearance();refreshAppearance()}
    override func viewDidMoveToWindow(){super.viewDidMoveToWindow();refreshAppearance()}
    func updateGeometry(_ value:VideoGeometry){phone.geometry=value;needsLayout=true}
    func setLive(_ live:Bool,title:String,subtitle:String,detail:String){
        // Switching the overlay does not resize the screen or interrupt decoding.
        phone.showsVideo=live;standby.isHidden=live;standbyBackground.isHidden=live
        if !live {standby.update(title:title,subtitle:subtitle,detail:detail)}
    }
    override func layout(){
        super.layout()
        let g=phone.geometry
        screenRect=PhoneStageLayout.screen(in:bounds,size:g.map{CGSize(width:$0.contentW,height:$0.contentH)} ?? PhoneStageLayout.defaultSize,rotation:g?.rotation ?? 0)
        CATransaction.begin();CATransaction.setDisableActions(true)
        shell.frame=PhoneStageLayout.shell(for:screenRect)
        phone.frame=bounds;phone.needsLayout=true
        standbyBackground.frame=bounds
        standby.frame=screenRect;standby.needsLayout=true
        CATransaction.commit()
    }
}

@MainActor final class MirrorController:NSObject,NSApplicationDelegate,NSWindowDelegate,NSMenuItemValidation,NSMenuDelegate,UNUserNotificationCenterDelegate {
    private var window:NSWindow!, phone:PhoneView!
    private var statusDot:NSView!
    private var statusChip:MirrorStatusChip!
    private var phoneStage:MirrorPhoneStage!
    private var statusLabel:NSTextField!, statsLabel:NSTextField!, clipLabel:NSTextField!
    private var pinButton:NSButton!, clipboardButton:NSButton!, updateButton:NSButton!
    private var captureButton:MirrorToolButton!, rotateButton:NSButton!, managerButton:NSButton!,ipaButton:NSButton!
    private var captureTask:URLSessionDataTask?, captureBusy=false, captureEpoch=0
    private var lastScreenshot:URL?
    private var updater:ReleaseUpdater?
    private var deviceManager:DeviceManager?
    private var expiryTimer:Timer?, lastExpiryCheck=0.0
    private var statusItem:NSStatusItem?
    private var expiryCheckRunning=false
    private var expiryCheckedAt:Date?
    private var expirySummary="No profile check yet"
    private var renewalSummary:String?
    private var didStartBridge=false
    private var showingUSBRecovery=false
    private let backgroundKey="iPhoneMirror.backgroundRenewal.v1"
    private let startHiddenKey="iPhoneMirror.startHidden.v1"
    private var backgroundRenewal:Bool {UserDefaults.standard.bool(forKey:backgroundKey)}
    private var startHidden:Bool {backgroundRenewal && UserDefaults.standard.bool(forKey:startHiddenKey)}
    private var canCheckProfiles:Bool {
        !closing && !recording && !recordingStopping
        && !phone.playingTouches && !phone.recordingTouches && window.attachedSheet==nil
        && NSApp.modalWindow==nil && updater?.isCheckingOrInstalling != true
    }
    private var canPollRenewal:Bool {canCheckProfiles && ((connected && window.isVisible) || backgroundRenewal)}
    private var expiryAlerts:Bool {UserDefaults.standard.bool(forKey:"iPhoneMirror.expiryAlerts.v1")}
    private let renewalAlertsKey="iPhoneMirror.renewalAlerts.v1"
    private var renewalAlerts:Bool {UserDefaults.standard.object(forKey:renewalAlertsKey) as? Bool ?? true}
    private let renewalFailureAlertsKey="iPhoneMirror.renewalFailureAlerts.v1"
    private var renewalFailureAlerts:Bool {UserDefaults.standard.object(forKey:renewalFailureAlertsKey) as? Bool ?? true}
    private var miniMode=false, showLiveStats=false
    private var windowLandscape=false,portraitFrame:NSRect?
    private var portraitAutosaveName:String?
    private var appSwitcherButton:NSButton!,ramButton:MirrorToolButton!
    private let smartPerformanceKey="iPhoneMirror.smartPerformance.v1"
    private var smartPerformance=UserDefaults.standard.object(forKey:"iPhoneMirror.smartPerformance.v1") as? Bool ?? UserDefaults.standard.object(forKey:"iPhoneMirror.autoMemoryMonitor.v1") as? Bool ?? true
    private var recording=false, recordingStopping=false, pendingRecordingQuit=false
    private var lastRecording:URL?
    private let shortcutNames=["Home","Lock","Rotate Right","Screenshot","Screen Recording","App Manager"]
    private var shortcutItems=[NSMenuItem]()
    private let shortcutPreference="iPhoneMirror.shortcuts.v1"
    private var nativeAudio:NativeAudio?, audioEpoch=0,lowLatencyMode=false
    private var chromeViews=[NSView](), normalStageConstraints=[NSLayoutConstraint](), miniStageConstraints=[NSLayoutConstraint]()
    private struct SetupStatus:Decodable {let state:String;let message:String;let port:Int?;let session:String?;let phase:String?}
    private var diagnosticTimeline=StreamDiagnosticTimeline()
    private var connectionHelpState=ConnectionHelpState(title:"Waiting for iPhone")
    private var setupDirectory:URL?, setupTimer:Timer?, lastSetup:SetupStatus?
    private var restartRequested=false,restartImmediate=false
    private var bridgeRecovery=USBRecoveryBudget(),restartWork:DispatchWorkItem?
    private var bridgeEmbedded=false,bridgeWarmMode=false,legacyFallback=false,restartManual=false
    private var expectedUSBTarget:String?,activeSession:String?,warmLossSession:String?
    private var warmLossAt:TimeInterval?,warmAckAt:TimeInterval?,warmStartAt:TimeInterval?,clientGeneration=0,holdLastFrame=false
    private var reconnectStartAt:TimeInterval?,lastReconnectMs:Double?
    private var streamRecoveryCount=0,bridgeRestartCount=0,lastRecoveryReason="None"
    private var liveActivity:NSObjectProtocol?
    private var inputHandshakeTask:URLSessionDataTask?,inputHandshakeEpoch=0
    private var controlButtons=[NSButton]()
    private var chromeButtons=[NSButton]()
    private var dockButtons=[NSButton](),quickButtons=[NSButton]()
    private var systemActionBusy=false,systemActionEpoch=0
    private var api:NativeAPI!, stream:NativeStream!, pump:InputPump!, clipboard:ClipboardSync!
    private var bridge:Process?, bridgeGeneration=0, closing=false, connected=false
    private var logURL:URL?, logHandle:FileHandle?
    private var stats:StreamStats?, hidWait=0.0,hidAck=0.0,hidQ=0
    private var token=""
    private var clipboardEnabled=UserDefaults.standard.object(forKey:"ClipboardAutoSyncV2") as? Bool ?? true
    func applicationDidFinishLaunching(_ notification:Notification) {
        NSApp.setActivationPolicy(.regular)
        UNUserNotificationCenter.current().delegate=self
        if let icon=UnimirrorBrand.icon {NSApp.applicationIconImage=icon}
        makeMenu();makeWindow(present:!startHidden,restoreFrame:true)
        makeStatusItem()
        // Do this before USB or automatic renewal starts. The relaunched
        // canonical bundle inherits the update acknowledgement arguments.
        if UnimirrorBrand.beginMigration() {NSApp.terminate(nil);return}
        if !startHidden {showMainWindow(nil)}
        DispatchQueue.main.async {self.acknowledgeUpdateLaunch();self.pollExpiryAlerts()}
        let timer=Timer(timeInterval:60,repeats:true){[weak self] _ in DispatchQueue.main.async {self?.pollExpiryAlerts()}}
        expiryTimer=timer;RunLoop.main.add(timer,forMode:.common)
    }
    private func makeStatusItem(){
        let item=NSStatusBar.system.statusItem(withLength:NSStatusItem.squareLength)
        if let button=item.button {
            let image=NSImage(systemSymbolName:"iphone",accessibilityDescription:"Unimirror")
            image?.isTemplate=true
            button.image=image
            if image==nil {button.title="U"}
            button.toolTip="Unimirror"
        }
        item.menu=makeStatusMenu()
        statusItem=item
    }
    private func makeStatusMenu()->NSMenu {
        let menu=NSMenu(title:"Unimirror")
        menu.addItem(actionItem("Open Unimirror",#selector(showMainWindow(_:))))
        menu.addItem(.separator())
        for tag in 1...4 {
            let row=NSMenuItem(title:"",action:nil,keyEquivalent:"")
            row.tag=tag;row.isEnabled=false;menu.addItem(row)
        }
        menu.addItem(actionItem("Check Profiles Now",#selector(checkProfilesNow(_:))))
        menu.addItem(actionItem("Open App Manager…",#selector(showManagerFromStatusMenu(_:))))
        menu.addItem(actionItem("Renewal History…",#selector(showHistoryFromStatusMenu(_:))))
        menu.addItem(.separator())
        menu.addItem(actionItem("Keep Auto Renew Running in Background",#selector(toggleBackgroundRenewal(_:))))
        menu.addItem(actionItem("Start with Main Window Hidden",#selector(toggleStartHidden(_:))))
        menu.addItem(actionItem("Launch at Login",#selector(toggleLaunchAtLogin(_:))))
        menu.addItem(.separator())
        menu.addItem(actionItem("Check for Updates…",#selector(checkUpdateFromStatusMenu(_:))))
        let quit=NSMenuItem(title:"Quit Unimirror",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"")
        quit.target=NSApp;menu.addItem(quit)
        menu.delegate=self
        return menu
    }
    func menuNeedsUpdate(_ menu:NSMenu) {
        let mode: String
        if !DeviceManager.hasAutoRenew {mode="Auto Renew · no apps enrolled"}
        else {mode=backgroundRenewal ? "Auto Renew · background on" : "Auto Renew · background off"}
        let freshness=expiryCheckedAt.map{"Last checked "+$0.formatted(date:.abbreviated,time:.shortened)}
        let rows=[mode,expiryCheckRunning ? "Checking iPhone profiles…" : expirySummary,freshness ?? "",renewalSummary ?? ""]
        for (index,value) in rows.enumerated() {
            guard let row=menu.item(withTag:index+1) else{continue}
            row.title=value;row.isHidden=value.isEmpty
            row.attributedTitle=NSAttributedString(string:value,attributes:[
                .font:NSFont.systemFont(ofSize:index==0 ? 13:11,weight:index==0 ? .semibold:.regular),
                .foregroundColor:index==0 ? NSColor.labelColor:NSColor.secondaryLabelColor
            ])
        }
    }
    @objc private func showManagerFromStatusMenu(_ sender:Any?){
        showMainWindow(sender);showDeviceManager(sender)
    }
    @objc private func checkProfilesNow(_ sender:Any?){checkProfiles(manual:true)}
    private func profileCheckMessage(_ error:String?)->String {
        let lower=error?.lowercased() ?? ""
        if lower.contains("found 0") {return "No USB iPhone · connect and unlock it"}
        if lower.contains("connect and trust exactly one") {return "More than one USB iPhone · connect just one"}
        if lower.contains("pair") || lower.contains("password") || lower.contains("locked") || lower.contains("lockdown") {
            return "Cannot read profiles · unlock and trust this Mac"
        }
        return "Could not check profiles · check USB and try again"
    }
    @objc private func showMainWindow(_ sender:Any?){
        guard !closing else{return}
        if !didStartBridge {didStartBridge=true;launchBridge()}
        if window.isMiniaturized {window.deminiaturize(sender)}
        NSApp.activate(ignoringOtherApps:true)
        window.makeKeyAndOrderFront(sender);window.makeFirstResponder(phone)
    }
    @objc private func showHistoryFromStatusMenu(_ sender:Any?){
        showRenewalHistory(sender)
    }
    @objc private func checkUpdateFromStatusMenu(_ sender:Any?){
        showMainWindow(sender);checkUpdate(sender)
    }
    @objc private func toggleBackgroundRenewal(_ sender:Any?){
        UserDefaults.standard.set(!backgroundRenewal,forKey:backgroundKey)
        if backgroundRenewal {lastExpiryCheck=0;pollExpiryAlerts()}
    }
    @objc private func toggleStartHidden(_ sender:Any?){
        guard backgroundRenewal else{return}
        UserDefaults.standard.set(!startHidden,forKey:startHiddenKey)
    }
    @objc private func toggleLaunchAtLogin(_ sender:Any?){
        let service=SMAppService.mainApp
        do {
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default: try service.register()
            }
        } catch {
            NSApp.activate(ignoringOtherApps:true)
            let alert=NSAlert()
            alert.messageText="Could not change Launch at Login"
            alert.informativeText=error.localizedDescription
            alert.addButton(withTitle:"OK");alert.runModal()
        }
    }
    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows:Bool)->Bool {
        if !hasVisibleWindows {showMainWindow(nil);return false}
        return true
    }
    private func acknowledgeUpdateLaunch() {
        let args=ProcessInfo.processInfo.arguments
        guard let i=args.firstIndex(of:"--unimirror-update-ack"),args.indices.contains(i+1) else{return}
        let marker=URL(fileURLWithPath:args[i+1]).standardizedFileURL,stage=marker.deletingLastPathComponent()
        let parent=Bundle.main.bundleURL.standardizedFileURL.deletingLastPathComponent()
        let fm=FileManager.default
        guard marker.lastPathComponent=="launch.ready",stage.lastPathComponent.hasPrefix(".iPhoneMirror-update-"),
              stage.deletingLastPathComponent().resolvingSymlinksInPath().path==parent.resolvingSymlinksInPath().path,
              stage.resolvingSymlinksInPath().path==stage.path,
              fm.fileExists(atPath:stage.appendingPathComponent("previous.app").path),
              !fm.fileExists(atPath:marker.path) else{return}
        // This confirms native UI startup only, not USB connectivity or app signing.
        do {
            try Data("ready\n".utf8).write(to:marker,options:.withoutOverwriting)
            let active=Bundle.main.bundleURL
            Task.detached(priority:.utility){UpdateRecovery.capture(active:active,stage:stage)}
        } catch {return}
    }
    private func makeMenu() {
        let main=NSMenu();let appItem=NSMenuItem();main.addItem(appItem)
        let appMenu=NSMenu(title:"Unimirror")
        appMenu.addItem(NSMenuItem(title:"About Unimirror",action:#selector(NSApplication.orderFrontStandardAboutPanel(_:)),keyEquivalent:""))
        let update=NSMenuItem(title:"Check for Updates…",action:#selector(checkUpdate(_:)),keyEquivalent:"");update.target=self;appMenu.addItem(update)
        appMenu.addItem(actionItem("Update Recovery…",#selector(showUpdateRecovery(_:))))
        appMenu.addItem(actionItem("Keyboard Shortcuts…",#selector(editShortcuts(_:))))
        appMenu.addItem(actionItem("Keep Auto Renew Running in Background",#selector(toggleBackgroundRenewal(_:))))
        appMenu.addItem(actionItem("Start with Main Window Hidden",#selector(toggleStartHidden(_:))))
        appMenu.addItem(actionItem("Launch at Login",#selector(toggleLaunchAtLogin(_:))))
        appMenu.addItem(.separator());appMenu.addItem(NSMenuItem(title:"Quit Unimirror",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q"));appItem.submenu=appMenu
        let editItem=NSMenuItem();main.addItem(editItem);let edit=NSMenu(title:"Edit")
        edit.addItem(NSMenuItem(title:"Cut",action:#selector(NSText.cut(_:)),keyEquivalent:"x"))
        edit.addItem(NSMenuItem(title:"Copy",action:#selector(NSText.copy(_:)),keyEquivalent:"c"))
        edit.addItem(NSMenuItem(title:"Paste",action:#selector(NSText.paste(_:)),keyEquivalent:"v"))
        edit.addItem(NSMenuItem(title:"Select All",action:#selector(NSText.selectAll(_:)),keyEquivalent:"a"));editItem.submenu=edit
        let viewItem=NSMenuItem();main.addItem(viewItem);let viewMenu=NSMenu(title:"View")
        let full=NSMenuItem(title:"Toggle Full Screen",action:#selector(NSWindow.toggleFullScreen(_:)),keyEquivalent:"f");full.keyEquivalentModifierMask=[.command,.control];viewMenu.addItem(full);viewItem.submenu=viewMenu
        viewMenu.addItem(actionItem("Allow Window Resizing",#selector(toggleWindowResizing(_:))))
        viewMenu.addItem(actionItem("Mini Mode",#selector(toggleMiniMode(_:))))
        viewMenu.addItem(actionItem("Live Performance Stats",#selector(toggleLiveStats(_:))))
        viewMenu.addItem(actionItem("Low Latency Mode",#selector(toggleLowLatency(_:))))
        viewMenu.addItem(actionItem("Play iPhone Audio on Mac",#selector(toggleNativeAudio(_:))))
        let fit=NSMenuItem(title:"Fit Window to iPhone",action:#selector(fitWindow(_:)),keyEquivalent:"");fit.target=self;viewMenu.addItem(fit)
        viewMenu.addItem(actionItem("Keep Window on Top",#selector(togglePin(_:))))
        viewMenu.addItem(actionItem("Reconnect",#selector(reconnect(_:))))
        viewMenu.addItem(.separator())
        let capture=actionItem("Capture iPhone Screenshot",#selector(captureScreenshot(_:)))
        viewMenu.addItem(actionItem(capture.title,#selector(captureScreenshot(_:))))
        viewMenu.addItem(actionItem("Copy Last Screenshot",#selector(copyScreenshot(_:))))
        viewMenu.addItem(actionItem("Show Last Screenshot in Finder",#selector(revealScreenshot(_:))))
        viewMenu.addItem(actionItem("Edit Last Screenshot in Preview",#selector(editScreenshot(_:))))
        let record=actionItem("Start Screen Recording",#selector(toggleRecording(_:)))
        viewMenu.addItem(actionItem(record.title,#selector(toggleRecording(_:))))
        viewMenu.addItem(actionItem("Show Last Recording in Finder",#selector(revealRecording(_:))))
        viewMenu.addItem(actionItem("Open Screenshots Folder",#selector(openScreenshots(_:))))
        viewMenu.addItem(.separator())
        let diagnostics=NSMenuItem(title:"Stream Diagnostics…",action:#selector(showDiagnostics(_:)),keyEquivalent:"");diagnostics.target=self;viewMenu.addItem(diagnostics)
        let logs=NSMenuItem(title:"Open Bridge Log",action:#selector(showLog(_:)),keyEquivalent:"");logs.target=self;viewMenu.addItem(logs)
        let deviceItem=NSMenuItem();main.addItem(deviceItem)
        let deviceMenu=NSMenu(title:"Device")
        let manager=actionItem("App Manager…",#selector(showDeviceManager(_:)))
        deviceMenu.addItem(actionItem(manager.title,#selector(showDeviceManager(_:))))
        let installer=actionItem("IPA Installer…",#selector(showIPAInstaller(_:)));installer.keyEquivalent="i";installer.keyEquivalentModifierMask=[.command,.shift];deviceMenu.addItem(installer)
        let home=actionItem("Home",#selector(shortcutHome(_:))),lock=actionItem("Lock",#selector(shortcutLock(_:))),rotate=actionItem("Rotate Right",#selector(rotateRight(_:)))
        for item in [home,lock,rotate] {deviceMenu.addItem(actionItem(item.title,item.action!))}
        deviceMenu.addItem(.separator())
        for item in systemMenuItems(){deviceMenu.addItem(item)}
        deviceMenu.addItem(.separator())
        deviceMenu.addItem(actionItem("Record Touch Gestures",#selector(toggleTouchRecording(_:))))
        deviceMenu.addItem(actionItem("Play Recorded Touch Gestures…",#selector(playTouchMacro(_:))))
        deviceMenu.addItem(actionItem("Stop Touch Playback",#selector(stopTouchMacro(_:))))
        deviceMenu.addItem(actionItem("IPA Expiry Notifications",#selector(toggleExpiryAlerts(_:))))
        deviceMenu.addItem(actionItem("IPA Renewal Success Notifications",#selector(toggleRenewalAlerts(_:))))
        deviceMenu.addItem(actionItem("Auto Renew Failure Notifications",#selector(toggleRenewalFailureAlerts(_:))))
        deviceMenu.addItem(actionItem("Auto Renew Settings…",#selector(showAutoRenewSettings(_:))))
        deviceMenu.addItem(actionItem("Renewal History…",#selector(showRenewalHistory(_:))))
        deviceMenu.addItem(actionItem("Connection Help…",#selector(showConnectionHelp(_:))))
        deviceMenu.addItem(actionItem("Prepare / Reconnect iPhone",#selector(reconnect(_:))))
        deviceMenu.addItem(.separator())
        for item in audioMenuItems()+[siriMenuItem()] {deviceMenu.addItem(item)}
        deviceItem.submenu=deviceMenu
        let shortcutsItem=NSMenuItem()
        let shortcutsMenu=NSMenu(title:"Shortcuts")
        shortcutItems=[home,lock,rotate,capture,record,manager]
        for item in shortcutItems {shortcutsMenu.addItem(item)}
        shortcutsMenu.addItem(.separator())
        shortcutsMenu.addItem(actionItem("Customize Shortcuts…",#selector(editShortcuts(_:))))
        shortcutsItem.submenu=shortcutsMenu;main.addItem(shortcutsItem)
        NSApp.mainMenu=main
        applyShortcuts(UserDefaults.standard.stringArray(forKey:shortcutPreference) ?? [])
    }
    private func label(_ text:String, size:CGFloat=11,mono:Bool=false)->NSTextField {
        let l=NSTextField(labelWithString:text);l.font=mono ? .monospacedSystemFont(ofSize:size,weight:.regular):.systemFont(ofSize:size)
        l.textColor = .secondaryLabelColor;l.lineBreakMode = .byTruncatingTail;l.maximumNumberOfLines=1;return l
    }
    // Native symbols share one optical scale; retain a known symbol on older systems.
    private func toolImage(_ symbol:String,_ title:String,fallback:String?=nil,pointSize:CGFloat=14)->NSImage? {
        let image=NSImage(systemSymbolName:symbol,accessibilityDescription:title)
            ?? fallback.flatMap{NSImage(systemSymbolName:$0,accessibilityDescription:title)}
        return image.flatMap{$0.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize:pointSize,weight:.medium,scale:.medium)) ?? $0}
    }
    private func iconButton(_ title:String,_ symbol:String,_ action:Selector,_ id:String="",size:CGFloat=28,fallback:String?=nil,glyphSize:CGFloat=18,manualLayout:Bool=false)->MirrorToolButton {
        let b=MirrorToolButton(title:"",target:self,action:action)
        b.isBordered=false;b.bezelStyle = .regularSquare;b.controlSize = .regular;b.wantsLayer=true
        b.refusesFirstResponder=true;b.setButtonType(.momentaryChange)
        b.identifier=NSUserInterfaceItemIdentifier(id);b.toolTip=title
        b.setAccessibilityLabel(title)
        if let image=MirrorDockGlyph(rawValue:id)?.image(size:glyphSize) ?? toolImage(symbol,title,fallback:fallback) {
            b.image=image
            b.imagePosition = .imageOnly
        } else {b.title=String(title.prefix(1))}
        b.contentTintColor = UnimirrorBrand.glyph
        b.translatesAutoresizingMaskIntoConstraints=manualLayout
        if manualLayout {
            b.frame=NSRect(x:0,y:0,width:size,height:size)
        } else {
            NSLayoutConstraint.activate([b.widthAnchor.constraint(equalToConstant:size),b.heightAnchor.constraint(equalToConstant:size)])
        }
        return b
    }
    private func quickButton(_ title:String,_ symbol:String,_ action:Selector,_ id:String,_ tip:String)->NSButton {
        let b=MirrorToolButton(title:title,target:self,action:action)
        b.isBordered=false;b.bezelStyle = .regularSquare;b.controlSize = .small;b.wantsLayer=true
        b.refusesFirstResponder=true;b.setButtonType(.momentaryChange)
        b.font = .systemFont(ofSize:11,weight:.medium);b.contentTintColor = UnimirrorBrand.glyph
        b.image=toolImage(symbol,title,fallback:"gearshape",pointSize:16);b.imagePosition = .imageLeading
        b.imageHugsTitle=true;b.alignment = .center
        b.identifier=NSUserInterfaceItemIdentifier(id);b.toolTip=tip;b.setAccessibilityLabel(title)
        b.translatesAutoresizingMaskIntoConstraints=true
        return b
    }
    private func control(_ title:String,_ id:String,_ symbol:String)->NSButton {
        let b=iconButton(title,symbol,#selector(hardware(_:)),id,size:MirrorWindowLayout.dockMaximumButtonSize,glyphSize:MirrorWindowLayout.dockGlyphSize,manualLayout:true);controlButtons.append(b);return b
    }
    private func dockSeparator()->NSView {
        let line=NSBox();line.boxType = .separator;line.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([line.widthAnchor.constraint(equalToConstant:1),line.heightAnchor.constraint(equalToConstant:16)])
        return line
    }
    private func showDeviceOperationWait() {
        setStatus("Waiting for the device operation before reconnecting…",help:.deviceBusy)
    }
    private func setStatus(_ text:String,ready:Bool=false,help:ConnectionHelpState?=nil) {
        let lower=text.lowercased()
        let title:String
        if ready {title="Connected"}
        else if help == .deviceBusy {title="Device busy"}
        else if lower.contains("developer mode required") {title="Developer Mode required"}
        else if lower.contains("developer disk image setup failed") || lower.contains("developer disk image setup timed out") {title="Setup required"}
        else if lower.contains("preparing developer services") {title="Preparing iPhone"}
        else if lower.contains("reconnect") || lower.contains("restart") {title="Reconnecting"}
        else if lower.contains("keyframe") || lower.contains("retrying") || lower.contains("recovering") {title="Recovering"}
        else if lower.contains("waiting") {title="Waiting for iPhone"}
        else if lower.contains("paused") {title="Paused"}
        else if lower.contains("connect") || lower.contains("starting") {title="Connecting"}
        else {title="Connection issue"}
        let compactTitles=["Connected":"Ready","Developer Mode required":"Setup","Setup required":"Setup","Preparing iPhone":"Setup","Reconnecting":"Retrying","Recovering":"Recover","Waiting for iPhone":"Waiting","Paused":"Paused","Device busy":"Busy","Connecting":"Linking","Connection issue":"Issue"]
        statusLabel.stringValue=compactTitles[title] ?? title
        statusLabel.toolTip=text;statusDot.toolTip=text
        statusChip.toolTip=text;statusChip.setAccessibilityLabel("Connection status: "+text)
        let tint:NSColor=ready ? .systemGreen : (title=="Waiting for iPhone" ? .secondaryLabelColor : .systemOrange)
        statusDot.layer?.backgroundColor=tint.cgColor
        statusChip.fill=tint.withAlphaComponent(ready ? 0.12:0.10);statusChip.needsDisplay=true
        let hint:String
        switch title {
        case "Waiting for iPhone":hint="Connect via USB. Unlock and trust this Mac."
        case "Developer Mode required":hint="Enable Developer Mode, then reconnect."
        case "Preparing iPhone":hint="Setting up developer services…"
        case "Reconnecting", "Recovering":hint="Restoring the USB connection…"
        case "Device busy":hint="Keep your iPhone connected while the current operation finishes."
        case "Paused":hint="Unlock your iPhone to resume."
        case "Connecting":hint="Unlock your iPhone and follow any prompts."
        default:hint="Open Connection Help for the next step."
        }
        if ready || title=="Setup required" || title=="Developer Mode required" {holdLastFrame=false}
        if holdLastFrame && !ready {
            showingUSBRecovery=true
            setClipStatus(help == .deviceBusy ? "USB interrupted · waiting for device operation" : "USB interrupted · reconnecting automatically")
        }else if showingUSBRecovery {
            showingUSBRecovery=false
            setClipStatus(ready ? (clipboardEnabled ? "Clipboard sync on · ⌘C / ⌘V" : "Clipboard sync off") : hint)
        }
        connectionHelpState=help ?? ConnectionHelpState(title:title,heldPreview:holdLastFrame)
        phoneStage.setLive(ready || holdLastFrame,title:title,subtitle:hint,detail:text)
    }
    private func setClipStatus(_ text:String) {
        let activePrefix=recording ? "● REC · ":(phone?.recordingTouches==true ? "● Touch REC · ":"")
        clipLabel.stringValue=activePrefix+text;clipLabel.toolTip=text
    }
    private func makeWindow(present: Bool = true, restoreFrame: Bool = false) {
        // Compact portrait window; preserve the phone's native aspect within it.
        let visible=NSScreen.main?.visibleFrame.size ?? NSSize(width:900,height:900)
        let size=MirrorWindowLayout.preferredSize(visible:visible)
        let w=size.width,h=size.height
        window=NSWindow(contentRect:NSRect(x:0,y:0,width:w,height:h),styleMask:[.titled,.closable,.miniaturizable,.resizable,.fullSizeContentView],backing:.buffered,defer:false)
        window.title=UnimirrorBrand.version.isEmpty ? "Unimirror":"Unimirror · v"+UnimirrorBrand.version;window.contentMinSize=MirrorWindowLayout.minimumSize
        // Enable proportional resizing at every launch; the menu can still lock the current size.
        window.collectionBehavior=[.fullScreenPrimary];window.isReleasedWhenClosed=false;window.delegate=self
        // The frame backing extends behind the native title bar; only the
        // outside corners are transparent. Keep all content below the title bar.
        window.isOpaque=false;window.backgroundColor = .clear;window.hasShadow=true
        window.titleVisibility = .visible;window.titlebarAppearsTransparent=true;window.tabbingMode = .disallowed
        let root=MirrorWindowFrame(frame:.zero);window.contentView=root
        let contentTop=(window.contentLayoutGuide as? NSLayoutGuide)?.topAnchor ?? root.topAnchor
        phone=PhoneView(frame:.zero)
        phone.onTouchStatus={[weak self] message in self?.setClipStatus(message)}
        phoneStage=MirrorPhoneStage(phone:phone);phoneStage.translatesAutoresizingMaskIntoConstraints=false
        phoneStage.standby.onHelp={[weak self] in self?.showConnectionHelp(nil)}

        statusDot=NSView();statusDot.wantsLayer=true;statusDot.layer?.cornerRadius=3.5
        statusLabel=label("Connecting",size:11);statusLabel.font = .systemFont(ofSize:11,weight:.medium)
        statusLabel.textColor = .labelColor
        let chip=MirrorStatusChip(dot:statusDot,text:statusLabel)
        statusChip=chip
        chip.translatesAutoresizingMaskIntoConstraints=false
        chip.toolTip="Connecting";chip.setAccessibilityLabel("Connection status: Connecting")
        let retry=iconButton("Reconnect","arrow.clockwise",#selector(reconnect(_:)),"reconnect",size:MirrorWindowLayout.headerButtonSize,glyphSize:MirrorWindowLayout.headerGlyphSize,manualLayout:true)
        let capture=iconButton("Capture screenshot (⌘⇧S)","camera.fill",#selector(captureScreenshot(_:)),"capture",size:MirrorWindowLayout.headerButtonSize,fallback:"camera",glyphSize:MirrorWindowLayout.headerGlyphSize,manualLayout:true)
        capture.primary=true;captureButton=capture
        managerButton=iconButton("App Manager (⌘⇧A)","square.grid.2x2",#selector(showDeviceManager(_:)),"manager",size:MirrorWindowLayout.headerButtonSize,glyphSize:MirrorWindowLayout.headerGlyphSize,manualLayout:true)
        managerButton.contentTintColor = UnimirrorBrand.glyph
        ipaButton=iconButton("IPA Installer (⌘⇧I)","shippingbox",#selector(showIPAInstaller(_:)),"ipa",size:MirrorWindowLayout.headerButtonSize,glyphSize:MirrorWindowLayout.headerGlyphSize,manualLayout:true)
        pinButton=iconButton("Keep window on top","pin",#selector(togglePin(_:)),"pin",size:MirrorWindowLayout.headerButtonSize,glyphSize:MirrorWindowLayout.headerGlyphSize,manualLayout:true)
        for button in [retry,capture,pinButton!,ipaButton!,managerButton!] {
            (button as? MirrorToolButton)?.headerTile=true
        }
        let update=MirrorToolButton(title:"Update",target:self,action:#selector(checkUpdate(_:)))
        update.accent=true;update.headerTile=true;update.wantsLayer=true;update.isBordered=false;update.contentTintColor = .white
        updateButton=update
        updateButton.bezelStyle = .regularSquare;updateButton.controlSize = .small;updateButton.refusesFirstResponder=true
        updateButton.font = .systemFont(ofSize:11,weight:.medium)
        updateButton.image=MirrorDockGlyph.update.image(size:17)
        updateButton.identifier=NSUserInterfaceItemIdentifier("update")
        updateButton.setAccessibilityLabel("Check for updates")
        updateButton.imagePosition = .imageLeading
        // Keep the icon and title centered as a single unit, including while checking/updating.
        updateButton.imageHugsTitle=true;updateButton.alignment = .center
        updateButton.toolTip="Check GitHub for a new version"
        let header=MirrorHeaderView(status:chip,actions:[retry,capture,pinButton,ipaButton,managerButton,updateButton])
        header.translatesAutoresizingMaskIntoConstraints=false
        header.heightAnchor.constraint(equalToConstant:32).isActive=true

        let home=iconButton("Home","house.fill",#selector(hardware(_:)),"home",size:MirrorWindowLayout.dockMaximumButtonSize,fallback:"house",glyphSize:MirrorWindowLayout.dockGlyphSize,manualLayout:true)
        home.primary=true;home.contentTintColor = UnimirrorBrand.accent
        controlButtons.append(home)
        let lock=control("Lock","lock","lock.fill")
        appSwitcherButton=iconButton("App Switcher · swipe app cards up to close","rectangle.on.rectangle",#selector(openAppSwitcher(_:)),"app-switcher",size:MirrorWindowLayout.dockMaximumButtonSize,fallback:"square.stack",glyphSize:MirrorWindowLayout.dockGlyphSize,manualLayout:true)
        controlButtons.append(appSwitcherButton)
        rotateButton=iconButton("Rotate right","iphone.landscape",#selector(rotateRight(_:)),"rotate",size:MirrorWindowLayout.dockMaximumButtonSize,fallback:"rotate.right",glyphSize:MirrorWindowLayout.dockGlyphSize,manualLayout:true)
        clipboardButton=iconButton("Clipboard and Unicode text","doc.on.clipboard",#selector(showClipboardMenu(_:)),"clipboard",size:MirrorWindowLayout.dockMaximumButtonSize,fallback:"clipboard",glyphSize:MirrorWindowLayout.dockGlyphSize,manualLayout:true)
        let audio=iconButton("Sound controls","speaker.wave.2.fill",#selector(showAudioMenu(_:)),"audio",size:MirrorWindowLayout.dockMaximumButtonSize,fallback:"speaker.wave.2",glyphSize:MirrorWindowLayout.dockGlyphSize,manualLayout:true)
        let more=iconButton("More controls and settings","ellipsis",#selector(showMoreMenu(_:)),"more",size:MirrorWindowLayout.dockMaximumButtonSize,fallback:"ellipsis.circle",glyphSize:MirrorWindowLayout.dockGlyphSize,manualLayout:true)
        ramButton=iconButton("Smart Performance","gauge",#selector(toggleSmartPerformance(_:)),"smart-performance",size:MirrorWindowLayout.dockMaximumButtonSize,fallback:"speedometer",glyphSize:MirrorWindowLayout.dockGlyphSize,manualLayout:true)
        controlButtons += [rotateButton,clipboardButton,audio,ramButton]
        dockButtons=[lock,appSwitcherButton,rotateButton,home,clipboardButton,audio,ramButton,more]
        chromeButtons=dockButtons+[retry,capture,pinButton!,ipaButton!,managerButton!,updateButton!]
        let notifications=quickButton("Notifications","bell",#selector(openNotifications(_:)),"notifications","Open iPhone Notification Center")
        let settings=quickButton("Settings","gearshape",#selector(openPhoneSettings(_:)),"settings","Open the iPhone Settings app (not Mac Settings)")
        let network=quickButton("Network","wifi",#selector(openNetwork(_:)),"network","Open Control Center to switch Wi-Fi networks or cellular data")
        quickButtons=[notifications,settings,network];controlButtons += quickButtons;chromeButtons += quickButtons
        let dockPanel=MirrorDockPanel(buttons:dockButtons,quick:quickButtons)
        let dockHost=MirrorDockHost(panel:dockPanel)
        dockHost.translatesAutoresizingMaskIntoConstraints=false
        root.addSubview(header);root.addSubview(phoneStage);root.addSubview(dockHost)
        // Reserve vertical space as before. The host's width follows the root;
        // its manually placed panel cannot pull the root back to 420+16 points.
        let dockHeight=dockHost.heightAnchor.constraint(equalToConstant:MirrorWindowLayout.dockPreferredHeight)
        dockHeight.priority = .defaultHigh
        NSLayoutConstraint.activate([
            dockHeight,
            dockHost.heightAnchor.constraint(greaterThanOrEqualToConstant:MirrorWindowLayout.dockMinimumHeight),
            dockHost.heightAnchor.constraint(lessThanOrEqualToConstant:MirrorWindowLayout.dockPreferredHeight)
        ])
        clipLabel=label(clipboardEnabled ? "Clipboard sync on · ⌘C / ⌘V" : "Clipboard sync off",size:10)
        clipLabel.font = .systemFont(ofSize:10,weight:.medium);clipLabel.alignment = .center
        clipLabel.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        clipLabel.translatesAutoresizingMaskIntoConstraints=false
        // Keep full telemetry in Diagnostics instead of constantly displaying debug numbers.
        statsLabel=label("Waiting for stream…",size:10,mono:true)
        root.addSubview(clipLabel)
        chromeViews=[header,dockHost,clipLabel]
        normalStageConstraints=[
            phoneStage.topAnchor.constraint(equalTo:header.bottomAnchor,constant:4),
            dockHost.topAnchor.constraint(equalTo:phoneStage.bottomAnchor,constant:7)
        ]
        miniStageConstraints=[phoneStage.topAnchor.constraint(equalTo:contentTop,constant:1),phoneStage.bottomAnchor.constraint(equalTo:root.bottomAnchor,constant:-2)]
        NSLayoutConstraint.activate(normalStageConstraints+[
            header.topAnchor.constraint(equalTo:contentTop,constant:2),header.leadingAnchor.constraint(equalTo:root.leadingAnchor,constant:MirrorWindowLayout.headerSidePadding),header.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:-MirrorWindowLayout.headerSidePadding),
            phoneStage.leadingAnchor.constraint(equalTo:root.leadingAnchor,constant:MirrorWindowLayout.stageSidePadding),phoneStage.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:-MirrorWindowLayout.stageSidePadding),
            dockHost.leadingAnchor.constraint(equalTo:root.leadingAnchor),dockHost.trailingAnchor.constraint(equalTo:root.trailingAnchor),
            clipLabel.topAnchor.constraint(equalTo:dockHost.bottomAnchor,constant:1),clipLabel.leadingAnchor.constraint(equalTo:root.leadingAnchor,constant:6),clipLabel.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:-6),clipLabel.bottomAnchor.constraint(equalTo:root.bottomAnchor,constant:-2),
            phoneStage.heightAnchor.constraint(greaterThanOrEqualToConstant:150)
        ])
        setControls(false);setStatus("Starting USB bridge…");window.center()
        if present || restoreFrame {
            // Use the new wider, shorter portrait default once on upgrade.
            // Subsequent launches restore deliberate resizes under this key.
            let frameName="iPhoneMirrorUnified.main.v8"
            _ = window.setFrameUsingName(frameName)
            portraitAutosaveName=frameName
            window.setFrameAutosaveName(frameName)
        }
        lockResizeAspectRatio()
        if present {
            window.makeKeyAndOrderFront(nil);window.makeFirstResponder(phone)
        }
    }
    private func setControls(_ on:Bool) {
        controlButtons.forEach{$0.isEnabled=on}
        if !on {captureEpoch+=1;captureTask?.cancel();captureTask=nil;captureBusy=false;stopNativeAudio();systemActionEpoch+=1;systemActionBusy=false;stats=nil}
        quickButtons.forEach{$0.isEnabled=on && !systemActionBusy}
        appSwitcherButton.isEnabled=on && !systemActionBusy
        ramButton.isEnabled=on && !systemActionBusy
        refreshPerformanceButton()
        deviceManager?.setPerformanceConnection(on ? api:nil)
        refreshCaptureButton(available:on)
    }
    private func refreshCaptureButton(available:Bool) {
        captureButton.isEnabled=available && !captureBusy
        let title=captureBusy ? "Capturing screenshot…":"Capture screenshot (⌘⇧S)"
        captureButton.image=(captureBusy ? MirrorDockGlyph.captureBusy:MirrorDockGlyph.capture).image(size:MirrorWindowLayout.headerGlyphSize)
        captureButton.toolTip=title;captureButton.setAccessibilityLabel(title);captureButton.needsDisplay=true
    }
    private func actionItem(_ title:String,_ action:Selector,tag:String?=nil)->NSMenuItem {
        let item=NSMenuItem(title:title,action:action,keyEquivalent:"");item.target=self;item.representedObject=tag;return item
    }
    private func showMenu(_ items:[NSMenuItem],from sender:NSButton) {
        let menu=NSMenu();menu.autoenablesItems=false
        for item in items {menu.addItem(item)}
        menu.popUp(positioning:nil,at:NSPoint(x:0,y:sender.bounds.midY),in:sender)
    }
    private func hardwareMenuItem(_ title:String,_ id:String,_ symbol:String)->NSMenuItem {
        let item=actionItem(title,#selector(hardwareMenu(_:)),tag:id)
        item.image=toolImage(symbol,title);item.isEnabled=connected
        return item
    }
    private func audioMenuItems()->[NSMenuItem] {
        [hardwareMenuItem("Volume Up","volume-up","speaker.wave.3"),
         hardwareMenuItem("Volume Down","volume-down","speaker.wave.1"),
         hardwareMenuItem("Mute","mute","speaker.slash")]
    }
    private func siriMenuItem()->NSMenuItem {
        hardwareMenuItem("Siri","siri","waveform")
    }
    @objc private func showAudioMenu(_ sender:NSButton) {
        guard connected else{return};let play=actionItem("Play iPhone Audio on Mac",#selector(toggleNativeAudio(_:)));play.state=nativeAudio != nil ? .on:.off;showMenu([play,.separator()]+audioMenuItems(),from:sender)
    }
    @objc private func hardwareMenu(_ sender:NSMenuItem) {
        guard connected,window.attachedSheet==nil,let id=sender.representedObject as? String,
              ["volume-up","volume-down","mute","siri"].contains(id) else{return}
        phone.button(id);window.makeFirstResponder(phone)
    }
    private func systemMenuItems()->[NSMenuItem] {
        let notifications=actionItem("Notification Center",#selector(openNotifications(_:)))
        let settings=actionItem("iPhone Settings",#selector(openPhoneSettings(_:)))
        let network=actionItem("Control Center — Wi-Fi / Mobile Data",#selector(openNetwork(_:)))
        let legacy=actionItem("Control Center — Home-button iPhone",#selector(openLegacyNetwork(_:)))
        let wifi=actionItem("Wi-Fi — full on/off in Settings",#selector(openWiFiSettings(_:)))
        let cellular=actionItem("Cellular — LTE / 5G in Settings",#selector(openCellularSettings(_:)))
        let switcher=actionItem("App Switcher",#selector(openAppSwitcher(_:)))
        let homeSwitcher=actionItem("App Switcher — double Home",#selector(openHomeAppSwitcher(_:)))
        let ram=actionItem("Smart Performance",#selector(toggleSmartPerformance(_:)))
        let items=[notifications,settings,network,legacy,wifi,cellular,switcher,homeSwitcher,ram]
        for item in items {item.isEnabled=validateMenuItem(item)}
        return items
    }
    private func requestSystemAction(_ name:String,successHint:String) {
        guard connected,!systemActionBusy,window.attachedSheet==nil,let pump=pump,pump.ready else{return}
        var payload:[String:Any]=["op":"open-settings"]
        if name == "app-switcher-home" {
            payload=["op":"app-switcher-home"]
        } else if name != "settings" {
            guard let geometry=phone.geometry else{setClipStatus("Wait for iPhone screen orientation");return}
            payload=["op":"system-panel","name":name,"rotation":geometry.deviceRotation ?? geometry.rotation,"touchRotation":geometry.rotation]
        }
        window.makeFirstResponder(phone);phone.cancelInput()
        systemActionBusy=true;systemActionEpoch+=1;let epoch=systemActionEpoch
        quickButtons.forEach{$0.isEnabled=false};appSwitcherButton.isEnabled=false;ramButton.isEnabled=false
        setClipStatus("Sending iPhone shortcut…")
        pump.enqueue(payload,kind:"system"){[weak self] ok in
            guard let self=self,self.systemActionEpoch==epoch else{return}
            self.systemActionBusy=false;self.quickButtons.forEach{$0.isEnabled=self.connected};self.appSwitcherButton.isEnabled=self.connected;self.ramButton.isEnabled=self.connected
            self.refreshPerformanceButton()
            self.setClipStatus(ok ? successHint:"Shortcut unavailable · check iPhone or use the mirrored screen")
        }
    }
    @objc private func openNotifications(_ sender:Any?){requestSystemAction("notifications",successHint:"Notification gesture sent · check iPhone screen")}
    @objc private func openAppSwitcher(_ sender:Any?){requestSystemAction("app-switcher",successHint:"App Switcher gesture sent · check iPhone screen")}
    @objc private func openHomeAppSwitcher(_ sender:Any?){requestSystemAction("app-switcher-home",successHint:"Double Home sent · check iPhone screen")}
    // Local Mac-side maintenance; the dock toggle never sends a device action.
    private func refreshPerformanceButton() {
        guard let button=ramButton else{return}
        let highlighted=smartPerformance && button.isEnabled
        if button.primary != highlighted {button.primary=highlighted;button.needsDisplay=true}
        let state=smartPerformance ? "On":"Off"
        let detail=connected && smartPerformance ? (stats.map{"\($0.queueMode.rawValue) · Buffer trims: \($0.bufferTrims)"} ?? "Waiting for stream statistics"):"Local video queue and unused buffer storage"
        let tip="Smart Performance · "+state+" · "+detail+" · Mac only; does not clear iPhone RAM"
        if button.toolTip != tip {button.toolTip=tip}
        button.setAccessibilityLabel("Smart Performance "+state)
    }
    private func setSmartPerformance(_ enabled:Bool,persist:Bool=true) {
        smartPerformance=enabled
        if persist {UserDefaults.standard.set(enabled,forKey:smartPerformanceKey)}
        stream?.setSmartPerformance(enabled)
        refreshPerformanceButton()
    }
    @objc private func toggleSmartPerformance(_ sender:Any?) {
        guard connected,!systemActionBusy,window.attachedSheet==nil else{return}
        setSmartPerformance(!smartPerformance)
    }
    @objc private func openPhoneSettings(_ sender:Any?){requestSystemAction("settings",successHint:"Settings launch requested · check iPhone screen")}
    @objc private func openNetwork(_ sender:Any?){requestSystemAction("control-center",successHint:"Control Center gesture sent · tap Wi-Fi or Cellular Data; hold Wi-Fi to choose a network")}
    @objc private func openLegacyNetwork(_ sender:Any?){requestSystemAction("control-center-home-button",successHint:"Control Center gesture sent · tap Wi-Fi or Cellular Data")}
    @objc private func openWiFiSettings(_ sender:Any?){requestSystemAction("settings",successHint:"Settings → Wi-Fi → switch off/on or choose a network")}
    @objc private func openCellularSettings(_ sender:Any?){requestSystemAction("settings",successHint:"Settings → Cellular → Cellular Data / Voice & Data (LTE or 5G)")}
    @objc private func showMoreMenu(_ sender:NSButton) {
        let items=[actionItem("Swipe up",#selector(swipeMenu(_:)),tag:"up"),actionItem("Swipe down",#selector(swipeMenu(_:)),tag:"down"),actionItem("Swipe left",#selector(swipeMenu(_:)),tag:"left"),actionItem("Swipe right",#selector(swipeMenu(_:)),tag:"right"),actionItem("Rotate left",#selector(rotateMenu(_:)),tag:"left"),actionItem("Rotate right",#selector(rotateMenu(_:)),tag:"right")]
        items.forEach{$0.isEnabled=connected}
        let pin=actionItem("Keep window on top",#selector(togglePin(_:)));pin.state=window.level == .floating ? .on : .off
        let shot=actionItem("Capture iPhone Screenshot (⌘⇧S)",#selector(captureScreenshot(_:)));shot.isEnabled=connected && !captureBusy
        let copy=actionItem("Copy Last Screenshot",#selector(copyScreenshot(_:)));copy.isEnabled=lastScreenshot != nil
        let reveal=actionItem("Show Last Screenshot in Finder",#selector(revealScreenshot(_:)));reveal.isEnabled=lastScreenshot != nil
        var menuItems:[NSMenuItem]=[actionItem("IPA Installer…",#selector(showIPAInstaller(_:))),actionItem("App Manager…",#selector(showDeviceManager(_:))),shot,copy,reveal,actionItem("Open Screenshots Folder",#selector(openScreenshots(_:))),.separator()]
        menuItems.append(contentsOf:systemMenuItems());menuItems.append(.separator())
        menuItems.append(contentsOf:items.prefix(4));menuItems.append(.separator());menuItems.append(contentsOf:items.suffix(2))
        menuItems += [.separator(),siriMenuItem(),actionItem("Fit Window to iPhone",#selector(fitWindow(_:))),pin,.separator(),actionItem("Stream Diagnostics…",#selector(showDiagnostics(_:))),actionItem("Open Bridge Log",#selector(showLog(_:)))]
        showMenu(menuItems,from:sender)
    }
    @objc private func showClipboardMenu(_ sender:NSButton) {
        guard connected else{return}
        let sync=actionItem("Auto-sync text · Mac ↔ iPhone",#selector(toggleSync(_:)));sync.state=clipboardEnabled ? .on : .off
        sync.toolTip="Sync newly copied text across connected devices, including other Mac apps. Turn off before copying sensitive text."
        showMenu([sync,.separator(),actionItem("Paste from Mac (⌘V)",#selector(pasteText(_:))),actionItem("Type text…",#selector(typeText(_:))),.separator(),actionItem("Push Mac clipboard to iPhone",#selector(pushText(_:))),actionItem("Pull iPhone clipboard to Mac",#selector(pullText(_:)))],from:sender)
    }
    @objc private func toggleMiniMode(_ sender:Any?) {
        guard window.attachedSheet==nil else{return}
        miniMode.toggle()
        if miniMode {NSLayoutConstraint.deactivate(normalStageConstraints);NSLayoutConstraint.activate(miniStageConstraints)}
        else {NSLayoutConstraint.deactivate(miniStageConstraints);NSLayoutConstraint.activate(normalStageConstraints)}
        chromeViews.forEach{$0.isHidden=miniMode};window.contentView?.layoutSubtreeIfNeeded();window.makeFirstResponder(phone)
    }
    private func applyShortcuts(_ values:[String]){
        let defaults=["h","l","o","s","r","a"]
        let keys=(values.count==shortcutNames.count ? ShortcutPolicy.normalized(values):nil) ?? Array(repeating:"",count:shortcutNames.count)
        for i in shortcutItems.indices {
            shortcutItems[i].keyEquivalent=keys[i].isEmpty ? defaults[i]:keys[i]
            shortcutItems[i].keyEquivalentModifierMask=keys[i].isEmpty ? [.command,.shift]:[.command,.option]
        }
    }
    @objc private func editShortcuts(_ sender:Any?){
        guard window.attachedSheet==nil else{return}
        let saved=UserDefaults.standard.stringArray(forKey:shortcutPreference) ?? []
        let keys=saved.count==shortcutNames.count ? saved:Array(repeating:"",count:shortcutNames.count)
        let alert=NSAlert();alert.messageText="Keyboard Shortcuts"
        alert.informativeText="Custom shortcuts use ⌘ + Option + a letter or number. Leave blank to keep the original shortcut. Duplicate keys are not allowed."
        let accessory=NSView(frame:NSRect(x:0,y:0,width:340,height:CGFloat(shortcutNames.count*30)))
        var fields=[NSTextField]()
        for i in shortcutNames.indices {
            let y=CGFloat(shortcutNames.count-i-1)*30
            let title=NSTextField(labelWithString:shortcutNames[i]);title.frame=NSRect(x:0,y:y+4,width:240,height:20);accessory.addSubview(title)
            let field=NSTextField(frame:NSRect(x:254,y:y,width:72,height:24));field.stringValue=keys[i];field.placeholderString="Default";accessory.addSubview(field);fields.append(field)
        }
        alert.accessoryView=accessory;alert.addButton(withTitle:"Save");alert.addButton(withTitle:"Reset Defaults");alert.addButton(withTitle:"Cancel")
        let result=alert.runModal()
        if result == .alertSecondButtonReturn {UserDefaults.standard.removeObject(forKey:shortcutPreference);applyShortcuts([]);return}
        guard result == .alertFirstButtonReturn else{return}
        guard let normalized=ShortcutPolicy.normalized(fields.map{$0.stringValue}) else{setClipStatus("Invalid or duplicate custom shortcut");return}
        UserDefaults.standard.set(normalized,forKey:shortcutPreference);applyShortcuts(normalized);setClipStatus("Keyboard shortcuts saved")
    }
    @objc private func shortcutHome(_ sender:Any?){if connected && window.attachedSheet==nil{phone.button("home");window.makeFirstResponder(phone)}}
    @objc private func shortcutLock(_ sender:Any?){if connected && window.attachedSheet==nil{phone.button("lock");window.makeFirstResponder(phone)}}
    @objc private func toggleTouchRecording(_ sender:Any?){
        guard connected,window.attachedSheet==nil else{return}
        if phone.recordingTouches{phone.finishTouchRecording();return}
        window.makeFirstResponder(phone)
        if !phone.startTouchRecording(){setClipStatus("Cannot record touch gestures right now")}
    }
    @objc private func playTouchMacro(_ sender:Any?){
        guard connected,window.attachedSheet==nil,phone.hasTouchMacro,!phone.recordingTouches,!phone.playingTouches else{return}
        let alert=NSAlert();alert.messageText="Replay recorded gestures?"
        alert.informativeText="Only replay on the same iPhone and screen orientation, with the app in the expected state. Gestures may tap buttons or change data. Any manual input, connection change or loss of focus stops playback."
        alert.addButton(withTitle:"Play Once");alert.addButton(withTitle:"Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else{return}
        window.makeKeyAndOrderFront(nil);window.makeFirstResponder(phone)
        if !phone.playTouchMacro(){setClipStatus("Touch playback is unavailable")}
    }
    @objc private func stopTouchMacro(_ sender:Any?){phone.stopTouchPlayback()}
    @objc private func toggleLowLatency(_ sender:Any?) {
        lowLatencyMode.toggle();stream?.setLowLatency(lowLatencyMode)
        setClipStatus(lowLatencyMode ? "Low latency mode · more aggressive frame recovery":"Balanced video mode")
    }
    private func stopNativeAudio(){
        audioEpoch+=1;nativeAudio?.stop();nativeAudio=nil
    }
    @objc private func toggleNativeAudio(_ sender:Any?) {
        if nativeAudio != nil {stopNativeAudio();setClipStatus("iPhone audio off");return}
        guard connected,let api=api else{return}
        audioEpoch+=1;let epoch=audioEpoch
        let audio=NativeAudio(api:api){[weak self] message in
            guard let self=self,self.audioEpoch==epoch else{return}
            self.stopNativeAudio();self.setClipStatus(message)
        }
        nativeAudio=audio;audio.start();setClipStatus("iPhone audio on")
    }
    @objc private func toggleLiveStats(_ sender:Any?) {
        showLiveStats.toggle()
        if showLiveStats {renderStats()}
        else {setClipStatus(clipboardEnabled ? "Text sync on":"⌘C / ⌘V · Text sync off")}
    }
    @objc private func toggleRecording(_ sender:Any?) {
        if recording {
            guard !recordingStopping else{return};recordingStopping=true;setClipStatus("Finishing video and audio…");stream?.stopRecording();return
        }
        guard connected,window.attachedSheet==nil,let stream=stream else{return}
        do {
            let folder=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/iPhoneMirror",isDirectory:true)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            let url=folder.appendingPathComponent("iPhone-\(UUID().uuidString).mp4")
            recording=true;recordingStopping=false;setClipStatus("Recording video + iPhone audio · waiting for keyframe")
            stream.startRecording(url:url){[weak self] file,message in
                guard let self=self else{return}
                self.recording=false;self.recordingStopping=false
                if let file=file {self.lastRecording=file;self.setClipStatus(message.replacingOccurrences(of:"\n",with:" · "))}
                else {self.setClipStatus(message)}
                if self.pendingRecordingQuit {self.pendingRecordingQuit=false;NSApp.reply(toApplicationShouldTerminate:true)}
                else {
                    let alert=NSAlert();alert.messageText=file==nil ? "Recording stopped":"Screen recording saved"
                    alert.informativeText=message+(file.map{"\n"+$0.path} ?? "")
                    alert.addButton(withTitle:"Done")
                    if file != nil {alert.addButton(withTitle:"Show in Finder")}
                    if self.window.attachedSheet==nil {alert.beginSheetModal(for:self.window){ response in if response == .alertSecondButtonReturn{self.revealRecording(nil)}}}
                }
            }
        }catch{setClipStatus("Cannot create recording: \(error.localizedDescription)")}
    }
    @objc private func revealRecording(_ sender:Any?) {
        if let url=lastRecording {NSWorkspace.shared.activateFileViewerSelecting([url])}
    }
    @objc private func editScreenshot(_ sender:Any?) {
        guard let url=lastScreenshot,FileManager.default.fileExists(atPath:url.path),
              let preview=NSWorkspace.shared.urlForApplication(withBundleIdentifier:"com.apple.Preview") else{return}
        NSWorkspace.shared.open([url],withApplicationAt:preview,configuration:NSWorkspace.OpenConfiguration(),completionHandler:nil)
    }
    // The OS normally suppresses notifications while the app is active.
    // Present renewal result notifications in the foreground, leaving
    // existing expiry-notification behavior unchanged.
    nonisolated func userNotificationCenter(_ center:UNUserNotificationCenter,willPresent notification:UNNotification,withCompletionHandler completionHandler:@escaping (UNNotificationPresentationOptions)->Void){
        let id=notification.request.identifier
        completionHandler(id.hasPrefix("renewal-success-") || id.hasPrefix("renewal-failure-") ? [.banner,.list,.sound]:[])
    }
    nonisolated func userNotificationCenter(_ center:UNUserNotificationCenter,didReceive response:UNNotificationResponse,withCompletionHandler completionHandler:@escaping ()->Void){
        let id=response.notification.request.identifier
        guard response.actionIdentifier==UNNotificationDefaultActionIdentifier,
              id.hasPrefix("renewal-success-") || id.hasPrefix("renewal-failure-") else{completionHandler();return}
        let recordID=(response.notification.request.content.userInfo["historyRecord"] as? String).flatMap(UUID.init(uuidString:))
        completionHandler()
        DispatchQueue.main.async { [weak self] in self?.openRenewalHistory(recordID:recordID) }
    }
    private func ensureDeviceManager(){
        guard deviceManager==nil else{return}
        let manager=DeviceManager()
        manager.onRenewalSuccess={[weak self] notice in
            self?.renewalSummary=notice.title;self?.postRenewalNotice(notice)
        }
        manager.onRenewalFailure={[weak self] notice in
            self?.renewalSummary=notice.title;self?.postRenewalNotice(notice,failure:true)
        }
        deviceManager=manager
    }
    @objc private func toggleRenewalAlerts(_ sender:Any?){
        let enabled = !renewalAlerts
        UserDefaults.standard.set(enabled,forKey:renewalAlertsKey)
        guard enabled else{return}
        UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound]){[weak self] allowed,_ in
            DispatchQueue.main.async {
                if !allowed {self?.setClipStatus("Allow Unimirror notifications in macOS System Settings")}
            }
        }
    }
    @objc private func toggleRenewalFailureAlerts(_ sender:Any?){
        let enabled = !renewalFailureAlerts
        UserDefaults.standard.set(enabled,forKey:renewalFailureAlertsKey)
        guard enabled else{return}
        UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound]){[weak self] allowed,_ in
            DispatchQueue.main.async {
                if !allowed {self?.setClipStatus("Allow Unimirror notifications in macOS System Settings")}
            }
        }
    }
    @objc private func showAutoRenewSettings(_ sender:Any?){
        guard window.attachedSheet==nil,deviceManager?.isDeviceOperationRunning != true else{return}
        let hours=AutoRenewPolicy.configuredHours
        let choices=AutoRenewPolicy.allowedHours
        let popup=NSPopUpButton(frame:NSRect(x:0,y:0,width:260,height:28),pullsDown:false)
        popup.addItems(withTitles:choices.map{"\($0) hours before expiry"})
        popup.selectItem(at:choices.firstIndex(of:hours) ?? 0)
        let alert=NSAlert();alert.messageText="Auto Renew settings"
        alert.informativeText="Choose when already opted-in apps become eligible. Unimirror must remain open with the trusted iPhone connected. Each known expiry gets one automatic attempt; Apple may refuse an early extension. Changing this setting does not reset an attempted expiry. Retry manually if needed."
        alert.accessoryView=popup
        alert.addButton(withTitle:"Save");alert.addButton(withTitle:"Cancel")
        guard alert.runModal() == .alertFirstButtonReturn,choices.indices.contains(popup.indexOfSelectedItem) else{return}
        let selected=choices[popup.indexOfSelectedItem]
        UserDefaults.standard.set(selected,forKey:AutoRenewPolicy.hoursKey)
        lastExpiryCheck=0
        setClipStatus("Auto Renew window: \(selected) hours")
    }
    @objc private func showRenewalHistory(_ sender:Any?){openRenewalHistory(recordID:nil)}
    private func openRenewalHistory(recordID:UUID?){
        guard !closing else{return}
        ensureDeviceManager()
        deviceManager?.showRenewalHistory(recordID:recordID)
    }
    private func postRenewalNotice(_ notice:RenewalNotice,failure:Bool=false){
        guard (failure ? renewalFailureAlerts:renewalAlerts),!closing else{return}
        let center=UNUserNotificationCenter.current()
        // macOS requests permission on first use; a denial never changes the
        // renewal result or causes another signing operation.
        center.requestAuthorization(options:[.alert,.sound]){[weak self] allowed,_ in
            guard allowed else{return}
            DispatchQueue.main.async {
                guard let self=self,(failure ? self.renewalFailureAlerts:self.renewalAlerts),!self.closing else{return}
                let content=UNMutableNotificationContent()
                content.title=notice.title;content.body=notice.body;content.sound = .default
                if let recordID=notice.recordID {content.userInfo=["historyRecord":recordID.uuidString]}
                let prefix=failure ? "renewal-failure-":"renewal-success-"
                center.add(UNNotificationRequest(identifier:prefix+UUID().uuidString,content:content,trigger:nil)){_ in}
            }
        }
    }
    @objc private func toggleExpiryAlerts(_ sender:Any?) {
        if expiryAlerts {UserDefaults.standard.set(false,forKey:"iPhoneMirror.expiryAlerts.v1");return}
        UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound]){[weak self] allowed,_ in
            DispatchQueue.main.async {
                UserDefaults.standard.set(allowed,forKey:"iPhoneMirror.expiryAlerts.v1")
                self?.lastExpiryCheck=0
                if allowed {self?.pollExpiryAlerts()}
                else {self?.setClipStatus("Allow notifications in macOS System Settings to receive expiry alerts")}
            }
        }
    }
    private func profileCheckResultMessage(enrolled:Int,unknown:Int,due:[String])->String {
        let unread=unknown==1 ? "1 expiry unavailable":"\(unknown) expiries unavailable"
        if let first=due.first {
            let short=String(first.prefix(unknown>0 ? 22:29))
            let dueText=(due.count==1 ? "Due: " : "\(due.count) due · ")+short
            return unknown>0 ? dueText+" · "+unread : dueText
        }
        if enrolled==0 {return "No Auto Renew apps on this iPhone"}
        if unknown>0 {return unread+" · Check App Manager"}
        return "No profiles ready for Auto Renew"
    }
    private func pollExpiryAlerts() {checkProfiles(manual:false)}
    private func checkProfiles(manual:Bool) {
        guard !expiryCheckRunning,canCheckProfiles else{return}
        let uptime=ProcessInfo.processInfo.systemUptime
        if !manual {
            guard (expiryAlerts || DeviceManager.hasAutoRenew),canPollRenewal,
                  lastExpiryCheck==0 || uptime-lastExpiryCheck>=900 else{return}
        }
        ensureDeviceManager()
        deviceManager?.autoAllowed={[weak self] in self?.canPollRenewal == true}
        expiryCheckRunning=true
        let started=deviceManager?.checkExpiry(alreadyPairedOnly:manual || backgroundRenewal,allowRenewal:!manual,
                                                completion:{[weak self] success,values,enrolled,unknownEnrolled,due,error in
            guard let self=self else{return}
            self.expiryCheckRunning=false;self.expiryCheckedAt=Date()
            if !success {self.expirySummary=self.profileCheckMessage(error);return}
            self.expirySummary=self.profileCheckResultMessage(enrolled:enrolled,unknown:unknownEnrolled,due:due)
            guard !manual,self.expiryAlerts,self.canPollRenewal else{return}
            let now=Date().timeIntervalSince1970
            let defaults=UserDefaults.standard,key="iPhoneMirror.expiryNotices.v1"
            var seen=defaults.stringArray(forKey:key) ?? []
            for (id,name,expiry) in values {
                let remaining=expiry-now
                guard remaining<=3*86400 else{continue}
                let bucket=remaining<=0 ? "expired":remaining<=86400 ? "1 day or less":"3 days or less"
                let token="\(id):\(expiry):\(bucket)"
                guard !seen.contains(token) else{continue}
                let note=UNMutableNotificationContent()
                note.title="IPA profile expiry";note.body="\(name): \(bucket). Open App Manager to check or renew."
                note.sound = .default
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier:UUID().uuidString,content:note,trigger:nil)){_ in}
                seen.append(token)
            }
            defaults.set(Array(seen.suffix(512)),forKey:key)
        })==true
        if !started {expiryCheckRunning=false}
        else if !manual {lastExpiryCheck=uptime}
    }
    func validateMenuItem(_ menuItem:NSMenuItem)->Bool {
        if menuItem.action == #selector(checkProfilesNow(_:)){
            return canCheckProfiles && !expiryCheckRunning && deviceManager?.isDeviceOperationRunning != true
        }
        if menuItem.action == #selector(showManagerFromStatusMenu(_:)) || menuItem.action == #selector(showDeviceManager(_:)){
            return window.attachedSheet==nil && deviceManager?.isDeviceOperationRunning != true
        }
        if menuItem.action == #selector(toggleBackgroundRenewal(_:)){
            menuItem.state=backgroundRenewal ? .on:.off;return true
        }
        if menuItem.action == #selector(toggleStartHidden(_:)){
            menuItem.state=startHidden ? .on:.off;return backgroundRenewal
        }
        if menuItem.action == #selector(toggleLaunchAtLogin(_:)){
            let status=SMAppService.mainApp.status
            menuItem.title=status == .requiresApproval ? "Approve Launch at Login in System Settings…" : "Launch at Login"
            menuItem.state=status == .enabled ? .on:.off;return true
        }
        if menuItem.action == #selector(showHistoryFromStatusMenu(_:)) || menuItem.action == #selector(showRenewalHistory(_:)){
            return !closing
        }
        if menuItem.action == #selector(checkUpdateFromStatusMenu(_:)){
            return deviceManager?.isDeviceOperationRunning != true && updater?.isCheckingOrInstalling != true && !recording && !recordingStopping
        }
        if menuItem.action == #selector(toggleSmartPerformance(_:)){
            menuItem.state=smartPerformance ? .on:.off
            return connected && !systemActionBusy && window?.attachedSheet==nil
        }
        if let action=menuItem.action,[#selector(openNotifications(_:)),#selector(openPhoneSettings(_:)),#selector(openNetwork(_:)),#selector(openLegacyNetwork(_:)),#selector(openWiFiSettings(_:)),#selector(openCellularSettings(_:)),#selector(openAppSwitcher(_:)),#selector(openHomeAppSwitcher(_:))].contains(action){return connected && !systemActionBusy && window?.attachedSheet==nil}
        if menuItem.action == #selector(toggleTouchRecording(_:)){menuItem.title=phone.recordingTouches ? "Stop Touch Recording":"Record Touch Gestures";return connected && window.attachedSheet==nil && !phone.playingTouches}
        if menuItem.action == #selector(playTouchMacro(_:)){return connected && window.attachedSheet==nil && phone.hasTouchMacro && !phone.playingTouches && !phone.recordingTouches}
        if menuItem.action == #selector(stopTouchMacro(_:)){return phone.playingTouches}
        if menuItem.action == #selector(shortcutHome(_:)) || menuItem.action == #selector(shortcutLock(_:)) || menuItem.action == #selector(rotateRight(_:)){return connected && window.attachedSheet==nil}
        if menuItem.action == #selector(toggleMiniMode(_:)){menuItem.state=miniMode ? .on:.off;return window.attachedSheet==nil}
        if menuItem.action == #selector(toggleLiveStats(_:)){menuItem.state=showLiveStats ? .on:.off;return true}
        if menuItem.action == #selector(toggleLowLatency(_:)){menuItem.state=lowLatencyMode ? .on:.off;return true}
        if menuItem.action == #selector(toggleNativeAudio(_:)){menuItem.state=nativeAudio != nil ? .on:.off;return connected || nativeAudio != nil}
        if menuItem.action == #selector(toggleExpiryAlerts(_:)){menuItem.state=expiryAlerts ? .on:.off;return true}
        if menuItem.action == #selector(toggleRenewalAlerts(_:)){menuItem.state=renewalAlerts ? .on:.off;return true}
        if menuItem.action == #selector(toggleRenewalFailureAlerts(_:)){menuItem.state=renewalFailureAlerts ? .on:.off;return true}
        if menuItem.action == #selector(showAutoRenewSettings(_:)){
            return window.attachedSheet==nil && deviceManager?.isDeviceOperationRunning != true
        }
        if menuItem.action == #selector(editScreenshot(_:)){return lastScreenshot != nil}
        if menuItem.action == #selector(toggleRecording(_:)){menuItem.title=recording ? (recordingStopping ? "Finishing Recording…":"Stop Screen Recording"):"Start Screen Recording";return !recordingStopping && (recording || (connected && window.attachedSheet==nil))}
        if menuItem.action == #selector(revealRecording(_:)){return lastRecording != nil}
        if menuItem.action == #selector(toggleWindowResizing(_:)) {
            guard let window=window else{return false}
            menuItem.state=window.styleMask.contains(.resizable) ? .on:.off
            return !window.styleMask.contains(.fullScreen) && window.attachedSheet==nil
        }
        if menuItem.action == #selector(hardwareMenu(_:)) {return connected && window?.attachedSheet==nil}
        if menuItem.action == #selector(captureScreenshot(_:)) {return connected && !captureBusy && window?.attachedSheet==nil}
        if menuItem.action == #selector(copyScreenshot(_:)) || menuItem.action == #selector(revealScreenshot(_:)) {return lastScreenshot != nil}
        return true
    }
    private var screenshotFolder:URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/iPhoneMirror",isDirectory:true)
    }
    @objc private func captureScreenshot(_ sender:Any?) {
        guard connected,!captureBusy,window.attachedSheet==nil,let api=api else{return}
        phone.cancelInput();captureBusy=true;refreshCaptureButton(available:true);captureEpoch+=1
        let epoch=captureEpoch,g=bridgeGeneration
        setClipStatus("Capturing iPhone screenshot…")
        captureTask=api.send("/native-screenshot",method:"POST",timeout:24){[weak self] result in DispatchQueue.main.async {
            guard let self=self,self.captureEpoch==epoch,self.bridgeGeneration==g,self.connected,!self.closing else{return}
            self.captureTask=nil;self.captureBusy=false;self.refreshCaptureButton(available:true)
            do {
                let data=try result.get()
                guard let (w,h)=ScreenshotPNG.dimensions(data),NSBitmapImageRep(data:data) != nil else{throw CocoaError(.fileReadCorruptFile)}
                let url=try ScreenshotPNG.save(data,in:self.screenshotFolder);self.lastScreenshot=url
                self.setClipStatus("Screenshot saved · \(w)×\(h)");self.clipLabel.toolTip=url.path
                self.captureButton.successFeedback()
            } catch {self.setClipStatus("Screenshot failed · check iPhone or folder permissions");self.clipLabel.toolTip=error.localizedDescription}
        }}
    }
    @objc private func copyScreenshot(_ sender:Any?) {
        guard let url=lastScreenshot,let data=try? Data(contentsOf:url),ScreenshotPNG.dimensions(data) != nil else{setClipStatus("No saved screenshot available");return}
        let pb=NSPasteboard.general;pb.clearContents()
        setClipStatus(pb.setData(data,forType:.png) ? "Screenshot copied to Mac clipboard":"Could not copy screenshot")
    }
    @objc private func revealScreenshot(_ sender:Any?) {
        guard let url=lastScreenshot,FileManager.default.fileExists(atPath:url.path) else{setClipStatus("No saved screenshot available");return}
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
    @objc private func openScreenshots(_ sender:Any?) {
        do {try FileManager.default.createDirectory(at:screenshotFolder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700]);NSWorkspace.shared.open(screenshotFolder)}
        catch {setClipStatus("Cannot open screenshots folder")}
    }
    @objc private func toggleWindowResizing(_ sender:NSMenuItem) {
        guard let window=window,!window.styleMask.contains(.fullScreen),window.attachedSheet==nil else{return}
        if window.styleMask.contains(.resizable) {
            window.collectionBehavior=[.fullScreenNone]
            window.styleMask.remove(.resizable)
            window.aspectRatio = .zero
        } else {
            window.styleMask.insert(.resizable)
            lockResizeAspectRatio()
            window.collectionBehavior=[.fullScreenPrimary]
        }
        sender.state=window.styleMask.contains(.resizable) ? .on:.off
        (window.contentView as? MirrorWindowFrame)?.refreshFrame()
        window.invalidateShadow();window.makeFirstResponder(phone)
        if window.styleMask.contains(.resizable),let geometry=phone.geometry{adaptWindow(geometry)}
    }
    // Preserve the current outer window proportions during native edge/corner dragging.
    private func lockResizeAspectRatio() {
        let size=window.frame.size
        guard size.width>0,size.height>0 else{return}
        window.aspectRatio=size
    }
    // Keep the last portrait frame independent from the temporary landscape
    // layout. Skip automatic changes while the user is dragging, using a
    // sheet, in full screen, or has explicitly disabled resizing.
    private func adaptWindow(_ geometry:VideoGeometry) {
        guard let aspect=MirrorWindowLayout.displayedAspect(size:CGSize(width:geometry.contentW,height:geometry.contentH),rotation:geometry.rotation),
              aspect != 1,!window.inLiveResize,!window.isMiniaturized,
              window.attachedSheet==nil,!window.styleMask.contains(.fullScreen),
              window.styleMask.contains(.resizable),let root=window.contentView else{return}
        let landscape=aspect>1
        // A first portrait frame must not undo the chosen window width.
        // Fit Window to iPhone remains an explicit menu action.
        if landscape==windowLandscape {return}
        root.layoutSubtreeIfNeeded();phoneStage.layoutSubtreeIfNeeded()
        let available=(window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x:0,y:0,width:900,height:900)
        let previous=window.frame
        if landscape {
            let content=window.contentRect(forFrameRect:previous).size
            let decoration=max(0,previous.height-content.height)
            let visible=CGSize(width:max(0,available.width-20),height:max(0,available.height-20-decoration))
            guard let target=MirrorWindowLayout.landscapeContentSize(stage:phoneStage.bounds.size,size:CGSize(width:geometry.contentW,height:geometry.contentH),rotation:geometry.rotation,chromeHeight:max(0,content.height-phoneStage.bounds.height),visible:visible) else{return}
            portraitFrame=previous;windowLandscape=true
            if let name=portraitAutosaveName {
                window.saveFrame(usingName:name);window.setFrameAutosaveName("")
            }
            window.aspectRatio = .zero
            window.contentMinSize=MirrorWindowLayout.landscapeMinimumSize
            window.setContentSize(target)
            var frame=window.frame;frame.origin=NSPoint(x:previous.midX-frame.width/2,y:previous.midY-frame.height/2)
            frame.origin.x=max(available.minX,min(frame.origin.x,available.maxX-frame.width))
            frame.origin.y=max(available.minY,min(frame.origin.y,available.maxY-frame.height))
            window.setFrameOrigin(frame.origin)
        }else{
            windowLandscape=false;window.aspectRatio = .zero
            window.contentMinSize=MirrorWindowLayout.minimumSize
            if var frame=portraitFrame {
                let content=window.contentRect(forFrameRect:frame).size
                let maxW=max(MirrorWindowLayout.minimumSize.width,available.width-20)
                let maxH=max(MirrorWindowLayout.minimumSize.height,available.height-20-max(0,frame.height-content.height))
                if content.width>maxW || content.height>maxH {
                    let scale=min(maxW/content.width,maxH/content.height)
                    let resized=NSSize(width:max(MirrorWindowLayout.minimumSize.width,content.width*scale),height:max(MirrorWindowLayout.minimumSize.height,content.height*scale))
                    frame.size=window.frameRect(forContentRect:NSRect(origin:.zero,size:resized)).size
                }
                frame.origin.x=max(available.minX,min(frame.origin.x,available.maxX-frame.width))
                frame.origin.y=max(available.minY,min(frame.origin.y,available.maxY-frame.height))
                window.setFrame(frame,display:true,animate:false)
            }
            portraitFrame=nil
            if let name=portraitAutosaveName{window.setFrameAutosaveName(name);window.saveFrame(usingName:name)}
        }
        lockResizeAspectRatio()
    }
    @objc private func fitWindow(_ sender:Any?) {
        guard !window.styleMask.contains(.fullScreen),window.attachedSheet==nil,let root=window.contentView else{return}
        root.layoutSubtreeIfNeeded()
        phoneStage.layoutSubtreeIfNeeded()
        let g=phone.geometry
        let size=g.map{CGSize(width:$0.contentW,height:$0.contentH)} ?? PhoneStageLayout.defaultSize
        let available=(window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x:0,y:0,width:900,height:900)
        guard let width=MirrorWindowLayout.fittedWidth(stageHeight:phoneStage.bounds.height,size:size,rotation:g?.rotation ?? 0,visibleWidth:available.width) else{return}
        let content=window.contentRect(forFrameRect:window.frame).size
        let resizing=window.styleMask.contains(.resizable)
        if resizing {window.aspectRatio = .zero}
        window.setContentSize(NSSize(width:width,height:content.height))
        if resizing {lockResizeAspectRatio()}
        var frame=window.frame
        frame.origin.x=max(available.minX,min(frame.origin.x,available.maxX-frame.width))
        frame.origin.y=max(available.minY,min(frame.origin.y,available.maxY-frame.height))
        window.setFrameOrigin(frame.origin)
        window.makeFirstResponder(phone)
    }
    private func connectionHelpAlert(_ state:ConnectionHelpState)->NSAlert {
        let alert=NSAlert()
        alert.messageText=state.title
        alert.informativeText="Connection Help"
        let text=NSTextField(wrappingLabelWithString:state.steps.enumerated().map{"\($0.offset+1).  \($0.element)"}.joined(separator:"\n\n"))
        text.font = .systemFont(ofSize:13)
        text.preferredMaxLayoutWidth=438
        text.frame=NSRect(x:0,y:0,width:448,height:max(92,text.fittingSize.height+12))
        text.setAccessibilityLabel("Connection troubleshooting steps")
        text.setAccessibilityElement(true)
        text.setAccessibilityRole(.staticText)
        alert.accessoryView=text
        alert.addButton(withTitle:"Done")
        alert.addButton(withTitle:"Stream Diagnostics…")
        return alert
    }
    @objc private func showConnectionHelp(_ sender:Any?) {
        guard window.attachedSheet==nil,!closing else{return}
        let alert=connectionHelpAlert(connectionHelpState)
        alert.beginSheetModal(for:window){[weak self] result in
            guard result == .alertSecondButtonReturn else{return}
            DispatchQueue.main.async{[weak self] in self?.showDiagnostics(nil)}
        }
    }
    private func recordDiagnostic(_ event:StreamDiagnosticTimeline.Event) {
        diagnosticTimeline.record(event,at:ProcessInfo.processInfo.systemUptime)
    }
    private func diagnosticsTimelineView(_ lines:[String])->NSScrollView {
        let scroll=NSScrollView(frame:NSRect(x:0,y:0,width:500,height:176))
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller=true
        let text=NSTextView(frame:scroll.contentView.bounds)
        text.isEditable=false;text.isSelectable=true
        text.font = .monospacedSystemFont(ofSize:11,weight:.regular)
        text.textColor = .labelColor;text.backgroundColor = .textBackgroundColor
        text.textContainerInset=NSSize(width:8,height:8)
        text.isVerticallyResizable=true;text.isHorizontallyResizable=false
        text.autoresizingMask=[.width]
        text.textContainer?.containerSize=NSSize(width:scroll.contentSize.width,height:CGFloat.greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView=true
        text.setAccessibilityLabel("Recent stream events")
        text.string=lines.isEmpty ? "No stream activity yet. Connect a trusted iPhone by USB." : lines.joined(separator:"\n")
        scroll.documentView=text
        if !lines.isEmpty {text.scrollRangeToVisible(NSRange(location:(text.string as NSString).length,length:0))}
        return scroll
    }
    @objc private func showDiagnostics(_ sender:Any?) {
        guard window.attachedSheet==nil else{return}
        let alert=NSAlert();alert.messageText="Stream Diagnostics"
        let state=connected ? "Video and controls ready" : (diagnosticTimeline.entries.last?.event.rawValue ?? "Waiting for iPhone")
        alert.informativeText=state+"\nRecovery requests: \(streamRecoveryCount) · Bridge restarts: \(bridgeRestartCount)"
        if let ms=lastReconnectMs {
            alert.informativeText += String(format:"\nLast warm tunnel start → controls: %.0f ms",ms)
        }
        if stats != nil {alert.informativeText += "\n"+statsLabel.stringValue}
        alert.accessoryView=diagnosticsTimelineView(diagnosticTimeline.lines())
        alert.addButton(withTitle:"Done")
        alert.addButton(withTitle:"Copy Report")
        let log=alert.addButton(withTitle:"Open Bridge Log");log.isEnabled=logURL != nil
        alert.beginSheetModal(for:window){[weak self] result in
            guard let self=self else{return}
            if result == .alertSecondButtonReturn {
                let report=self.diagnosticTimeline.report(version:UnimirrorBrand.version,recoveries:self.streamRecoveryCount,restarts:self.bridgeRestartCount)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(report,forType:.string)
                self.setClipStatus("Stream Diagnostics report copied")
            }else if result == .alertThirdButtonReturn {self.showLog(nil)}
        }
    }
    private func ensureUpdater() {
        if updater == nil {
            updater=ReleaseUpdater(window:window)
            updater?.canInstall={[weak self] in guard let self=self else{return false};return self.deviceManager?.isDeviceOperationRunning != true && !self.recording && !self.recordingStopping && !self.phone.playingTouches && !self.phone.recordingTouches}
            updater?.onState={[weak self] text,enabled in self?.updateButton.title=text;self?.updateButton.isEnabled=enabled}
        }
    }
    @objc private func checkUpdate(_ sender:Any?) {
        guard deviceManager?.isDeviceOperationRunning != true,!recording,!recordingStopping,window.attachedSheet==nil else{return}
        ensureUpdater();updater?.check()
    }
    @objc private func showUpdateRecovery(_ sender:Any?) {
        guard window.attachedSheet==nil,!closing else{return}
        ensureUpdater();updater?.showRecovery()
    }
    @objc private func showDeviceManager(_ sender:Any?) {
        guard window.attachedSheet==nil else{return}
        ensureDeviceManager()
        deviceManager?.setPerformanceConnection(connected ? api:nil)
        deviceManager?.autoAllowed={[weak self] in self?.canPollRenewal == true}
        if deviceManager?.show(in:window) != true{setClipStatus("Device operation already running")}
    }
    @objc private func showIPAInstaller(_ sender:Any?){
        guard window.attachedSheet==nil else{return}
        ensureDeviceManager()
        deviceManager?.setPerformanceConnection(connected ? api:nil)
        deviceManager?.autoAllowed={[weak self] in self?.canPollRenewal == true}
        if deviceManager?.show(in:window,installer:true) != true{setClipStatus("Device operation already running")}
    }
    private func readSetup()->SetupStatus? {
        guard let url=setupDirectory?.appendingPathComponent("status.json"),
              let data=try? Data(contentsOf:url),data.count<=16384 else{return nil}
        return try? JSONDecoder().decode(SetupStatus.self,from:data)
    }
    private func clearSetup() {
        setupTimer?.invalidate();setupTimer=nil
        if let dir=setupDirectory {try? FileManager.default.removeItem(at:dir)}
        setupDirectory=nil;lastSetup=nil;activeSession=nil;warmLossSession=nil;warmLossAt=nil;warmAckAt=nil;warmStartAt=nil
    }
    private func rememberUSBTarget() {
        guard let path=setupDirectory?.appendingPathComponent("target"),
              let data=try? Data(contentsOf:path),data.count<=128,
              let value=String(data:data,encoding:.utf8),!value.isEmpty,
              value.utf8.allSatisfy({(48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0==45}) else{return}
        expectedUSBTarget=value
    }
    private func validSession(_ value:String)->Bool {
        value.utf8.count==32 && value.utf8.allSatisfy{(48...57).contains($0) || (97...102).contains($0)}
    }
    private func dropBridgeClient(preserveImage:Bool) {
        // Old callback generations, URL requests and gestures cannot cross
        // the next private HTTP listener, even if the OS reuses its port.
        clientGeneration+=1;cancelInputHandshake();setLiveActivity(false)
        bridgeRecovery.unavailable(at:ProcessInfo.processInfo.systemUptime)
        phone.stopInputLocally();pump?.reset();clipboard?.setConnected(false);connected=false;setControls(false)
        stream?.stop(preserveImage:preserveImage);api?.stop()
        phone.pump=nil;phone.clipboard=nil;stream=nil;api=nil;pump=nil;clipboard=nil;activeSession=nil
    }
    private func beginWarmLoss(_ session:String,reason:String="USB device or tunnel disconnected") {
        guard warmLossSession != session else{return}
        warmLossSession=session;warmLossAt=nil;warmAckAt=nil;warmStartAt=nil;reconnectStartAt=nil
        lastRecoveryReason=reason;streamRecoveryCount+=1
        holdLastFrame=holdLastFrame || connected
        rememberUSBTarget()
        dropBridgeClient(preserveImage:holdLastFrame)
        setLiveActivity(true);setStatus("Reconnecting USB iPhone…")
    }
    private func sendWarmRecoveryRequest(_ session:String) {
        // Use the private status directory, not HTTP: the old listener or
        // stream lock may be wedged. No physical USB detach is required.
        guard warmAckAt==nil else{return}
        if deviceManager?.isDeviceOperationRunning==true {
            warmLossAt=nil;showDeviceOperationWait();return
        }
        let now=ProcessInfo.processInfo.systemUptime
        if let since=warmLossAt {
            if WarmRecoveryGate.expired(since:since,now:now,limit:WarmRecoveryGate.requestTimeout) {requestBridgeRestart("Media recovery request not acknowledged",confirmedLoss:true)}
        }else if let path=setupDirectory?.appendingPathComponent("recover") {
            do {try Data(session.utf8).write(to:path,options:.atomic);warmLossAt=now;setStatus("Reconnecting iPhone media session…")}
            catch {requestBridgeRestart("Cannot request media recovery",confirmedLoss:true)}
        }else{requestBridgeRestart("Missing media recovery channel",confirmedLoss:true)}
    }
    private func pollSetup(_ generation:Int) {
        guard !closing,!restartRequested,bridgeGeneration==generation else{return}
        guard let next=readSetup() else {
            if let session=warmLossSession,warmAckAt==nil {sendWarmRecoveryRequest(session)}
            else if let since=warmAckAt,ProcessInfo.processInfo.systemUptime-since>=10,deviceManager?.isDeviceOperationRunning != true {
                requestBridgeRestart("USB recovery status unavailable",confirmedLoss:true)
            }
            return
        }
        let changed=lastSetup?.state != next.state || lastSetup?.message != next.message || lastSetup?.port != next.port || lastSetup?.session != next.session || lastSetup?.phase != next.phase
        lastSetup=next
        if next.state=="usb-lost" {
            if changed {
                lastRecoveryReason=next.message
                recordDiagnostic(StreamDiagnosticTimeline.Event(phase:next.phase) ?? .interrupted)
            }
            if bridgeWarmMode,let session=next.session,validSession(session) {
                beginWarmLoss(session)
                // Fence all old input before allowing Python to open the next
                // tunnel. Never interrupt an active IPA/device operation.
                if deviceManager?.isDeviceOperationRunning==true {
                    showDeviceOperationWait()
                    return
                }
                let now=ProcessInfo.processInfo.systemUptime
                if warmAckAt==nil,let path=setupDirectory?.appendingPathComponent("resume") {
                    do {try Data(session.utf8).write(to:path,options:.atomic);warmAckAt=now;setStatus("Reconnecting USB iPhone…")}
                    catch {requestBridgeRestart("Cannot acknowledge USB recovery",confirmedLoss:true)}
                }else if let since=warmAckAt,now-since>=10 {
                    requestBridgeRestart("USB tunnel cleanup timed out",confirmedLoss:true)
                }
            }else if changed {requestBridgeRestart("USB device or tunnel disconnected",confirmedLoss:true)}
            return
        }
        if let session=warmLossSession,WarmRecoveryGate.blocksStatus(lostSession:session,acknowledged:warmAckAt != nil,nextSession:next.session,nextState:next.state) {
            // A stale "stream" status must not reconnect the old client
            // before or after acknowledging the old session's teardown.
            if warmAckAt==nil {sendWarmRecoveryRequest(session)}
            else if WarmRecoveryGate.expired(since:warmAckAt,now:ProcessInfo.processInfo.systemUptime,limit:WarmRecoveryGate.cleanupTimeout),deviceManager?.isDeviceOperationRunning != true {
                requestBridgeRestart("Old media session did not retire",confirmedLoss:true)
            }
            return
        }
        if !changed {
            if next.state=="starting",let since=warmStartAt,ProcessInfo.processInfo.systemUptime-since>=(holdLastFrame ? 20:45),
               deviceManager?.isDeviceOperationRunning != true {
                requestBridgeRestart("USB tunnel or media startup timed out",confirmedLoss:true)
            }
            return
        }
        if let event=StreamDiagnosticTimeline.Event(phase:next.phase) {recordDiagnostic(event)}
        if next.state=="blocked" {recordDiagnostic(.setupBlocked)}
        warmLossSession=nil;warmLossAt=nil;warmAckAt=nil
        warmStartAt=bridgeWarmMode && next.state=="starting" ? ProcessInfo.processInfo.systemUptime:nil
        if let start=warmStartAt,holdLastFrame,reconnectStartAt==nil {reconnectStartAt=start}
        if next.state=="waiting" || next.state=="blocked" {setLiveActivity(false)}
        else if holdLastFrame {setLiveActivity(true)}
        setStatus(next.message)
        if next.state=="stream",let port=next.port,(1024...65535).contains(port) {
            if bridgeWarmMode {
                guard let session=next.session,validSession(session) else{requestBridgeRestart("Invalid USB session");return}
                if api != nil && activeSession != session {dropBridgeClient(preserveImage:holdLastFrame)}
            }
            if api==nil {connectBridgeClient(port:port,generation:generation,session:next.session)}
        }
    }
    private func setLiveActivity(_ on:Bool) {
        if on,liveActivity==nil {
            // Reduce App Nap while mirroring, but do not override intentional
            // Mac sleep, display sleep or the user's power settings.
            liveActivity=ProcessInfo.processInfo.beginActivity(options:.userInitiatedAllowingIdleSystemSleep,reason:"Live USB iPhone mirroring")
        }else if !on,let activity=liveActivity {
            ProcessInfo.processInfo.endActivity(activity);liveActivity=nil
        }
    }
    private func cancelInputHandshake() {
        inputHandshakeEpoch+=1;inputHandshakeTask?.cancel();inputHandshakeTask=nil
    }
    private func recoverInputConnection(_ reason:String) {
        cancelInputHandshake()
        setLiveActivity(false);bridgeRecovery.unavailable(at:ProcessInfo.processInfo.systemUptime)
        holdLastFrame=holdLastFrame || connected
        pump?.reset();phone.stopInputLocally();clipboard?.setConnected(false);connected=false;setControls(false)
        lastRecoveryReason=reason;setStatus("Recovering input…")
        stream?.recoverInput(reason)
    }
    private func establishInput(_ text:String,generation:Int) {
        if connected {setStatus(text,ready:true);return}
        guard inputHandshakeTask==nil,let api=api else{return}
        recordDiagnostic(.videoReady)
        setStatus("Connecting iPhone controls…",help:.controlsPending);setLiveActivity(true)
        let epoch=inputHandshakeEpoch
        let body=Data("{\"op\":\"release-all\"}".utf8)
        // No new clicks, macros, menu shortcuts or keyboard actions are
        // accepted until the old HID state has been acknowledged as released.
        inputHandshakeTask=api.send("/native-input",method:"POST",body:body,timeout:14){[weak self] result in
            DispatchQueue.main.async{
                guard let self=self,self.bridgeGeneration==generation,self.inputHandshakeEpoch==epoch,!self.restartRequested,!self.closing else{return}
                self.inputHandshakeTask=nil
                switch result {
                case .success:
                    self.connected=true;self.bridgeRecovery.ready(at:ProcessInfo.processInfo.systemUptime)
                    self.recordDiagnostic(.controlsReady)
                    if let start=self.reconnectStartAt {self.lastReconnectMs=(ProcessInfo.processInfo.systemUptime-start)*1000;self.reconnectStartAt=nil}
                    self.pump.ready=true;self.setStatus(text,ready:true);self.setControls(true);self.clipboard.setConnected(true)
                    if self.window.attachedSheet==nil {self.window.makeFirstResponder(self.phone)}
                    self.pollExpiryAlerts()
                case .failure(let error):
                    self.recoverInputConnection("Input handshake failed: "+error.localizedDescription)
                }
            }
        }
    }
    private func scheduleBridgeRestart() {
        guard !closing else{return}
        restartWork?.cancel()
        bridgeRecovery.failed(at:ProcessInfo.processInfo.systemUptime)
        let delay=bridgeRecovery.bridgeDelay
        setStatus("USB bridge restarting in \(Int(delay.rounded()))s…")
        let g=bridgeGeneration
        let work=DispatchWorkItem{[weak self] in
            guard let self=self,!self.closing,self.bridgeGeneration==g,self.bridge==nil else{return}
            self.launchBridge()
        }
        restartWork=work;DispatchQueue.main.asyncAfter(deadline:.now()+delay,execute:work)
    }
    private func finishBridgeRestartRequest(_ process:Process,generation:Int,confirmedLoss:Bool) {
        guard !closing,restartRequested,bridgeGeneration==generation,bridge===process else{return}
        if deviceManager?.isDeviceOperationRunning==true {
            showDeviceOperationWait()
            let work=DispatchWorkItem{[weak self,weak process] in
                guard let self=self,let process=process else{return}
                self.finishBridgeRestartRequest(process,generation:generation,confirmedLoss:confirmedLoss)
            }
            restartWork?.cancel();restartWork=work;DispatchQueue.main.asyncAfter(deadline:.now()+2,execute:work)
            return
        }
        api?.stop()
        if process.isRunning {process.interrupt()}
        // Upstream has bounded graceful teardown, but a wedged device RPC
        // may outlive it. Never create a replacement before this process
        // has actually exited. Only hard-kill our own embedded runtime.
        DispatchQueue.main.asyncAfter(deadline:.now()+(confirmedLoss ? 6:35)){[weak self,weak process] in
            guard let self=self,let process=process,!self.closing,self.bridgeGeneration==generation,self.bridge===process,process.isRunning else{return}
            process.terminate()
            DispatchQueue.main.asyncAfter(deadline:.now()+(confirmedLoss ? 2:15)){[weak self,weak process] in
                guard let self=self,let process=process,!self.closing,self.bridgeGeneration==generation,self.bridge===process,process.isRunning,self.bridgeEmbedded else{return}
                Darwin.kill(process.processIdentifier,SIGKILL)
            }
        }
    }
    private func requestBridgeRestart(_ reason:String,manual:Bool=false,confirmedLoss:Bool=false) {
        guard !closing,!restartRequested else{return}
        lastRecoveryReason=reason;bridgeRestartCount+=1;recordDiagnostic(.bridgeRestart)
        restartManual=manual
        reconnectStartAt=nil
        if manual {bridgeRecovery=USBRecoveryBudget();legacyFallback=false;expectedUSBTarget=nil;holdLastFrame=false}
        else {rememberUSBTarget();if bridgeWarmMode {legacyFallback=true};holdLastFrame=holdLastFrame || connected}
        restartWork?.cancel();restartWork=nil
        bridgeRecovery.unavailable(at:ProcessInfo.processInfo.systemUptime)
        cancelInputHandshake();setLiveActivity(false)
        phone.stopInputLocally();pump?.reset();clipboard?.setConnected(false);connected=false;setControls(false);setStatus("Reconnecting…")
        guard let process=bridge else{launchBridge();return}
        restartRequested=true;restartImmediate=manual
        setupTimer?.invalidate();setupTimer=nil;stream?.stop(preserveImage:holdLastFrame)
        finishBridgeRestartRequest(process,generation:bridgeGeneration,confirmedLoss:confirmedLoss)
    }
    private func launchBridge() {
        guard !closing,bridge==nil else{return}
        restartWork?.cancel();restartWork=nil
        if deviceManager?.isDeviceOperationRunning==true {
            showDeviceOperationWait()
            let g=bridgeGeneration
            let work=DispatchWorkItem{[weak self] in
                guard let self=self,!self.closing,self.bridgeGeneration==g,self.bridge==nil else{return};self.launchBridge()
            }
            restartWork=work;DispatchQueue.main.asyncAfter(deadline:.now()+2,execute:work);return
        }
        restartRequested=false;restartImmediate=false;restartManual=false;clearSetup()
        bridgeGeneration+=1;let g=bridgeGeneration
        token=UUID().uuidString+UUID().uuidString
        guard let script=Bundle.main.url(forResource:"bridge",withExtension:"py"),let resources=Bundle.main.resourceURL else{setStatus("Missing bridge resources — reinstall app");return}
        let runtime=resources.appendingPathComponent("runtime",isDirectory:true)
        let python=runtime.appendingPathComponent("bin/python3.13")
        let embedded=FileManager.default.isExecutableFile(atPath:python.path)
        bridgeEmbedded=embedded
        var executable=python
        if !embedded {
            guard let uvFile=Bundle.main.url(forResource:"uv-path",withExtension:"txt"),let raw=try? String(contentsOf:uvFile,encoding:.utf8) else{setStatus("Missing embedded runtime — reinstall app");return}
            executable=URL(fileURLWithPath:raw.trimmingCharacters(in:.whitespacesAndNewlines))
            guard FileManager.default.isExecutableFile(atPath:executable.path) else{setStatus("Runtime unavailable — reinstall app");return}
        }
        let log=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/iPhoneMirrorUnified.log")
        do {try FileManager.default.createDirectory(at:log.deletingLastPathComponent(),withIntermediateDirectories:true);if !FileManager.default.fileExists(atPath:log.path) || ((try? log.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0)>2_000_000 {try Data().write(to:log,options:.atomic)};try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:log.path);logHandle=try FileHandle(forWritingTo:log);try logHandle?.seekToEnd();logURL=log} catch {setStatus("Cannot open private bridge log");return}
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent("iPhoneMirror-setup-"+UUID().uuidString,isDirectory:true)
        do {try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])}
        catch {setStatus("Cannot create private setup directory");try? logHandle?.close();logHandle=nil;return}
        setupDirectory=dir
        let p=Process();p.executableURL=executable;p.currentDirectoryURL=FileManager.default.homeDirectoryForCurrentUser
        var arguments=(embedded ? ["-I","-B","-u",script.path] : ["run","--managed-python","--script",script.path])+["--port","0","--parent",String(ProcessInfo.processInfo.processIdentifier),"--status-file",dir.appendingPathComponent("status.json").path]
        let kernel=ProcessInfo.processInfo.arguments.contains("--kernel")
        bridgeWarmMode = !kernel && !legacyFallback;legacyFallback=false
        if kernel {arguments.append("--kernel")}
        if bridgeWarmMode {arguments.append("--warm-reconnect")}
        if ProcessInfo.processInfo.arguments.contains("--rctl"){arguments.append("--rctl")}
        p.arguments=arguments;var environment=ProcessInfo.processInfo.environment;environment["MIRROR_TOKEN"]=token
        environment["MIRROR_EXPECTED_DEVICE"]=expectedUSBTarget
        environment["PYTHONUNBUFFERED"]="1";environment["PYTHONDONTWRITEBYTECODE"]="1";environment["PYTHONNOUSERSITE"]="1"
        environment.removeValue(forKey:"PYTHONHOME");environment.removeValue(forKey:"PYTHONPATH")
        if embedded {environment["PATH"]=runtime.appendingPathComponent("bin").path+":/usr/bin:/bin:/usr/sbin:/sbin"}
        p.environment=environment;p.standardOutput=logHandle;p.standardError=logHandle
        p.terminationHandler={[weak self] proc in DispatchQueue.main.async {
            guard let self=self,self.bridgeGeneration==g,!self.closing else{return}
            let setup=self.readSetup() ?? self.lastSetup,requested=self.restartRequested,immediate=self.restartImmediate
            if !self.restartManual {self.rememberUSBTarget()}
            if !requested && self.bridgeWarmMode && proc.terminationStatus != 42 {self.legacyFallback=true}
            self.holdLastFrame=self.holdLastFrame || (!requested && self.connected)
            self.restartRequested=false;self.restartImmediate=false;self.restartManual=false;self.restartWork?.cancel();self.restartWork=nil;self.clearSetup();self.bridgeGeneration+=1
            self.dropBridgeClient(preserveImage:self.holdLastFrame);self.bridge=nil
            try? self.logHandle?.close();self.logHandle=nil
            if requested && immediate {self.launchBridge()}
            else if proc.terminationStatus==42 && !requested {self.setStatus(setup?.message ?? "Developer Disk Image setup failed. Click Reconnect after checking the iPhone.")}
            else {
                if !requested {
                    self.bridgeRestartCount+=1;self.lastRecoveryReason="USB bridge exited (\(proc.terminationStatus))"
                    self.recordDiagnostic(.bridgeRestart)
                }
                self.scheduleBridgeRestart()
            }
        }}
        do {try p.run()}catch{clearSetup();setStatus("Cannot start USB bridge: \(error.localizedDescription)");try? logHandle?.close();logHandle=nil;return}
        bridge=p;setStatus("Starting USB bridge…")
        let timer=Timer(timeInterval:0.10,repeats:true){[weak self] _ in DispatchQueue.main.async {self?.pollSetup(g)}}
        setupTimer=timer;RunLoop.main.add(timer,forMode:.common);pollSetup(g)
    }
    private func connectBridgeClient(port:Int,generation g:Int,session:String?=nil) {
        guard !closing,!restartRequested,bridgeGeneration==g,bridge != nil,api==nil else{return}
        clientGeneration+=1;let c=clientGeneration;activeSession=session
        let sessionToken=session.map{token+":"+$0} ?? token
        api=NativeAPI(port:port,token:sessionToken);pump=InputPump(api:api);clipboard=ClipboardSync(api:api,pump:pump)
        phone.pump=pump;phone.clipboard=clipboard
        pump.onError={[weak self] text in
            guard let self=self,self.bridgeGeneration==g,self.clientGeneration==c,!self.closing,!self.restartRequested else{return}
            self.recoverInputConnection(text)
        }
        pump.onTiming={[weak self] wait,ack,q in guard let self=self,self.clientGeneration==c else{return};self.hidWait=wait;self.hidAck=ack;self.hidQ=q}
        clipboard.onStatus={[weak self] text in guard let self=self,self.clientGeneration==c else{return};self.setClipStatus(text)};clipboard.setEnabled(clipboardEnabled)
        clipboardButton.contentTintColor=clipboardEnabled ? .controlAccentColor : .labelColor
        stream=NativeStream(api:api,layer:phone.displayLayer);stream.setLowLatency(lowLatencyMode);stream.setSmartPerformance(smartPerformance)
        stream.onGeometry={[weak self] geom in
            guard let self=self,self.bridgeGeneration==g,self.clientGeneration==c else{return}
            self.phoneStage.updateGeometry(geom);self.adaptWindow(geom)
        }
        stream.onRecovery={[weak self] reason in
            guard let self=self,self.bridgeGeneration==g,self.clientGeneration==c,!self.closing,!self.restartRequested else{return}
            self.streamRecoveryCount+=1;self.lastRecoveryReason=reason;self.recordDiagnostic(.mediaRecovery)
        }
        stream.onBridgeRecovery={[weak self] reason in
            guard let self=self,self.bridgeGeneration==g,self.clientGeneration==c,!self.closing,!self.restartRequested else{return}
            if self.bridgeWarmMode,let session=self.activeSession,self.validSession(session) {
                // A dead media session needs a fresh tunnel even if the cable
                // never moved. The bridge will acknowledge the same epoch.
                self.recordDiagnostic(.mediaRecovery)
                self.beginWarmLoss(session,reason:reason);self.pollSetup(g)
            }else{self.requestBridgeRestart(reason,confirmedLoss:true)}
        }
        stream.onStatus={[weak self] text,ready in
            guard let self=self,self.bridgeGeneration==g,self.clientGeneration==c,!self.closing,!self.restartRequested else{return}
            if ready {self.establishInput(text,generation:g)}
            else{
                let hadInput=self.connected || self.inputHandshakeTask != nil
                if text.lowercased().contains("paused") {self.holdLastFrame=false}
                else if self.connected {self.holdLastFrame=true}
                self.cancelInputHandshake()
                self.bridgeRecovery.unavailable(at:ProcessInfo.processInfo.systemUptime);self.setLiveActivity(false)
                self.connected=false
                if hadInput {self.pump.reset();self.phone.stopInputLocally();self.clipboard.setConnected(false);self.setControls(false)}
                self.setStatus(text,ready:false)
            }
        }
        stream.onStats={[weak self] s in guard let self=self,self.bridgeGeneration==g,self.clientGeneration==c else{return};self.stats=s;self.renderStats()}
        stream.start(recovering:holdLastFrame)
    }
    private func renderStats() {
        guard let s=stats else{return}
        statsLabel.stringValue=String(format:"%d×%d · RX %.0f · %.1f Mb/s",s.width,s.height,s.rx,s.mbps)
        statsLabel.toolTip=String(format:"%d × %d coded pixels\nRX %.0f AU/s · Enqueue %.0f samples/s\nHEVC %.1f Mb/s · Video Q %d · Skipped %d\nHID wait %.0f ms · ACK %.0f ms · Q %d",s.width,s.height,s.rx,s.enqueued,s.mbps,s.wait,s.skipped,hidWait,hidAck,hidQ)
        statsLabel.toolTip=(statsLabel.toolTip ?? "")+"\nVideo mode: \(s.queueMode.rawValue) · Idle buffer trims: \(s.bufferTrims)"
        refreshPerformanceButton()
        if showLiveStats && connected {clipLabel.stringValue=(recording ? "● REC · ":(phone.recordingTouches ? "● Touch REC · ":""))+String(format:"RX %.0f · %.1f Mb/s · Q %d · ACK %.0f ms",s.rx,s.mbps,s.wait,hidAck);clipLabel.toolTip=statsLabel.toolTip}
    }
    @objc private func reconnect(_ sender:Any?) {
        requestBridgeRestart("Manual reconnect",manual:true)
    }
    @objc private func hardware(_ sender:NSButton){if let id=sender.identifier?.rawValue{phone.button(id)};window.makeFirstResponder(phone)}
    @objc private func swipeMenu(_ sender:NSMenuItem){if connected,let id=sender.representedObject as? String{window.makeFirstResponder(phone);phone.swipe(id)}}
    @objc private func rotateMenu(_ sender:NSMenuItem) {
        guard let id=sender.representedObject as? String else{return};rotate(id)
    }
    @objc private func rotateRight(_ sender:Any?){rotate("right")}
    private func rotate(_ id:String) {
        guard connected,let data=try? JSONSerialization.data(withJSONObject:["direction":id])else{return}
        phone.cancelInput();api.send("/rotate",method:"POST",body:data){[weak self] result in DispatchQueue.main.async {if case .failure = result{self?.setClipStatus("Rotation request failed")}}};window.makeFirstResponder(phone)
    }
    @objc private func toggleSync(_ sender:NSMenuItem){
        guard connected else{return};clipboardEnabled.toggle();sender.state=clipboardEnabled ? .on : .off
        UserDefaults.standard.set(clipboardEnabled,forKey:"ClipboardAutoSyncV2")
        clipboard?.setEnabled(clipboardEnabled)
        setClipStatus(clipboardEnabled ? "⌘C / ⌘V · Text sync on" : "⌘C / ⌘V · Text sync off")
        clipboardButton.contentTintColor=clipboardEnabled ? .controlAccentColor : .labelColor
        window.makeFirstResponder(phone)
    }
    @objc private func pushText(_ sender:Any?){clipboard?.paste(onlySet:true);window.makeFirstResponder(phone)}
    @objc private func pullText(_ sender:Any?){clipboard?.pull();window.makeFirstResponder(phone)}
    @objc private func pasteText(_ sender:Any?){clipboard?.paste();window.makeFirstResponder(phone)}
    @objc private func typeText(_ sender:Any?) {
        phone.cancelInput();let alert=NSAlert();alert.messageText="Type text into iPhone";alert.informativeText="Select the target text field on iPhone first. Vietnamese, emoji and other Unicode text are supported."
        let field=NSTextField(frame:NSRect(x:0,y:0,width:360,height:76));field.cell?.wraps=true;field.cell?.isScrollable=false;field.placeholderString="Type or paste text here…";alert.accessoryView=field;alert.addButton(withTitle:"Paste into iPhone");alert.addButton(withTitle:"Cancel");alert.window.initialFirstResponder=field
        alert.beginSheetModal(for:window){[weak self] result in guard let self=self else{return};if result == .alertFirstButtonReturn{self.clipboard?.paste(field.stringValue)};self.window.makeFirstResponder(self.phone)}
    }
    @objc private func togglePin(_ sender:Any?){
        window.level=window.level == .floating ? .normal:.floating
        let pinned=window.level == .floating
        let title=pinned ? "Unpin window" : "Keep window on top"
        pinButton.image=(pinned ? MirrorDockGlyph.pinned:MirrorDockGlyph.pin).image(size:MirrorWindowLayout.headerGlyphSize)
        (pinButton as? MirrorToolButton)?.accent=pinned
        pinButton.contentTintColor=pinned ? .controlAccentColor : .labelColor
        pinButton.needsDisplay=true
        pinButton.toolTip=title;pinButton.setAccessibilityLabel(title);window.makeFirstResponder(phone)
    }
    @objc private func showLog(_ sender:Any?){if let logURL=logURL{NSWorkspace.shared.open(logURL)}}
    #if MIRROR_UI_TESTS
    // Exercise the real AppKit view tree without opening a USB session or touching
    // the user's clipboard/preferences. Compiled only for the macOS test target.
    func runUISmokeTests() -> Bool {
        makeMenu();makeWindow(present: false)
        defer { window.delegate=nil;window.orderOut(nil) }
        guard let root=window.contentView else { print("FAIL ui/content view");return false }
        root.layoutSubtreeIfNeeded()
        var passed=0,failed=0
        func test(_ name:String,_ condition: @autoclosure () -> Bool) {
            if condition(){passed+=1;print("PASS ui/\(name)")}
            else{failed+=1;print("FAIL ui/\(name)")}
        }
        test("one-window",phone.window === window)
        let shortcutMenu=NSApp.mainMenu?.items.compactMap(\.submenu).first{$0.title=="Shortcuts"}
        test("shortcuts-dedicated-menu",shortcutMenu?.items.prefix(6).map(\.title)==["Home","Lock","Rotate Right","Capture iPhone Screenshot","Start Screen Recording","App Manager…"])
        applyShortcuts([])
        test("shortcuts-defaults-and-unique-bindings",shortcutItems.map(\.keyEquivalent)==["h","l","o","s","r","a"] && shortcutItems.allSatisfy{$0.keyEquivalentModifierMask==[.command,.shift]})
        let primary=Set(shortcutItems.compactMap(\.action))
        test("shortcuts-legacy-menu-actions-no-double-bindings",NSApp.mainMenu?.items.compactMap(\.submenu).filter{$0.title != "Shortcuts"}.flatMap(\.items).filter{$0.action.map{primary.contains($0)}==true}.allSatisfy{$0.keyEquivalent.isEmpty}==true)
        applyShortcuts(["1","","","","",""])
        test("shortcuts-custom-binding",shortcutItems.first?.keyEquivalent=="1" && shortcutItems.first?.keyEquivalentModifierMask==[.command,.option])
        applyShortcuts(UserDefaults.standard.stringArray(forKey:shortcutPreference) ?? [])
        let helpFixture=MirrorStandbyView(frame:NSRect(x:0,y:0,width:200,height:360))
        helpFixture.layout()
        test("standby-help-visible-and-contained",helpFixture.helpVisible && helpFixture.contentFits)
        var calledHelp=false;helpFixture.onHelp={calledHelp=true};helpFixture.activateHelpForTest()
        test("standby-help-action",calledHelp)
        helpFixture.frame.size=NSSize(width:110,height:112);helpFixture.layout()
        test("standby-help-small-no-clipping",!helpFixture.helpVisible && helpFixture.contentFits)
        for held in [false,true] {
            holdLastFrame=held
            showDeviceOperationWait()
            let help=connectionHelpState.steps.joined(separator:" ").lowercased()
            test("help-device-busy-\(held)",statusLabel.stringValue=="Busy" && help.contains("leave the iphone connected") && !help.contains("cable") && !help.contains("port") && holdLastFrame==held)
        }
        holdLastFrame=false
        setStatus("Connecting iPhone controls…",help:.controlsPending)
        test("help-controls-pending-not-offline",connectionHelpState.title=="Connecting iPhone controls" && connectionHelpState.steps.first?.contains("iPhone is connected")==true)
        setStatus("Missing embedded runtime — reinstall app")
        test("help-missing-runtime-not-offline",connectionHelpState.title=="Connection needs attention" && statusChip.toolTip?.contains("reinstall app")==true)
        setStatus("Waiting for iPhone…")
        test("help-disconnected-still-offers-usb",connectionHelpState.steps.first?.contains("USB cable")==true)
        let helpStates:[ConnectionHelpState]=[.waiting,.retrying,.deviceBusy,.controlsPending,.issue,.setup,.developerMode,.paused,.connected]
        for appearance in [NSAppearance.Name.aqua,.darkAqua] {
            NSAppearance(named:appearance)?.performAsCurrentDrawingAppearance {
                for state in helpStates {
                    let alert=connectionHelpAlert(state)
                    alert.layout()
                    let view=alert.accessoryView as? NSTextField
                    let expected=state.steps.enumerated().map{"\($0.offset+1).  \($0.element)"}.joined(separator:"\n\n")
                    test("help-exposes-steps-\(appearance.rawValue)-\(state)",view?.isAccessibilityElement()==true && view?.accessibilityRole() == .staticText && view?.accessibilityValue()==expected)
                    test("help-sheet-fit-\(appearance.rawValue)-\(state)",view.map{ label in
                        label.fittingSize.height <= label.frame.height &&
                        label.superview?.bounds.insetBy(dx:-1,dy:-1).contains(label.frame)==true
                    }==true && alert.buttons.last?.title=="Stream Diagnostics…" && alert.buttons.last?.isEnabled==true)
                }
            }
        }
        test("app-menu-update-recovery",NSApp.mainMenu?.items.first?.submenu?.items.contains{$0.action == #selector(showUpdateRecovery(_:))}==true)
        for (name,passed) in UpdateRecovery.smokeChecks() {test(name,passed)}
        if let path=ProcessInfo.processInfo.environment["MIRROR_RECOVERY_IDENTITY_FIXTURE"] {
            let url=URL(fileURLWithPath:path).resolvingSymlinksInPath()
            test("recovery-recognizes-actual-signed-app",UpdateRecovery.bundleIdentity(url)?.version=="2.2.8")
        }
        let diagnostics=diagnosticsTimelineView(["+0.0s  iPhone not visible on USB","+0.5s  Controls ready"])
        let diagnosticsText=diagnostics.documentView as? NSTextView
        test("diagnostics-timeline-selectable-not-editable",diagnosticsText?.isSelectable==true && diagnosticsText?.isEditable==false)
        test("diagnostics-timeline-shows-both-ends",diagnosticsText?.string.contains("Controls ready")==true && diagnosticsText?.string.contains("not visible")==true)
        let statusMenu=makeStatusMenu()
        test("status-menu-open",statusMenu.items.first?.action == #selector(showMainWindow(_:)))
        test("status-menu-launch-at-login",statusMenu.items.contains{$0.action == #selector(toggleLaunchAtLogin(_:))})
        test("status-menu-background-renewal",statusMenu.items.contains{$0.action == #selector(toggleBackgroundRenewal(_:))})
        test("status-menu-quit",statusMenu.items.last?.action == #selector(NSApplication.terminate(_:)))
        menuNeedsUpdate(statusMenu)
        test("status-menu-has-manual-check",statusMenu.items.contains{$0.action == #selector(checkProfilesNow(_:))})
        test("status-menu-no-stale-date-on-launch",statusMenu.item(withTag:3)?.isHidden==true)
        test("status-menu-usb-absent-message",profileCheckMessage("Connect and trust exactly one USB iPhone; found 0.").contains("No USB"))
        test("status-menu-mixed-expiry-not-all-clear",profileCheckResultMessage(enrolled:2,unknown:1,due:[]).contains("1 expiry unavailable"))
        test("status-menu-due-and-unknown-both-visible",profileCheckResultMessage(enrolled:2,unknown:1,due:["A"]).contains("Due: A · 1 expiry unavailable"))
        test("status-menu-multiple-usb-message",profileCheckMessage("Connect and trust exactly one USB iPhone; found 2.").contains("More than one"))
        let initialSize=MirrorWindowLayout.preferredSize(visible:NSScreen.main?.visibleFrame.size ?? NSSize(width:900,height:900))
        let actualSize=window.contentRect(forFrameRect:window.frame).size
        test("compact-default-size",abs(actualSize.width-initialSize.width)<1 && abs(actualSize.height-initialSize.height)<1)
        let initialFrame=window.frame
        adaptWindow(VideoGeometry(fullW:1248,fullH:2704,contentW:1248,contentH:2704,rotation:0))
        test("first-portrait-keeps-default-size",window.frame==initialFrame)
        test("outer-frame-only",(root as? MirrorWindowFrame) != nil && root.layer?.cornerRadius == MirrorWindowFrame.radius && root.layer?.masksToBounds == false && root.layer?.borderWidth == 0)
        test("transparent-window-edge",!window.isOpaque && window.backgroundColor == .clear && window.hasShadow)
        test("native-window-controls",window.styleMask.contains(.titled) && window.styleMask.contains(.closable) && window.styleMask.contains(.miniaturizable) && window.standardWindowButton(.closeButton) != nil && window.standardWindowButton(.miniaturizeButton) != nil)
        test("window-resizable-by-default",window.styleMask.contains(.resizable) && window.collectionBehavior.contains(.fullScreenPrimary) && window.standardWindowButton(.zoomButton) != nil)
        let resizeItem=actionItem("Allow Window Resizing",#selector(toggleWindowResizing(_:)))
        test("window-resize-menu-on-at-launch",validateMenuItem(resizeItem) && resizeItem.state == .on)
        let lockedRatio=window.aspectRatio,frameSize=window.frame.size
        test("window-default-resize-preserves-aspect-ratio",lockedRatio.height>0 && abs(lockedRatio.width/lockedRatio.height-frameSize.width/frameSize.height)<0.0001)
        toggleWindowResizing(resizeItem);root.layoutSubtreeIfNeeded()
        test("window-resize-opt-out",!window.styleMask.contains(.resizable) && window.collectionBehavior.contains(.fullScreenNone) && resizeItem.state == .off && window.aspectRatio == .zero)
        toggleWindowResizing(resizeItem);root.layoutSubtreeIfNeeded()
        test("window-resize-reenabled",window.styleMask.contains(.resizable) && window.collectionBehavior.contains(.fullScreenPrimary) && resizeItem.state == .on)
        let enabledRatio=window.aspectRatio,enabledSize=window.frame.size
        test("window-reenabled-preserves-aspect-ratio",enabledRatio.height>0 && abs(enabledRatio.width/enabledRatio.height-enabledSize.width/enabledSize.height)<0.0001)
        // The remaining layout cases intentionally test independent width/height combinations.
        toggleWindowResizing(resizeItem);root.layoutSubtreeIfNeeded()
        test("window-resize-preserves-content",window.contentView === root && phone.window === window)
        toggleMiniMode(nil);test("mini-mode-hides-chrome",chromeViews.allSatisfy{$0.isHidden} && miniStageConstraints.allSatisfy{$0.isActive})
        toggleMiniMode(nil);test("mini-mode-restores-chrome",chromeViews.allSatisfy{!$0.isHidden} && normalStageConstraints.allSatisfy{$0.isActive})
        test("native-titlebar-layout-guide",window.titlebarAppearsTransparent && window.styleMask.contains(.fullSizeContentView) && (window.contentLayoutGuide as? NSLayoutGuide) != nil)
        if let frame=root as? MirrorWindowFrame {
            frame.refreshFrame(fullScreen:true)
            test("fullscreen-no-transparent-corners",frame.layer?.cornerRadius == 0 && frame.layer?.borderWidth == 0 && frame.layer?.masksToBounds == false)
            frame.refreshFrame(fullScreen:false)
            test("exit-fullscreen-restores-exterior",frame.layer?.cornerRadius == MirrorWindowFrame.radius && frame.layer?.borderWidth == 0)
        } else {test("fullscreen-frame-backing",false)}
        test("first-connection-placeholder",!phoneStage.standby.isHidden && !phoneStage.standbyBackground.isHidden && phone.displayLayer.superlayer?.isHidden==true)
        test("standby-separate-from-video",phoneStage.standby.superview === phoneStage && phone.superview === phoneStage && phoneStage.standbyBackground.radius == 13 && !phoneStage.standbyBackground.isHidden)
        test("standby-uses-default-portrait",abs(phoneStage.screenRect.width/phoneStage.screenRect.height-390.0/844.0)<0.0001)
        test("offline-device-controls",controlButtons.allSatisfy{!$0.isEnabled})
        test("offline-update-available",updateButton.isEnabled)
        test("update-centered-icon-and-title",updateButton.image != nil && updateButton.imagePosition == .imageLeading && updateButton.imageHugsTitle && updateButton.alignment == .center)
        let originalUpdateTitle=updateButton.title
        for title in ["Checking…","Updating…"] {
            updateButton.title=title
            test("update-centered-\(title)",updateButton.imageHugsTitle && updateButton.alignment == .center && updateButton.imagePosition == .imageLeading)
        }
        updateButton.title=originalUpdateTitle
        test("offline-camera-disabled",!captureButton.isEnabled)
        test("offline-manager-available",managerButton.isEnabled && ipaButton.isEnabled && managerButton.action != ipaButton.action)
        test("camera-and-rotate-accessible",captureButton.identifier?.rawValue == "capture" && rotateButton.identifier?.rawValue == "rotate")
        let headerIcons=Array(chromeButtons.dropFirst(dockButtons.count).prefix(5))
        test("header-outline-artwork",headerIcons.compactMap{$0.identifier?.rawValue}==["reconnect","capture","pin","ipa","manager"] && headerIcons.allSatisfy{
            $0.image?.isTemplate==true && $0.image?.size==NSSize(width:MirrorWindowLayout.headerGlyphSize,height:MirrorWindowLayout.headerGlyphSize) && ($0 as? MirrorToolButton)?.headerTile==true
        })
        test("header-update-artwork",updateButton.image?.isTemplate==true && updateButton.image?.size==NSSize(width:17,height:17) && (updateButton as? MirrorToolButton)?.headerTile==true)
        let direct=controlButtons.filter{$0.action == #selector(hardware(_:))}.compactMap{$0.identifier?.rawValue}
        let menuHardware=audioMenuItems()+[siriMenuItem()]
        test("hardware-commands",Set(direct+menuHardware.compactMap{$0.representedObject as? String}) == Set(["home","lock","volume-up","volume-down","mute","siri"]))
        test("hardware-menu-actions",menuHardware.allSatisfy{$0.action == #selector(hardwareMenu(_:)) && $0.target === self})
        test("offline-hardware-menu-disabled",menuHardware.allSatisfy{!$0.isEnabled && !validateMenuItem($0)})
        test("dock-order",dockButtons.compactMap{$0.identifier?.rawValue} == ["lock","app-switcher","rotate","home","clipboard","audio","smart-performance","more"])
        test("dock-outline-artwork",dockButtons.allSatisfy{button in
            guard let id=button.identifier?.rawValue,MirrorDockGlyph(rawValue:id) != nil,let image=button.image else{return false}
            return image.isTemplate && image.size == NSSize(width:MirrorWindowLayout.dockGlyphSize,height:MirrorWindowLayout.dockGlyphSize) && (button as? MirrorToolButton)?.dockTile==true
        })
        test("home-violet-rounded-primary",(dockButtons[3] as? MirrorToolButton)?.circular == false && dockButtons[3].contentTintColor == UnimirrorBrand.accent && (dockButtons[3] as? MirrorToolButton)?.primary == true && dockButtons[3].action == #selector(hardware(_:)))
        test("capture-outside-dock",!dockButtons.contains{$0 === captureButton} && captureButton.superview !== dockButtons[3].superview)
        test("performance-button-action",ramButton.action == #selector(toggleSmartPerformance(_:)) && ramButton.target === self && !ramButton.isEnabled)
        let savedPerformance=smartPerformance
        setSmartPerformance(false,persist:false)
        test("performance-off-no-popup",!smartPerformance && !ramButton.primary && window.attachedSheet==nil && ramButton.toolTip?.contains("Off")==true)
        setSmartPerformance(true,persist:false)
        test("performance-on-no-popup",smartPerformance && window.attachedSheet==nil && ramButton.toolTip?.contains("On")==true)
        setSmartPerformance(savedPerformance,persist:false)
        test("legacy-switcher-menu",systemMenuItems().contains{$0.action == #selector(openHomeAppSwitcher(_:))})
        test("dock-all-icons",dockButtons.allSatisfy{$0.image != nil && !($0.toolTip ?? "").isEmpty})
        test("system-shortcut-order",quickButtons.compactMap{$0.identifier?.rawValue}==["notifications","settings","network"])
        test("system-shortcut-icons",quickButtons.allSatisfy{$0.image != nil && !($0.toolTip ?? "").isEmpty && !$0.isEnabled})
        test("offline-system-menu-disabled",systemMenuItems().allSatisfy{!$0.isEnabled && !validateMenuItem($0)})
        test("camera-neutral-emphasis",captureButton.primary && !captureButton.accent && captureButton.contentTintColor == UnimirrorBrand.glyph)
        test("accessible-device-controls",controlButtons.allSatisfy{!($0.toolTip ?? "").isEmpty})
        test("phone-accepts-keyboard",phone.acceptsFirstResponder)
        test("all-chrome-controls-attached",chromeButtons.count == 17 && chromeButtons.allSatisfy{$0.window === window})
        setStatus("Waiting for USB stream: offline",ready:false)
        test("waiting-state",statusLabel.stringValue == "Waiting")
        setStatus("Connected · native HEVC",ready:true);setControls(true)
        test("connected-state",statusLabel.stringValue == "Ready")
        test("connected-placeholder-hidden",phoneStage.standby.isHidden && phone.showsVideo)
        test("connected-device-controls",controlButtons.allSatisfy{$0.isEnabled})
        test("connected-camera-enabled",captureButton.isEnabled)
        test("connected-performance-enabled",ramButton.isEnabled)
        test("dock-hover-press-feedback",(dockButtons+quickButtons).compactMap{$0 as? MirrorToolButton}.count==11 && (dockButtons+quickButtons).allSatisfy{button in
            guard let b=button as? MirrorToolButton else{return false}
            let wasEnabled=b.isEnabled;b.isEnabled=true
            let idle=b.testDockFeedback(hovered:false,pressed:false),hover=b.testDockFeedback(hovered:true,pressed:false),press=b.testDockFeedback(hovered:true,pressed:true)
            b.isEnabled=false
            let disabled=b.testDockFeedback(hovered:true,pressed:true)
            b.isEnabled=wasEnabled
            return b.dockTile && hover.fill>idle.fill && press.fill>hover.fill && disabled.fill<hover.fill
        })
        connected=true
        test("connected-hardware-menu-enabled",(audioMenuItems()+[siriMenuItem()]).allSatisfy{$0.isEnabled && validateMenuItem($0)})
        test("connected-system-menu-enabled",systemMenuItems().allSatisfy{$0.isEnabled && validateMenuItem($0)})
        systemActionBusy=true;setControls(true)
        test("busy-system-shortcuts-disabled",quickButtons.allSatisfy{!$0.isEnabled} && !appSwitcherButton.isEnabled && !ramButton.isEnabled && systemMenuItems().allSatisfy{!$0.isEnabled})
        systemActionBusy=false;setControls(true)
        connected=false
        captureBusy=true;setControls(true);test("busy-camera-disabled",!captureButton.isEnabled)
        captureBusy=false;setControls(true)
        setStatus("Reconnecting…",ready:false);setControls(false)
        test("recovering-shows-standby",!phoneStage.standby.isHidden && !phone.showsVideo && phone.displayLayer.superlayer?.isHidden==true)
        test("recovering-disables-device-controls",controlButtons.allSatisfy{!$0.isEnabled})
        test("recovering-cancels-capture",!captureButton.isEnabled && !captureBusy && captureTask==nil)
        // Cross the header and dock-width thresholds in both directions.
        // Keep the original 800x600 regression and shrink after wide windows.
        let sizes=[MirrorWindowLayout.minimumSize,NSSize(width:266,height:440),NSSize(width:287,height:480),NSSize(width:288,height:480),MirrorWindowLayout.defaultSize,NSSize(width:420,height:740),NSSize(width:435,height:600),NSSize(width:436,height:600),NSSize(width:437,height:600),NSSize(width:800,height:600),NSSize(width:900,height:600),NSSize(width:437,height:480),NSSize(width:435,height:480),MirrorWindowLayout.minimumSize]
        for appearance in [NSAppearance.Name.aqua,.darkAqua] {
            root.appearance=NSAppearance(named:appearance)
            for size in sizes {
                window.setContentSize(size);root.layoutSubtreeIfNeeded()
                phoneStage.layoutSubtreeIfNeeded();phone.layoutSubtreeIfNeeded();phoneStage.standby.layoutSubtreeIfNeeded()
                let label="\(appearance.rawValue)-\(Int(size.width))x\(Int(size.height))"
                let allowed=root.convert(window.contentLayoutRect,from:nil).insetBy(dx:-1,dy:-1)
                let actual=window.contentRect(forFrameRect:window.frame).size
                let actualFits=abs(actual.width-size.width)<1 && abs(actual.height-size.height)<1 && abs(root.bounds.width-actual.width)<1 && abs(root.bounds.height-actual.height)<1
                if !actualFits {
                    print("DETAIL ui/\(label) requested=\(NSStringFromSize(size)) actual=\(NSStringFromSize(actual)) root=\(NSStringFromRect(root.bounds)) allowed=\(NSStringFromRect(allowed))")
                }
                test("\(label)-window-and-root-size",actualFits)
                test("\(label)-rounded-exterior",root.layer?.cornerRadius == MirrorWindowFrame.radius && root.layer?.masksToBounds == false)
                test("\(label)-video-fits",phone.bounds.width>0 && phone.bounds.height>=149 && allowed.contains(phone.convert(phone.bounds,to:root)))
                let screen=phoneStage.screenRect,shell=phoneStage.shell.frame
                test("\(label)-shell-centered",abs(screen.midX-phoneStage.bounds.midX)<0.5 && abs(screen.midY-phoneStage.bounds.midY)<0.5 && shell.insetBy(dx:-0.5,dy:-0.5).contains(screen) && phoneStage.bounds.insetBy(dx:-0.5,dy:-0.5).contains(shell))
                test("\(label)-hairline-bezel",abs(shell.width-screen.width-2*PhoneStageLayout.bezel)<0.5 && phoneStage.shell.layer?.shadowOpacity==0)
                test("\(label)-standby-contained",phoneStage.standby.frame==screen && phoneStage.standby.contentFits)
                test("\(label)-standby-layer-visibility",!phoneStage.standby.isHidden && !phoneStage.standbyBackground.isHidden && phone.displayLayer.superlayer?.isHidden==true)
                let buttons=chromeButtons
                let videoRect=phone.convert(phone.bounds,to:root)
                let outside=buttons.filter{ $0.window !== window || $0.bounds.width<=0 || $0.bounds.height<=0 || !allowed.contains($0.convert($0.bounds,to:root)) }
                if !outside.isEmpty || !allowed.contains(videoRect) {
                    print("DETAIL ui/\(label) root=\(NSStringFromRect(root.bounds)) allowed=\(NSStringFromRect(allowed)) video=\(NSStringFromRect(videoRect))")
                    for button in outside {print("DETAIL ui/\(label) outside=\(button.identifier?.rawValue ?? button.title) frame=\(NSStringFromRect(button.convert(button.bounds,to:root)))")}
                }
                test("\(label)-buttons-fit",outside.isEmpty)
                let overlaps=buttons.filter{ $0.convert($0.bounds,to:root).intersects(videoRect) }
                for button in overlaps {
                    print("DETAIL ui/\(label) control=\(button.toolTip ?? button.title) frame=\(NSStringFromRect(button.convert(button.bounds,to:root))) video=\(NSStringFromRect(videoRect))")
                }
                test("\(label)-no-video-overlap",overlaps.isEmpty)
                statusChip.layoutSubtreeIfNeeded()
                let headerRects=headerIcons.map{$0.convert($0.bounds,to:root)}
                let updateRect=updateButton.convert(updateButton.bounds,to:root)
                let chipRect=statusChip.convert(statusChip.bounds,to:root)
                let actionRects=headerRects+[updateRect]
                test("\(label)-header-comfortable-spacing",actionRects.count==6 && zip(actionRects,actionRects.dropFirst()).allSatisfy{
                    abs($0.1.minX-$0.0.maxX-MirrorWindowLayout.headerSpacing)<1
                } && actionRects.allSatisfy{abs($0.midY-updateRect.midY)<0.5})
                test("\(label)-header-status-does-not-squeeze-actions",chipRect.width>=MirrorWindowLayout.headerStatusMinimum-0.5 && headerRects.first.map{$0.minX-chipRect.maxX>=MirrorWindowLayout.headerStatusGap-0.5}==true && allowed.contains(chipRect))
                test("\(label)-header-status-responsive",statusLabel.isHidden==(chipRect.width<MirrorWindowLayout.headerStatusTextThreshold) && statusChip.bounds.contains(statusDot.frame) && (statusLabel.isHidden || statusChip.bounds.contains(statusLabel.frame)))
                let availableStatus=size.width-2*MirrorWindowLayout.headerSidePadding-MirrorWindowLayout.headerActionsWidth-MirrorWindowLayout.headerStatusGap
                let expectedStatus=availableStatus<MirrorWindowLayout.headerStatusTextThreshold ? MirrorWindowLayout.headerStatusMinimum:min(MirrorWindowLayout.headerStatusPreferred,availableStatus)
                test("\(label)-header-exact-status-width",abs(chipRect.width-expectedStatus)<0.5 && statusLabel.isHidden==(availableStatus<MirrorWindowLayout.headerStatusTextThreshold))
                test("\(label)-header-icons-aligned",headerRects.count==5 && headerRects.allSatisfy{rect in
                    abs(rect.width-MirrorWindowLayout.headerButtonSize)<0.5 && abs(rect.height-MirrorWindowLayout.headerButtonSize)<0.5 && abs(rect.midY-headerRects[0].midY)<0.5
                } && zip(headerRects,headerRects.dropFirst()).allSatisfy{abs($0.1.minX-$0.0.maxX-MirrorWindowLayout.headerSpacing)<1})
                let panel=dockButtons[0].superview!
                panel.layoutSubtreeIfNeeded()
                let panelRect=panel.convert(panel.bounds,to:root)
                let dockRects=dockButtons.map{$0.convert($0.bounds,to:root)}
                let quickRects=quickButtons.map{$0.convert($0.bounds,to:root)}
                let pitch=(panelRect.width-12)/8
                let cameraRect=captureButton.convert(captureButton.bounds,to:root)
                let host=panel.superview!
                let hostRect=host.convert(host.bounds,to:root)
                let expectedDockWidth=MirrorWindowLayout.dockPanelWidth(windowWidth:size.width)
                test("\(label)-dock-host-spans-window",host.superview === root && abs(hostRect.width-size.width)<1 && abs(hostRect.minX-root.bounds.minX)<0.5 && panel.translatesAutoresizingMaskIntoConstraints)
                test("\(label)-dock-responsive-width",abs(panelRect.width-expectedDockWidth)<1 && abs(panelRect.midX-(root.bounds.minX+size.width/2))<1)
                test("\(label)-dock-within-host",hostRect.insetBy(dx:-0.5,dy:-0.5).contains(panelRect) && panelRect.minX-hostRect.minX>=MirrorWindowLayout.dockSidePadding-0.5 && hostRect.maxX-panelRect.maxX>=MirrorWindowLayout.dockSidePadding-0.5 && abs(panelRect.height-hostRect.height)<0.5)
                test("\(label)-dock-spacing",dockRects.count==8 && dockRects.allSatisfy{rect in
                    abs(rect.width-dockRects[0].width)<0.5 && abs(rect.height-dockRects[0].height)<0.5 && abs(rect.midY-dockRects[0].midY)<0.5 && panelRect.insetBy(dx:-0.5,dy:-0.5).contains(rect)
                } && zip(dockRects,dockRects.dropFirst()).allSatisfy{abs($0.1.midX-$0.0.midX-pitch)<1 && $0.1.minX-$0.0.maxX>=2})
                test("\(label)-dock-symmetric",abs((dockRects.first!.midX+dockRects.last!.midX)/2-root.bounds.midX)<1)
                test("\(label)-camera-outside-dock",dockRects.allSatisfy{!$0.intersects(cameraRect)} && cameraRect.minY>=videoRect.maxY-0.5)
                let allRects=buttons.map{$0.convert($0.bounds,to:root)}
                test("\(label)-chrome-no-overlap",allRects.enumerated().allSatisfy{index,rect in allRects.dropFirst(index+1).allSatisfy{!rect.intersects($0)}})
                let quickPitch=(panelRect.width-12)/3
                test("\(label)-quick-row-fit",quickRects.count==3 && quickRects.allSatisfy{abs($0.width-(quickPitch-3))<1 && abs($0.height-MirrorWindowLayout.quickRowHeight)<0.5 && panelRect.insetBy(dx:-0.5,dy:-0.5).contains($0)})
                test("\(label)-quick-row-separated",quickRects.allSatisfy{q in dockRects.allSatisfy{!q.intersects($0)}})
                test("\(label)-quick-row-spacing",zip(quickRects,quickRects.dropFirst()).allSatisfy{abs($0.1.midX-$0.0.midX-quickPitch)<1 && $0.1.minX-$0.0.maxX>=2})
                test("\(label)-quick-row-centered",abs(quickRects[1].midX-root.bounds.midX)<1)
                test("\(label)-quick-title-fits",quickButtons[0].title==(quickRects[0].width>=MirrorWindowLayout.quickFullTitleWidth ? "Notifications":"Alerts"))
            }
        }
        for r in [0,90,180,270] {
            phoneStage.updateGeometry(VideoGeometry(fullW:1248,fullH:2704,contentW:1248,contentH:2704,rotation:r))
            root.layoutSubtreeIfNeeded();phoneStage.layoutSubtreeIfNeeded();phone.layoutSubtreeIfNeeded();phoneStage.standby.layoutSubtreeIfNeeded()
            let rect=phoneStage.screenRect
            test("rotation-\(r)-aligned-stage",rect==phone.contentRect && phoneStage.standby.frame==rect && phoneStage.shell.frame.insetBy(dx:-0.5,dy:-0.5).contains(rect) && phoneStage.standby.contentFits)
            setStatus("Connected · native HEVC",ready:true)
            test("rotation-\(r)-live-visible",phoneStage.standby.isHidden && phoneStage.standbyBackground.isHidden && phone.displayLayer.superlayer?.isHidden==false)
            setStatus("Reconnecting…",ready:false)
            test("rotation-\(r)-stable-recovery",phoneStage.screenRect==rect && !phoneStage.standby.isHidden && !phoneStage.standbyBackground.isHidden && phone.displayLayer.superlayer?.isHidden==true)
            let frame=phone.displayLayer.frame
            test("rotation-\(r)-renderer-bounds",frame.width>0 && frame.height>0 && frame.width.isFinite && frame.height.isFinite)
            if let clip=phone.displayLayer.superlayer {
                test("rotation-\(r)-rectangular-video",clip.masksToBounds && clip.cornerRadius == 0 && clip.borderWidth == 0 && phone.displayLayer.cornerRadius == 0)
                test("rotation-\(r)-video-aspect-preserved",abs(frame.width/frame.height-1248.0/2704.0)<0.0001)
            } else {test("rotation-\(r)-rectangular-video",false)}
        }
        // Fit from actual layout and verify that the controls still fit.
        window.setContentSize(NSSize(width:420,height:740))
        phoneStage.updateGeometry(VideoGeometry(fullW:1248,fullH:2704,contentW:1248,contentH:2704,rotation:0))
        root.layoutSubtreeIfNeeded();phoneStage.layoutSubtreeIfNeeded()
        let available=(window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x:0,y:0,width:900,height:900)
        let expectedWidth=MirrorWindowLayout.fittedWidth(stageHeight:phoneStage.bounds.height,size:CGSize(width:1248,height:2704),visibleWidth:available.width)
        fitWindow(nil);root.layoutSubtreeIfNeeded();phoneStage.layoutSubtreeIfNeeded();phone.layoutSubtreeIfNeeded()
        let fitted=window.contentRect(forFrameRect:window.frame).size
        test("fit-window-actual-stage-width",expectedWidth.map{abs(fitted.width-$0)<1} ?? false)
        test("fit-window-preserves-height",abs(fitted.height-740)<1)
        test("fit-window-no-control-overlap",chromeButtons.allSatisfy{!$0.convert($0.bounds,to:root).intersects(phoneStage.convert(phoneStage.screenRect,to:root))})
        test("fit-window-full-rectangular-preview",phoneStage.screenRect==phone.contentRect && abs(phone.contentRect.width/phone.contentRect.height-1248.0/2704.0)<0.0001)
        // Exercise a screen-bounded portrait frame rather than the artificial
        // 740-point layout fixture, which can exceed a small CI display.
        if !window.styleMask.contains(.resizable){toggleWindowResizing(resizeItem)}
        window.aspectRatio = .zero
        window.setContentSize(MirrorWindowLayout.preferredSize(visible:available.size))
        lockResizeAspectRatio();root.layoutSubtreeIfNeeded();phoneStage.layoutSubtreeIfNeeded()
        let portrait=window.frame
        let landscapeGeometry=VideoGeometry(fullW:2704,fullH:1248,contentW:2704,contentH:1248,rotation:0,deviceRotation:90)
        phoneStage.updateGeometry(landscapeGeometry);adaptWindow(landscapeGeometry)
        root.layoutSubtreeIfNeeded();phoneStage.layoutSubtreeIfNeeded();phone.layoutSubtreeIfNeeded()
        test("auto-landscape-window",windowLandscape && window.frame.width>window.frame.height && phoneStage.screenRect.width>phoneStage.screenRect.height)
        let landscapeFrame=window.frame
        adaptWindow(landscapeGeometry)
        test("auto-landscape-no-repeat",window.frame==landscapeFrame)
        let portraitGeometry=VideoGeometry(fullW:1248,fullH:2704,contentW:1248,contentH:2704,rotation:0,deviceRotation:0)
        phoneStage.updateGeometry(portraitGeometry);adaptWindow(portraitGeometry)
        test("auto-portrait-restores-size",!windowLandscape && abs(window.frame.width-portrait.width)<1 && abs(window.frame.height-portrait.height)<1)
        test("auto-portrait-restores-resize-lock",abs(window.aspectRatio.width/window.aspectRatio.height-window.frame.width/window.frame.height)<0.0001)
        let manager=DeviceManager()
        for (name,ok) in manager.smokeChecks(){test(name,ok)}
        for (name,ok) in recordingAudioSmokeChecks(){test(name,ok)}
        if let directory=ProcessInfo.processInfo.environment["UNIMIRROR_UI_PREVIEW_DIR"] {
            holdLastFrame=false;showingUSBRecovery=false
            setStatus("Connecting to iPhone…");setClipStatus("Clipboard sync off")
            for (name,appearance,width,height) in [("Light",NSAppearance.Name.aqua,350.0,700.0),
                                                   ("Dark",NSAppearance.Name.darkAqua,350.0,700.0),
                                                   ("Compact",NSAppearance.Name.aqua,265.0,440.0)] {
                window.appearance=NSAppearance(named:appearance);root.appearance=window.appearance;window.setContentSize(NSSize(width:width,height:height))
                root.layoutSubtreeIfNeeded();root.displayIfNeeded()
                let bitmap=root.bitmapImageRepForCachingDisplay(in:root.bounds)
                if let bitmap {
                    root.effectiveAppearance.performAsCurrentDrawingAppearance {root.cacheDisplay(in:root.bounds,to:bitmap)}
                    let url=URL(fileURLWithPath:directory).appendingPathComponent("UniMirror-"+name+".png")
                    let data=bitmap.representation(using:.png,properties:[:])
                    try? data?.write(to:url)
                }
                test("ui-preview-"+name,bitmap != nil)
            }
        }
        print("AppKit smoke: \(passed) passed, \(failed) failed")
        return failed == 0
    }
    #endif
    func windowDidEnterFullScreen(_ notification:Notification){(window.contentView as? MirrorWindowFrame)?.refreshFrame(fullScreen:true)}
    func windowDidExitFullScreen(_ notification:Notification){
        (window.contentView as? MirrorWindowFrame)?.refreshFrame(fullScreen:false);window.invalidateShadow()
        if let geometry=phone.geometry{adaptWindow(geometry)}
    }
    func windowDidEndLiveResize(_ notification:Notification){if let geometry=phone.geometry{adaptWindow(geometry)}}
    func windowDidDeminiaturize(_ notification:Notification){if let geometry=phone.geometry{adaptWindow(geometry)}}
    func windowDidEndSheet(_ notification:Notification){
        DispatchQueue.main.async{[weak self] in
            guard let self=self,let geometry=self.phone.geometry else{return};self.adaptWindow(geometry)
        }
    }
    func windowDidBecomeKey(_ notification:Notification){(window.contentView as? MirrorWindowFrame)?.refreshFrame()}
    func windowDidResignKey(_ notification:Notification){phone.cancelInput();(window.contentView as? MirrorWindowFrame)?.refreshFrame()}
    func windowShouldClose(_ sender:NSWindow)->Bool {
        if sender === window && backgroundRenewal && !recording && !recordingStopping && sender.attachedSheet==nil {
            sender.orderOut(nil)
            return false
        }
        return true
    }
    func windowWillClose(_ notification:Notification){NSApp.terminate(nil)}
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool {!backgroundRenewal}
    func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply {
        if deviceManager?.hasActiveRenewal==true {
            let alert=NSAlert();alert.messageText="IPA renewal is running";alert.informativeText="Wait for the current signing/install operation to finish before quitting.";alert.addButton(withTitle:"OK");alert.runModal();return .terminateCancel
        }
        guard recording else{return .terminateNow}
        pendingRecordingQuit=true;recordingStopping=true;stream?.stopRecording()
        // Large MP4 remuxes may take longer than the old video-only
        // finalization. Never force quit in the middle of replacing a clip.
        DispatchQueue.main.asyncAfter(deadline:.now()+120){[weak self] in
            guard let self=self,self.pendingRecordingQuit else{return}
            self.pendingRecordingQuit=false;NSApp.reply(toApplicationShouldTerminate:false)
            let alert=NSAlert();alert.messageText="Recording is still finalizing"
            alert.informativeText="The original recording is being preserved. Quit was cancelled to avoid interrupting video/audio finalization."
            alert.addButton(withTitle:"OK");alert.runModal()
        }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification:Notification) {
        expiryTimer?.invalidate();expiryTimer=nil
        if let item=statusItem {NSStatusBar.system.removeStatusItem(item);statusItem=nil}
        stopNativeAudio();cancelInputHandshake();setLiveActivity(false)
        closing=true;captureEpoch+=1;captureTask?.cancel();restartWork?.cancel();bridgeGeneration+=1;phone.stopInputLocally();clipboard?.setConnected(false);pump?.reset();stream?.stop();api?.stop()
        if let p=bridge,p.isRunning {p.interrupt()};clearSetup();try? logHandle?.close()
    }
}
@main struct Main {
    @MainActor static func main() {
        #if !MIRROR_UI_TESTS
        if let result=UnimirrorBrand.helperResult(ProcessInfo.processInfo.arguments) {exit(result)}
        #endif
        let app=NSApplication.shared;let controller=MirrorController()
        #if MIRROR_UI_TESTS
        app.setActivationPolicy(.accessory)
        exit(controller.runUISmokeTests() ? 0 : 1)
        #else
        app.delegate=controller;withExtendedLifetime(controller){app.run()}
        #endif
    }
}

