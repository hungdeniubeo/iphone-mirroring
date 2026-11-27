import AppKit
import Foundation

final class MirrorController:NSObject,NSApplicationDelegate,NSWindowDelegate {
    private var window:NSWindow!, phone:PhoneView!
    private var statusDot:NSView!
    private var statusLabel:NSTextField!, statsLabel:NSTextField!, clipLabel:NSTextField!
    private var pinButton:NSButton!, clipboardButton:NSButton!, updateButton:NSButton!
    private var updater:ReleaseUpdater?
    private var restartCount=0, restartWork:DispatchWorkItem?, bridgeStarted=0.0
    private var controlButtons=[NSButton]()
    private var api:NativeAPI!, stream:NativeStream!, pump:InputPump!, clipboard:ClipboardSync!
    private var bridge:Process?, bridgeGeneration=0, closing=false, connected=false
    private var logURL:URL?, logHandle:FileHandle?
    private var stats:StreamStats?, hidWait=0.0,hidAck=0.0,hidQ=0
    private let port=8766
    private var token=""
    private var clipboardEnabled=false
    func applicationDidFinishLaunching(_ notification:Notification) {
        NSApp.setActivationPolicy(.regular);makeMenu();makeWindow();launchBridge();NSApp.activate(ignoringOtherApps:true)
    }
    private func makeMenu() {
        let main=NSMenu();let appItem=NSMenuItem();main.addItem(appItem)
        let appMenu=NSMenu(title:"iPhoneMirror Unified")
        appMenu.addItem(NSMenuItem(title:"About iPhoneMirror",action:#selector(NSApplication.orderFrontStandardAboutPanel(_:)),keyEquivalent:""))
        let update=NSMenuItem(title:"Check for Updates…",action:#selector(checkUpdate(_:)),keyEquivalent:"");update.target=self;appMenu.addItem(update)
        appMenu.addItem(.separator());appMenu.addItem(NSMenuItem(title:"Quit iPhoneMirror Unified",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q"));appItem.submenu=appMenu
        let editItem=NSMenuItem();main.addItem(editItem);let edit=NSMenu(title:"Edit")
        edit.addItem(NSMenuItem(title:"Cut",action:#selector(NSText.cut(_:)),keyEquivalent:"x"))
        edit.addItem(NSMenuItem(title:"Copy",action:#selector(NSText.copy(_:)),keyEquivalent:"c"))
        edit.addItem(NSMenuItem(title:"Paste",action:#selector(NSText.paste(_:)),keyEquivalent:"v"))
        edit.addItem(NSMenuItem(title:"Select All",action:#selector(NSText.selectAll(_:)),keyEquivalent:"a"));editItem.submenu=edit
        let viewItem=NSMenuItem();main.addItem(viewItem);let viewMenu=NSMenu(title:"View")
        let full=NSMenuItem(title:"Toggle Full Screen",action:#selector(NSWindow.toggleFullScreen(_:)),keyEquivalent:"f");full.keyEquivalentModifierMask=[.command,.control];viewMenu.addItem(full);viewItem.submenu=viewMenu
        let fit=NSMenuItem(title:"Fit Window to iPhone",action:#selector(fitWindow(_:)),keyEquivalent:"");fit.target=self;viewMenu.addItem(fit)
        viewMenu.addItem(.separator())
        let diagnostics=NSMenuItem(title:"Stream Diagnostics…",action:#selector(showDiagnostics(_:)),keyEquivalent:"");diagnostics.target=self;viewMenu.addItem(diagnostics)
        let logs=NSMenuItem(title:"Open Bridge Log",action:#selector(showLog(_:)),keyEquivalent:"");logs.target=self;viewMenu.addItem(logs)
        NSApp.mainMenu=main
    }
    private func label(_ text:String, size:CGFloat=11,mono:Bool=false)->NSTextField {
        let l=NSTextField(labelWithString:text);l.font=mono ? .monospacedSystemFont(ofSize:size,weight:.regular):.systemFont(ofSize:size)
        l.textColor = .secondaryLabelColor;l.lineBreakMode = .byTruncatingTail;l.maximumNumberOfLines=1;return l
    }
    // Keep the native renderer and all input handlers untouched. This chrome
    // is laid out in AppKit points, independently of the HEVC coded resolution.
    private func iconButton(_ title:String,_ symbol:String,_ action:Selector,_ id:String="",size:CGFloat=30)->NSButton {
        let b=NSButton(title:"",target:self,action:action)
        b.bezelStyle = .texturedRounded;b.controlSize = .small
        b.showsBorderOnlyWhileMouseInside=true;b.refusesFirstResponder=true
        b.identifier=NSUserInterfaceItemIdentifier(id);b.toolTip=title
        b.setAccessibilityLabel(title)
        if let image=NSImage(systemSymbolName:symbol,accessibilityDescription:title) {
            b.image=image.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize:15,weight:.medium)) ?? image
            b.imagePosition = .imageOnly
        } else {b.title=String(title.prefix(1))}
        b.contentTintColor = .labelColor
        b.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([b.widthAnchor.constraint(equalToConstant:size),b.heightAnchor.constraint(equalToConstant:size)])
        return b
    }
    private func control(_ title:String,_ id:String,_ symbol:String)->NSButton {
        let b=iconButton(title,symbol,#selector(hardware(_:)),id);controlButtons.append(b);return b
    }
    private func railSeparator()->NSView {
        let line=NSBox();line.boxType = .separator;line.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([line.widthAnchor.constraint(equalToConstant:20),line.heightAnchor.constraint(equalToConstant:1)])
        return line
    }
    private func setStatus(_ text:String,ready:Bool=false) {
        statusLabel.stringValue=ready ? "USB connected" : text
        statusLabel.toolTip=text
        statusDot.layer?.backgroundColor=(ready ? NSColor.systemGreen : NSColor.tertiaryLabelColor).cgColor
    }
    private func setClipStatus(_ text:String) {
        clipLabel.stringValue=text;clipLabel.toolTip=text
    }
    private func makeWindow() {
        // A portrait-first default, adapted to the available desktop height.
        // Preserve a little extra room for the rail and the compact status area.
        let visible=NSScreen.main?.visibleFrame.size ?? NSSize(width:900,height:900)
        let h=min(820,max(490,visible.height-64))
        let w=min(max(288,(h-94)*CGFloat(1248.0/2704.0)+71),max(288,visible.width-32))
        window=NSWindow(contentRect:NSRect(x:0,y:0,width:w,height:h),styleMask:[.titled,.closable,.miniaturizable,.resizable],backing:.buffered,defer:false)
        window.title="iPhoneMirror";window.contentMinSize=NSSize(width:300,height:440)
        window.collectionBehavior=[.fullScreenPrimary];window.isReleasedWhenClosed=false;window.delegate=self
        window.backgroundColor = .windowBackgroundColor
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.tabbingMode = .disallowed
        let root=NSView();window.contentView=root
        phone=PhoneView(frame:.zero);phone.translatesAutoresizingMaskIntoConstraints=false
        // Remove the large black letterbox around the phone. The actual video
        // clip layer stays opaque, and its scale/touch coordinates are unchanged.
        phone.layer?.backgroundColor=NSColor.clear.cgColor

        statusDot=NSView();statusDot.wantsLayer=true;statusDot.layer?.cornerRadius=3
        statusDot.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([statusDot.widthAnchor.constraint(equalToConstant:6),statusDot.heightAnchor.constraint(equalToConstant:6)])
        statusLabel=label("Starting USB bridge…",size:11)
        statusLabel.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        statusLabel.setContentHuggingPriority(.defaultLow,for:.horizontal)
        let retry=iconButton("Reconnect","arrow.clockwise",#selector(reconnect(_:)),size:26)
        pinButton=iconButton("Keep window on top","pin",#selector(togglePin(_:)),size:26)
        let logs=iconButton("Open bridge log","doc.text",#selector(showLog(_:)),size:26)
        updateButton=NSButton(title:"Update",target:self,action:#selector(checkUpdate(_:)))
        updateButton.bezelStyle = .rounded;updateButton.controlSize = .small;updateButton.refusesFirstResponder=true
        updateButton.image=NSImage(systemSymbolName:"arrow.down.circle",accessibilityDescription:"Check for updates")
        updateButton.imagePosition = .imageLeading;updateButton.toolTip="Check GitHub for a new version"
        updateButton.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([updateButton.widthAnchor.constraint(equalToConstant:76),updateButton.heightAnchor.constraint(equalToConstant:26)])
        let header=NSStackView(views:[statusDot,statusLabel,retry,pinButton,logs,updateButton])
        header.orientation = .horizontal;header.alignment = .centerY;header.spacing=5
        header.translatesAutoresizingMaskIntoConstraints=false

        let swipeButton=iconButton("Swipe in four directions","arrow.up.and.down.and.arrow.left.and.right",#selector(showSwipeMenu(_:)))
        let rotateButton=iconButton("Rotate screen","rotate.right",#selector(showRotateMenu(_:)))
        clipboardButton=iconButton("Clipboard and Unicode text","clipboard",#selector(showClipboardMenu(_:)))
        controlButtons += [swipeButton,rotateButton,clipboardButton]
        let rail=NSStackView(views:[
            control("Home","home","house"),control("Lock","lock","lock"),railSeparator(),
            control("Volume up","volume-up","speaker.wave.3"),control("Volume down","volume-down","speaker.wave.1"),
            control("Mute","mute","speaker.slash"),control("Siri","siri","waveform"),railSeparator(),
            swipeButton,rotateButton,railSeparator(),clipboardButton
        ])
        rail.orientation = .vertical;rail.alignment = .centerX;rail.spacing=3
        rail.translatesAutoresizingMaskIntoConstraints=false
        // The rail stays compact and attached to the video, never a second app.
        let railPanel=NSVisualEffectView();railPanel.material = .sidebar;railPanel.blendingMode = .withinWindow;railPanel.state = .active
        railPanel.wantsLayer=true;railPanel.layer?.cornerRadius=12;railPanel.layer?.masksToBounds=true;railPanel.translatesAutoresizingMaskIntoConstraints=false
        let divider=NSBox();divider.boxType = .separator;divider.translatesAutoresizingMaskIntoConstraints=false
        // A horizontal hairline visually separates the utility bar from the video.
        clipLabel=label("⌘C / ⌘V · Text sync off",size:10)
        statsLabel=label("Waiting for stream…",size:10,mono:true)
        statsLabel.toolTip="Detailed stream diagnostics are available in the View menu."
        for l in [clipLabel!,statsLabel!] {
            l.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
            l.setContentHuggingPriority(.defaultLow,for:.horizontal)
        }
        let footer=NSStackView(views:[clipLabel,statsLabel]);footer.orientation = .vertical;footer.alignment = .leading;footer.spacing=2
        footer.translatesAutoresizingMaskIntoConstraints=false
        root.addSubview(header);root.addSubview(divider);root.addSubview(phone);root.addSubview(railPanel);root.addSubview(rail);root.addSubview(footer)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo:root.topAnchor,constant:4),header.leadingAnchor.constraint(equalTo:root.leadingAnchor,constant:11),header.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:-8),
            divider.topAnchor.constraint(equalTo:header.bottomAnchor,constant:3),divider.leadingAnchor.constraint(equalTo:root.leadingAnchor,constant:8),divider.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:-8),divider.heightAnchor.constraint(equalToConstant:1),
            phone.topAnchor.constraint(equalTo:divider.bottomAnchor,constant:2),phone.leadingAnchor.constraint(equalTo:root.leadingAnchor,constant:6),phone.trailingAnchor.constraint(equalTo:rail.leadingAnchor,constant:-4),
            rail.widthAnchor.constraint(equalToConstant:38),rail.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:-7),rail.topAnchor.constraint(equalTo:phone.topAnchor,constant:9),rail.bottomAnchor.constraint(lessThanOrEqualTo:phone.bottomAnchor,constant:-6),
            railPanel.leadingAnchor.constraint(equalTo:rail.leadingAnchor,constant:-1),railPanel.trailingAnchor.constraint(equalTo:rail.trailingAnchor,constant:1),railPanel.topAnchor.constraint(equalTo:rail.topAnchor,constant:-4),railPanel.bottomAnchor.constraint(equalTo:rail.bottomAnchor,constant:4),
            footer.topAnchor.constraint(equalTo:phone.bottomAnchor,constant:3),footer.leadingAnchor.constraint(equalTo:root.leadingAnchor,constant:11),footer.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:-11),footer.bottomAnchor.constraint(equalTo:root.bottomAnchor,constant:-7),
            phone.heightAnchor.constraint(greaterThanOrEqualToConstant:150),clipLabel.widthAnchor.constraint(lessThanOrEqualTo:footer.widthAnchor),statsLabel.widthAnchor.constraint(lessThanOrEqualTo:footer.widthAnchor)
        ])
        setControls(false);setStatus("Starting USB bridge…");window.center()
        window.setFrameAutosaveName("iPhoneMirrorUnified.main")
        window.makeKeyAndOrderFront(nil);window.makeFirstResponder(phone)
    }
    private func setControls(_ on:Bool) {controlButtons.forEach{$0.isEnabled=on}}
    private func actionItem(_ title:String,_ action:Selector,tag:String?=nil)->NSMenuItem {
        let item=NSMenuItem(title:title,action:action,keyEquivalent:"");item.target=self;item.representedObject=tag;return item
    }
    private func showMenu(_ items:[NSMenuItem],from sender:NSButton) {
        let menu=NSMenu();menu.autoenablesItems=false
        for item in items {menu.addItem(item)}
        menu.popUp(positioning:nil,at:NSPoint(x:0,y:sender.bounds.midY),in:sender)
    }
    @objc private func showSwipeMenu(_ sender:NSButton) {
        guard connected else{return}
        showMenu([actionItem("Swipe up",#selector(swipeMenu(_:)),tag:"up"),actionItem("Swipe down",#selector(swipeMenu(_:)),tag:"down"),actionItem("Swipe left",#selector(swipeMenu(_:)),tag:"left"),actionItem("Swipe right",#selector(swipeMenu(_:)),tag:"right")],from:sender)
    }
    @objc private func showRotateMenu(_ sender:NSButton) {
        guard connected else{return}
        showMenu([actionItem("Rotate left",#selector(rotateMenu(_:)),tag:"left"),actionItem("Rotate right",#selector(rotateMenu(_:)),tag:"right")],from:sender)
    }
    @objc private func showClipboardMenu(_ sender:NSButton) {
        guard connected else{return}
        let sync=actionItem("Auto-sync text",#selector(toggleSync(_:)));sync.state=clipboardEnabled ? .on : .off
        showMenu([actionItem("Paste from Mac (⌘V)",#selector(pasteText(_:))),actionItem("Type text…",#selector(typeText(_:))),.separator(),actionItem("Push Mac clipboard to iPhone",#selector(pushText(_:))),actionItem("Pull iPhone clipboard to Mac",#selector(pullText(_:))),.separator(),sync],from:sender)
    }
    @objc private func fitWindow(_ sender:Any?) {
        guard !window.styleMask.contains(.fullScreen) else{return}
        let g=phone.geometry,side=g.map{$0.rotation==90 || $0.rotation==270} ?? false
        let ratio=g.map{side ? $0.contentH/$0.contentW : $0.contentW/$0.contentH} ?? 1248.0/2704.0
        guard ratio.isFinite,ratio>0 else{return}
        let available=(window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x:0,y:0,width:900,height:900)
        let chrome=max(0,window.frame.height-phone.bounds.height)
        let h=min(phone.bounds.height,max(150,available.height-chrome-20))
        let w=min(available.width-20,max(280,(h-16)*CGFloat(ratio)+71))
        guard let root=window.contentView else{return}
        window.setContentSize(NSSize(width:w,height:root.bounds.height))
        var frame=window.frame
        frame.origin.x=max(available.minX,min(frame.origin.x,available.maxX-frame.width))
        frame.origin.y=max(available.minY,min(frame.origin.y,available.maxY-frame.height))
        window.setFrameOrigin(frame.origin)
        window.makeFirstResponder(phone)
    }
    @objc private func showDiagnostics(_ sender:Any?) {
        let alert=NSAlert();alert.messageText="Stream diagnostics"
        alert.informativeText=statsLabel.toolTip ?? statsLabel.stringValue
        alert.addButton(withTitle:"Done");alert.addButton(withTitle:"Open Log")
        alert.beginSheetModal(for:window){[weak self] result in if result == .alertSecondButtonReturn{self?.showLog(nil)}}
    }
    @objc private func checkUpdate(_ sender:Any?) {
        if updater == nil {
            updater=ReleaseUpdater(window:window)
            updater?.onState={[weak self] text,enabled in self?.updateButton.title=text;self?.updateButton.isEnabled=enabled}
        }
        updater?.check()
    }
    private func scheduleBridgeRestart() {
        guard !closing else{return}
        restartWork?.cancel()
        if ProcessInfo.processInfo.systemUptime-bridgeStarted>60 {restartCount=0}
        restartCount+=1
        if restartCount>6 {setStatus("USB bridge stopped · Reconnect to retry");return}
        let delay=min(30.0,2.0*pow(1.8,Double(restartCount-1)))
        setStatus("USB bridge restarting…")
        let g=bridgeGeneration
        let work=DispatchWorkItem{[weak self] in
            guard let self=self,!self.closing,self.bridgeGeneration==g,self.bridge==nil else{return}
            self.launchBridge()
        }
        restartWork=work;DispatchQueue.main.asyncAfter(deadline:.now()+delay,execute:work)
    }
    private func launchBridge() {
        guard !closing else{return}
        restartWork?.cancel();restartWork=nil;bridgeGeneration+=1;let g=bridgeGeneration
        bridgeStarted=ProcessInfo.processInfo.systemUptime
        token=UUID().uuidString+UUID().uuidString
        guard let script=Bundle.main.url(forResource:"bridge",withExtension:"py"),let resources=Bundle.main.resourceURL else{setStatus("Missing bridge resources — reinstall app");return}
        let runtime=resources.appendingPathComponent("runtime",isDirectory:true)
        let python=runtime.appendingPathComponent("bin/python3.13")
        let embedded=FileManager.default.isExecutableFile(atPath:python.path)
        var executable=python
        if !embedded {
            guard let uvFile=Bundle.main.url(forResource:"uv-path",withExtension:"txt"),let raw=try? String(contentsOf:uvFile,encoding:.utf8) else{setStatus("Missing embedded runtime — reinstall app");return}
            executable=URL(fileURLWithPath:raw.trimmingCharacters(in:.whitespacesAndNewlines))
            guard FileManager.default.isExecutableFile(atPath:executable.path) else{setStatus("Runtime unavailable — reinstall app");return}
        }
        let log=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/iPhoneMirrorUnified.log")
        do {try FileManager.default.createDirectory(at:log.deletingLastPathComponent(),withIntermediateDirectories:true);if !FileManager.default.fileExists(atPath:log.path) || ((try? log.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0)>2_000_000 {try Data().write(to:log,options:.atomic)};try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:log.path);logHandle=try FileHandle(forWritingTo:log);try logHandle?.seekToEnd();logURL=log} catch {setStatus("Cannot open private bridge log");return}
        let p=Process();p.executableURL=executable
        var arguments=(embedded ? ["-B",script.path] : ["run","--managed-python","--script",script.path])+["--port",String(port),"--parent",String(ProcessInfo.processInfo.processIdentifier)]
        if ProcessInfo.processInfo.arguments.contains("--kernel"){arguments.append("--kernel")}
        if ProcessInfo.processInfo.arguments.contains("--rctl"){arguments.append("--rctl")}
        p.arguments=arguments;var environment=ProcessInfo.processInfo.environment;environment["MIRROR_TOKEN"]=token
        environment["PYTHONUNBUFFERED"]="1";environment["PYTHONDONTWRITEBYTECODE"]="1";environment["PYTHONNOUSERSITE"]="1"
        environment.removeValue(forKey:"PYTHONHOME");environment.removeValue(forKey:"PYTHONPATH")
        if embedded {environment["PYTHONPATH"]=runtime.appendingPathComponent("site-packages").path;environment["PATH"]=runtime.appendingPathComponent("bin").path+":/usr/bin:/bin:/usr/sbin:/sbin"}
        p.environment=environment;p.standardOutput=logHandle;p.standardError=logHandle
        p.terminationHandler={[weak self] proc in DispatchQueue.main.async {
            guard let self=self,self.bridgeGeneration==g,!self.closing else{return};self.connected=false;self.pump?.reset();self.phone.stopInputLocally();self.clipboard?.setConnected(false);self.setControls(false);self.stream?.stop();self.api?.stop();self.bridge=nil;try? self.logHandle?.close();self.logHandle=nil;self.setStatus("USB bridge exited (\(proc.terminationStatus))");self.scheduleBridgeRestart()
        }}
        do {try p.run()}catch{setStatus("Cannot start USB bridge: \(error.localizedDescription)");try? logHandle?.close();logHandle=nil;return}
        bridge=p;setStatus("Starting USB bridge…")
        api=NativeAPI(port:port,token:token);pump=InputPump(api:api);clipboard=ClipboardSync(api:api,pump:pump)
        phone.pump=pump;phone.clipboard=clipboard
        pump.onError={[weak self] text in
            guard let self=self,self.bridgeGeneration==g else{return};self.phone.stopInputLocally();self.clipboard.setConnected(false);self.connected=false;self.setControls(false);self.setStatus(text)
        }
        pump.onTiming={[weak self] wait,ack,q in guard let self=self else{return};self.hidWait=wait;self.hidAck=ack;self.hidQ=q}
        clipboard.onStatus={[weak self] text in self?.setClipStatus(text)};clipboard.setEnabled(clipboardEnabled)
        stream=NativeStream(api:api,layer:phone.displayLayer)
        stream.onGeometry={[weak self] geom in guard let self=self,self.bridgeGeneration==g else{return};self.phone.geometry=geom}
        stream.onStatus={[weak self] text,ready in
            guard let self=self,self.bridgeGeneration==g,!self.closing else{return}
            self.setStatus(text,ready:ready)
            if self.connected != ready {
                self.connected=ready
                if ready {self.pump.ready=true;self.setControls(true);self.clipboard.setConnected(true);self.pump.enqueue(["op":"release-all"]);self.window.makeFirstResponder(self.phone)}
                else{self.pump.reset();self.phone.stopInputLocally();self.clipboard.setConnected(false);self.setControls(false)}
            }
        }
        stream.onStats={[weak self] s in guard let self=self,self.bridgeGeneration==g else{return};self.stats=s;self.renderStats()}
        stream.start()
    }
    private func renderStats() {
        guard let s=stats else{return}
        statsLabel.stringValue=String(format:"%d×%d · RX %.0f · %.1f Mb/s",s.width,s.height,s.rx,s.mbps)
        statsLabel.toolTip=String(format:"%d × %d coded pixels\nRX %.0f AU/s · Enqueue %.0f samples/s\nHEVC %.1f Mb/s · Video Q %d · Skipped %d\nHID wait %.0f ms · ACK %.0f ms · Q %d",s.width,s.height,s.rx,s.enqueued,s.mbps,s.wait,s.skipped,hidWait,hidAck,hidQ)
    }
    @objc private func reconnect(_ sender:Any?) {
        phone.stopInputLocally();pump?.reset();clipboard?.setConnected(false);connected=false;setControls(false);setStatus("Reconnecting…")
        restartCount=0;restartWork?.cancel();restartWork=nil
        if let p=bridge,p.isRunning {stream?.reconnect()}else{launchBridge()}
    }
    @objc private func hardware(_ sender:NSButton){if let id=sender.identifier?.rawValue{phone.button(id)};window.makeFirstResponder(phone)}
    @objc private func swipeMenu(_ sender:NSMenuItem){if let id=sender.representedObject as? String{window.makeFirstResponder(phone);phone.swipe(id)}}
    @objc private func rotateMenu(_ sender:NSMenuItem) {
        guard connected,let id=sender.representedObject as? String,let data=try? JSONSerialization.data(withJSONObject:["direction":id])else{return}
        phone.cancelInput();api.send("/rotate",method:"POST",body:data){[weak self] result in DispatchQueue.main.async {if case .failure = result{self?.setClipStatus("Rotation request failed")}}};window.makeFirstResponder(phone)
    }
    @objc private func toggleSync(_ sender:NSMenuItem){
        guard connected else{return};clipboardEnabled.toggle();sender.state=clipboardEnabled ? .on : .off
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
        if let image=NSImage(systemSymbolName:pinned ? "pin.fill":"pin",accessibilityDescription:title){
            pinButton.image=image.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize:15,weight:.medium)) ?? image
        }
        pinButton.contentTintColor=pinned ? .controlAccentColor : .labelColor
        pinButton.toolTip=title;pinButton.setAccessibilityLabel(title);window.makeFirstResponder(phone)
    }
    @objc private func showLog(_ sender:Any?){if let logURL=logURL{NSWorkspace.shared.open(logURL)}}
    func windowDidResignKey(_ notification:Notification){phone.cancelInput()}
    func windowWillClose(_ notification:Notification){NSApp.terminate(nil)}
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool {true}
    func applicationWillTerminate(_ notification:Notification) {
        closing=true;restartWork?.cancel();bridgeGeneration+=1;phone.stopInputLocally();clipboard?.setConnected(false);pump?.reset();stream?.stop();api?.stop()
        if let p=bridge,p.isRunning {p.interrupt()};try? logHandle?.close()
    }
}
@main struct Main {
    static func main(){let app=NSApplication.shared;let controller=MirrorController();app.delegate=controller;withExtendedLifetime(controller){app.run()}}
}
