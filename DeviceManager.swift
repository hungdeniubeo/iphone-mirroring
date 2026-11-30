import AppKit
import Foundation
import QuartzCore

private struct ManagerDevice: Decodable {
    let id:String, name:String, model:String, ios:String
    let developerMode:Bool?, battery:Int?, total:Int64?, free:Int64?
}
private struct ManagerApp: Decodable {
    let bundleID:String, name:String, version:String
}
private struct ManagerIPA: Decodable {
    let name:String, bundleID:String, version:String
    let size:Int64, profile:Bool, resources:Bool
}
private struct ManagerEvent: Decodable {
    let event:String
    let text:String?, percent:Double?, device:ManagerDevice?, apps:[ManagerApp]?, ipa:ManagerIPA?
}

// The manager is a sheet of the mirroring window, not a second application.
// All device I/O runs in a bounded, separate helper; only the UI runs on main.
@MainActor private final class IPADropArea:NSView {
    var accept:((URL)->Void)?
    var allowed = true
    private var targeted=false
    override init(frame:NSRect) {
        super.init(frame:frame)
        wantsLayer=true;layer?.cornerRadius=18;layer?.cornerCurve = .continuous;layer?.masksToBounds=true;layer?.borderWidth=1
        layer?.borderColor=NSColor.separatorColor.cgColor
        layer?.backgroundColor=NSColor.controlBackgroundColor.cgColor
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder:NSCoder){fatalError("init(coder:) not supported")}
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateSurface()
    }
    private func updateSurface() {
        layer?.borderColor=(targeted ? NSColor.controlAccentColor:NSColor.separatorColor).cgColor
        layer?.backgroundColor=(targeted ? NSColor.controlAccentColor.withAlphaComponent(0.08):NSColor.controlBackgroundColor).cgColor
    }
    private func candidate(_ info:NSDraggingInfo)->URL? {
        guard allowed,let objects=info.draggingPasteboard.readObjects(forClasses:[NSURL.self],options:[.urlReadingFileURLsOnly:true]),
              objects.count==1,let url=objects.first as? URL,url.isFileURL,url.pathExtension.lowercased()=="ipa" else{return nil}
        return url
    }
    override func draggingEntered(_ sender:NSDraggingInfo)->NSDragOperation {
        targeted=candidate(sender) != nil;updateSurface();return targeted ? .copy:[]
    }
    override func draggingExited(_ sender:NSDraggingInfo?) {targeted=false;updateSurface()}
    override func performDragOperation(_ sender:NSDraggingInfo)->Bool {
        targeted=false;updateSurface()
        guard let url=candidate(sender) else{return false};accept?(url);return true
    }
}

// Clip the scrolling list as a card, with appearance-aware border color.
@MainActor private final class ManagerListView:NSScrollView {
    override init(frame:NSRect) {
        super.init(frame:frame)
        borderType = .noBorder;wantsLayer=true
        layer?.cornerRadius=14;layer?.cornerCurve = .continuous;layer?.masksToBounds=true;layer?.borderWidth=1
        layer?.borderColor=NSColor.separatorColor.cgColor
    }
    required init?(coder:NSCoder){fatalError("init(coder:) not supported")}
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance();layer?.borderColor=NSColor.separatorColor.cgColor
    }
}

@MainActor final class DeviceManager:NSObject,NSTableViewDataSource,NSTableViewDelegate {
    private let panel=NSWindow(contentRect:NSRect(x:0,y:0,width:600,height:486),styleMask:[.titled],backing:.buffered,defer:false)
    private weak var parent:NSWindow?
    private let table=NSTableView()
    private let scroll=ManagerListView(frame:NSRect(x:20,y:86,width:560,height:174))
    private let titleLabel=NSTextField(labelWithString:"App Manager")
    private let deviceLabel=NSTextField(labelWithString:"Connect one unlocked iPhone over USB.")
    private let detailLabel=NSTextField(labelWithString:"Device details appear after Refresh.")
    private let ipaLabel=NSTextField(labelWithString:"Drop an IPA here, or choose a file.")
    private let ipaDetail=NSTextField(labelWithString:"Install an IPA already signed for this iPhone.")
    private let status=NSTextField(labelWithString:"Ready")
    private let progress=NSProgressIndicator()
    private let drop=IPADropArea(frame:NSRect(x:20,y:298,width:560,height:86))
    private let developer=NSButton(checkboxWithTitle:"Developer package",target:nil,action:nil)
    private var chooseButton:NSButton!, installButton:NSButton!, removeButton:NSButton!, refreshButton:NSButton!, doneButton:NSButton!
    private var apps=[ManagerApp](), device:ManagerDevice?, ipa:ManagerIPA?, ipaURL:URL?
    private var busy=false, receivedResult=false, receivedDone=false, lastError:String?

    override init(){super.init();makePanel()}
    private func label(_ field:NSTextField,_ frame:NSRect,_ size:CGFloat,weight:NSFont.Weight = .regular,secondary:Bool=false){
        field.frame=frame;field.font = .systemFont(ofSize:size,weight:weight)
        field.textColor=secondary ? .secondaryLabelColor:.labelColor
        field.lineBreakMode = .byTruncatingTail;field.maximumNumberOfLines=1
    }
    private func button(_ title:String,_ frame:NSRect,_ action:Selector)->NSButton {
        let b=NSButton(title:title,target:self,action:action);b.frame=frame;b.bezelStyle = .rounded;return b
    }
    private func makePanel(){
        panel.title="iPhoneMirror — Apps & Device";panel.isReleasedWhenClosed=false
        let root=NSView(frame:NSRect(x:0,y:0,width:600,height:486));panel.contentView=root
        let deviceCard=MirrorSurface(frame:NSRect(x:12,y:388,width:576,height:55))
        deviceCard.radius=14;deviceCard.fill = .controlBackgroundColor
        root.addSubview(deviceCard)
        label(titleLabel,NSRect(x:20,y:445,width:320,height:27),21,weight:.semibold)
        label(deviceLabel,NSRect(x:20,y:415,width:465,height:21),13,weight:.medium)
        label(detailLabel,NSRect(x:20,y:392,width:560,height:17),11,secondary:true)
        refreshButton=button("Refresh",NSRect(x:486,y:413,width:94,height:28),#selector(refreshAction(_:)))
        label(ipaLabel,NSRect(x:12,y:51,width:416,height:20),13,weight:.medium)
        label(ipaDetail,NSRect(x:12,y:30,width:416,height:16),10,secondary:true)
        developer.frame=NSRect(x:12,y:6,width:195,height:20);developer.state = .on
        developer.toolTip="Use the developer installation type for an IPA with a development/ad-hoc profile. This does not sign it."
        chooseButton=button("Choose IPA…",NSRect(x:430,y:45,width:120,height:30),#selector(chooseIPA(_:)))
        installButton=button("Install",NSRect(x:430,y:7,width:120,height:30),#selector(install(_:)))
        installButton.contentTintColor = .controlAccentColor
        drop.accept={[weak self] url in self?.inspect(url)}
        for v in [ipaLabel,ipaDetail,developer,chooseButton!,installButton!] as [NSView] {drop.addSubview(v)}
        let listTitle=NSTextField(labelWithString:"Installed user apps")
        label(listTitle,NSRect(x:20,y:266,width:360,height:21),13,weight:.semibold)
        scroll.hasVerticalScroller=true
        table.rowHeight=25;table.usesAlternatingRowBackgroundColors=true;table.allowsMultipleSelection=false
        table.style = .inset
        for (id,title,width) in [("name","Application",200.0),("bundle","Bundle identifier",245.0),("version","Version",92.0)] {
            let c=NSTableColumn(identifier:NSUserInterfaceItemIdentifier(id));c.title=title;c.width=CGFloat(width);c.minWidth=50;table.addTableColumn(c)
        }
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        scroll.documentView=table
        label(status,NSRect(x:20,y:60,width:560,height:18),11,secondary:true)
        progress.frame=NSRect(x:20,y:42,width:560,height:12);progress.style = .bar;progress.minValue=0;progress.maxValue=100;progress.isIndeterminate=true;progress.isHidden=true
        removeButton=button("Remove Selected…",NSRect(x:20,y:8,width:158,height:29),#selector(remove(_:)))
        doneButton=button("Done",NSRect(x:488,y:8,width:92,height:29),#selector(done(_:)))
        for v in [titleLabel,deviceLabel,detailLabel,refreshButton!,drop,listTitle,scroll,status,progress,removeButton!,doneButton!] as [NSView] {root.addSubview(v)}
        table.dataSource=self;table.delegate=self
        syncControls()
    }
    func show(in window:NSWindow){
        guard !busy,window.attachedSheet==nil else{return}
        parent=window;window.beginSheet(panel,completionHandler:nil);refresh()
    }
    private func syncControls(){
        refreshButton.isEnabled = !busy;chooseButton.isEnabled = !busy;doneButton.isEnabled = !busy
        developer.isEnabled = !busy;drop.allowed = !busy
        installButton.isEnabled = !busy && device != nil && ipa != nil && ipaURL != nil
        removeButton.isEnabled = !busy && device != nil && apps.indices.contains(table.selectedRow)
    }
    func numberOfRows(in tableView:NSTableView)->Int {apps.count}
    func tableView(_ tableView:NSTableView,viewFor tableColumn:NSTableColumn?,row:Int)->NSView? {
        guard apps.indices.contains(row) else{return nil}
        let app=apps[row],value:String
        switch tableColumn?.identifier.rawValue {case "bundle":value=app.bundleID;case "version":value=app.version;default:value=app.name}
        let field=NSTextField(labelWithString:value);field.font = .systemFont(ofSize:11);field.lineBreakMode = .byTruncatingTail;field.toolTip=value;return field
    }
    func tableViewSelectionDidChange(_ notification:Notification){syncControls()}
    @objc private func done(_ sender:Any?){guard !busy else{return};parent?.endSheet(panel);panel.orderOut(nil)}
    @objc private func refreshAction(_ sender:Any?){refresh()}
    private func refresh(note:String?=nil){
        guard !busy else{return}
        device=nil;apps=[];table.reloadData();deviceLabel.stringValue="Checking USB device…";detailLabel.stringValue="Unlock and trust the iPhone if prompted."
        run("snapshot",arguments:[]){[weak self] ok in
            guard let self=self else{return}
            if ok, self.device != nil {self.status.stringValue=note.map{$0+" · \(self.apps.count) user apps"} ?? "\(self.apps.count) user apps"}
            else{self.invalidateDevice();self.deviceLabel.stringValue="No ready USB device";self.detailLabel.stringValue="Connect exactly one unlocked, trusted iPhone."}
        }
    }
    @objc private func chooseIPA(_ sender:Any?){
        guard !busy else{return};let picker=NSOpenPanel();picker.allowedFileTypes=["ipa"];picker.canChooseFiles=true;picker.canChooseDirectories=false;picker.allowsMultipleSelection=false;picker.prompt="Choose IPA"
        if picker.runModal() == .OK,let url=picker.url{inspect(url)}
    }
    private func inspect(_ url:URL){
        guard !busy,url.isFileURL,url.pathExtension.lowercased()=="ipa" else{return}
        ipa=nil;ipaURL=nil;ipaLabel.stringValue=url.lastPathComponent;ipaDetail.stringValue="Reading IPA metadata…"
        run("inspect",arguments:["--path",url.path]){[weak self] ok in
            guard let self=self else{return}
            if ok,let metadata=self.ipa {
                self.ipaURL=url;self.developer.state=metadata.profile ? .on:.off
                self.status.stringValue="IPA selected · iOS will verify its signature during installation."
            }else{self.ipa=nil;self.ipaDetail.stringValue="Choose a valid IPA archive."}
        }
    }
    @objc private func install(_ sender:Any?){
        guard !busy,let target=device,let package=ipa,let url=ipaURL else{return}
        let alert=NSAlert();alert.messageText="Install \(package.name)?"
        alert.informativeText="Install \(package.bundleID) on \(target.name) (\(target.model), iOS \(target.ios)). The IPA must already have a valid iOS signature and provisioning for this device. Existing app data may be affected if replacing an app."
        alert.addButton(withTitle:"Install");alert.addButton(withTitle:"Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else{return}
        var arguments=["--path",url.path,"--device",target.id,"--bundle",package.bundleID]
        if developer.state == .on {arguments.append("--developer")}
        run("install",arguments:arguments){[weak self] ok in
            guard let self=self else{return};if ok{self.refresh(note:"Installation complete")}else{self.invalidateDevice()}
        }
    }
    @objc private func remove(_ sender:Any?){
        guard !busy,let target=device,apps.indices.contains(table.selectedRow) else{return};let app=apps[table.selectedRow]
        let alert=NSAlert();alert.alertStyle = .warning;alert.messageText="Remove \(app.name)?"
        alert.informativeText="This will uninstall \(app.bundleID) and may permanently delete its local data from \(target.name)."
        alert.addButton(withTitle:"Remove");alert.addButton(withTitle:"Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else{return}
        run("uninstall",arguments:["--device",target.id,"--bundle",app.bundleID]){[weak self] ok in
            guard let self=self else{return};if ok{self.refresh(note:"App removed")}else{self.invalidateDevice()}
        }
    }
    private func invalidateDevice(){device=nil;apps=[];table.reloadData();deviceLabel.stringValue="Refresh required";detailLabel.stringValue="Check the iPhone before retrying a change."}
    private func apply(_ event:ManagerEvent){
        switch event.event {
        case "progress":
            if let text=event.text{status.stringValue=text}
            if let value=event.percent,value.isFinite,value>=0,value<=100 {progress.stopAnimation(nil);progress.isIndeterminate=false;progress.doubleValue=value}
        case "snapshot":
            guard let target=event.device,let list=event.apps else{return};device=target;apps=list;receivedResult=true;table.reloadData()
            deviceLabel.stringValue="\(target.name) · \(target.model) · iOS \(target.ios)"
            var parts=["USB"]
            if let dev=target.developerMode {parts.append(dev ? "Developer Mode on":"Developer Mode off")}
            if let battery=target.battery {parts.append("Battery \(battery)%")}
            if let free=target.free,let total=target.total {parts.append("\(ByteCountFormatter.string(fromByteCount:free,countStyle:.file)) free of \(ByteCountFormatter.string(fromByteCount:total,countStyle:.file))")}
            detailLabel.stringValue=parts.joined(separator:" · ")
        case "ipa":
            guard let package=event.ipa else{return};ipa=package;receivedResult=true
            ipaLabel.stringValue="\(package.name) · \(package.version)"
            ipaDetail.stringValue="\(package.bundleID) · \(ByteCountFormatter.string(fromByteCount:package.size,countStyle:.file)) · \(package.profile ? "Profile present":"No embedded profile")"
            ipaDetail.toolTip="CodeResources \(package.resources ? "present":"not found"). Metadata is not signature verification."
        case "done":receivedDone=true
        case "error":lastError=event.text ?? "Device operation failed."
        default:break
        }
    }
    private func run(_ action:String,arguments:[String],completion:@escaping (Bool)->Void){
        guard !busy,let resources=Bundle.main.resourceURL,let script=Bundle.main.url(forResource:"device_tools",withExtension:"py") else{status.stringValue="Missing device tools. Reinstall the app.";completion(false);syncControls();return}
        let runtime=resources.appendingPathComponent("runtime",isDirectory:true),python=runtime.appendingPathComponent("bin/python3.13")
        let embedded=FileManager.default.isExecutableFile(atPath:python.path)
        var executable=python
        var command=["-I","-B","-u",script.path]
        if !embedded {
            guard let url=Bundle.main.url(forResource:"uv-path",withExtension:"txt"),let raw=try? String(contentsOf:url,encoding:.utf8) else{status.stringValue="Missing Python runtime.";completion(false);syncControls();return}
            executable=URL(fileURLWithPath:raw.trimmingCharacters(in:.whitespacesAndNewlines));command=["run","--managed-python","--script",script.path]
        }
        command += [action,"--parent",String(ProcessInfo.processInfo.processIdentifier)]+arguments
        var environment=ProcessInfo.processInfo.environment
        for key in Array(environment.keys) where key.hasPrefix("PYMOBILEDEVICE3_") || key=="PYTHONHOME" || key=="PYTHONPATH" || key=="MIRROR_TOKEN" {environment.removeValue(forKey:key)}
        if embedded {environment["PATH"]=runtime.appendingPathComponent("bin").path+":/usr/bin:/bin:/usr/sbin:/sbin"}
        let home=FileManager.default.homeDirectoryForCurrentUser
        busy=true;receivedResult=false;receivedDone=false;lastError=nil;syncControls()
        status.stringValue="Working…";progress.isHidden=false;progress.isIndeterminate=true;progress.startAnimation(nil)
        let program=executable,argv=command,env=environment
        DispatchQueue.global(qos:.utility).async {[weak self] in
            let p=Process(),pipe=Pipe();p.executableURL=program;p.arguments=argv;p.environment=env;p.currentDirectoryURL=home;p.standardOutput=pipe;p.standardError=FileHandle.nullDevice
            var code:Int32 = -1
            do {
                try p.run()
                let handle=pipe.fileHandleForReading;var buffer=Data()
                while true {
                    let chunk=handle.availableData;if chunk.isEmpty{break};buffer.append(chunk)
                    while let newline=buffer.firstIndex(of:10) {
                        let line=Data(buffer[..<newline]);buffer.removeSubrange(...newline)
                        if let prefix=line.range(of:Data("MIRROR_EVENT ".utf8)),let event=try? JSONDecoder().decode(ManagerEvent.self,from:Data(line[prefix.upperBound...])) {
                            DispatchQueue.main.async {[weak self] in self?.apply(event)}
                        }
                    }
                    if buffer.count>4*1024*1024 {buffer.removeAll()}
                }
                p.waitUntilExit();code=p.terminationStatus
            } catch {code = -1}
            let exitCode=code
            DispatchQueue.main.async {[weak self] in
                guard let self=self else{return}
                let needsResult=action=="inspect" || action=="snapshot"
                let ok=exitCode==0 && self.receivedDone && self.lastError==nil && (!needsResult || self.receivedResult)
                self.busy=false;self.progress.stopAnimation(nil);self.progress.isHidden=true
                self.status.stringValue=ok ? "Complete" : self.lastError ?? "Operation failed. Refresh and check the iPhone before retrying."
                self.status.toolTip=self.status.stringValue
                completion(ok);self.syncControls()
            }
        }
    }
    #if MIRROR_UI_TESTS
    func smokeChecks()->[(String,Bool)] {
        [("manager-no-device-no-install",!installButton.isEnabled),
         ("manager-no-device-no-remove",!removeButton.isEnabled),
         ("manager-offline-choose",chooseButton.isEnabled),
         ("manager-offline-refresh",refreshButton.isEnabled),
         ("manager-offline-done",doneButton.isEnabled),
         ("manager-empty-list",table.numberOfRows==0),
         ("manager-three-columns",table.tableColumns.count==3),
         ("manager-drag-ipa",drop.registeredDraggedTypes.contains(.fileURL)),
         ("manager-device-window",panel.contentView != nil),
         ("manager-no-credentials",ipaDetail.stringValue.contains("already signed")),
         ("manager-rounded-drop",drop.layer?.cornerRadius == 18 && drop.layer?.masksToBounds == true),
         ("manager-rounded-list",scroll.layer?.cornerRadius == 14 && scroll.layer?.masksToBounds == true)]
    }
    #endif
}
