import Foundation
#if !MIRROR_PORTABLE_TESTS
import AppKit
#endif

private struct ManagerDevice: Decodable {
    let id:String, name:String, model:String, ios:String
    let developerMode:Bool?, battery:Int?, total:Int64?, free:Int64?
}
// Foundation-only filtering: used by both the native table and portable tests.
struct ManagerApp: Decodable {
    let bundleID:String, name:String, version:String
    static func filtered(_ apps:[ManagerApp], query:String)->[ManagerApp] {
        let terms=query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else{return apps}
        return apps.filter { app in
            let fields=[app.name,app.bundleID,app.version]
            return terms.allSatisfy { term in
                fields.contains { $0.range(of:term,options:[.caseInsensitive,.diacriticInsensitive],locale:.current) != nil }
            }
        }
    }
}
private struct ManagerIPA: Decodable {
    let name:String, bundleID:String, version:String
    let size:Int64, profile:Bool, resources:Bool
}
private struct ManagerEvent: Decodable {
    let event:String
    let text:String?, percent:Double?, device:ManagerDevice?, apps:[ManagerApp]?, ipa:ManagerIPA?
}

#if !MIRROR_PORTABLE_TESTS
// Keep the manager as a native sheet. Styling is local; no changes to USB I/O.
@MainActor private class ManagerCard:NSView {
    var targeted=false {didSet{needsDisplay=true}}
    override func draw(_ dirtyRect:NSRect) {
        super.draw(dirtyRect)
        let rect=bounds.insetBy(dx:0.5,dy:0.5)
        guard rect.width>0,rect.height>0 else{return}
        let path=NSBezierPath(roundedRect:rect,xRadius:12,yRadius:12)
        (targeted ? NSColor.systemBlue.withAlphaComponent(0.07):NSColor.controlBackgroundColor).setFill();path.fill()
        (targeted ? NSColor.systemBlue:NSColor.separatorColor.withAlphaComponent(0.65)).setStroke()
        path.lineWidth=1;path.stroke()
    }
    override func viewDidChangeEffectiveAppearance(){super.viewDidChangeEffectiveAppearance();needsDisplay=true}
}

@MainActor private final class IPADropArea:ManagerCard {
    var accept:((URL)->Void)?
    var allowed=true {didSet{if !allowed{targeted=false}}}
    override init(frame:NSRect){super.init(frame:frame);registerForDraggedTypes([.fileURL])}
    required init?(coder:NSCoder){fatalError("init(coder:) not supported")}
    private func candidate(_ info:NSDraggingInfo)->URL? {
        guard allowed,let objects=info.draggingPasteboard.readObjects(forClasses:[NSURL.self],options:[.urlReadingFileURLsOnly:true]),
              objects.count==1,let url=objects.first as? URL,url.isFileURL,url.pathExtension.lowercased()=="ipa" else{return nil}
        return url
    }
    override func draggingEntered(_ sender:NSDraggingInfo)->NSDragOperation {targeted=candidate(sender) != nil;return targeted ? .copy:[]}
    override func draggingUpdated(_ sender:NSDraggingInfo)->NSDragOperation {targeted=candidate(sender) != nil;return targeted ? .copy:[]}
    override func draggingExited(_ sender:NSDraggingInfo?){targeted=false}
    override func performDragOperation(_ sender:NSDraggingInfo)->Bool {
        targeted=false;guard let url=candidate(sender) else{return false};accept?(url);return true
    }
}

@MainActor final class DeviceManager:NSObject,NSTableViewDataSource,NSTableViewDelegate,NSSearchFieldDelegate {
    private let panel=NSWindow(contentRect:NSRect(x:0,y:0,width:680,height:520),styleMask:[.titled],backing:.buffered,defer:false)
    private weak var parent:NSWindow?
    private let table=NSTableView()
    private let search=NSSearchField(frame:NSRect(x:260,y:394,width:400,height:27))
    private let countLabel=NSTextField(labelWithString:"0 apps")
    private let emptyList=NSTextField(labelWithString:"Connect an iPhone to see its apps.")
    private let deviceLabel=NSTextField(labelWithString:"No iPhone connected")
    private let detailLabel=NSTextField(labelWithString:"Connect one trusted iPhone via USB.")
    private let batteryLabel=NSTextField(labelWithString:"—")
    private let storageLabel=NSTextField(labelWithString:"—")
    private let modeLabel=NSTextField(labelWithString:"—")
    private let ipaLabel=NSTextField(labelWithString:"Drop an IPA here")
    private let ipaDetail=NSTextField(labelWithString:"Install an already signed IPA, or sign a copy using a free Xcode profile.")
    private let status=NSTextField(labelWithString:"Ready")
    private let progress=NSProgressIndicator()
    private let drop=IPADropArea(frame:NSRect(x:20,y:60,width:224,height:180))
    private let developer=NSButton(checkboxWithTitle:"Developer",target:nil,action:nil)
    private var chooseButton:NSButton!, signButton:NSButton!, installButton:NSButton!, removeButton:NSButton!, refreshButton:NSButton!, doneButton:NSButton!, errorButton:NSButton!
    private var lastFailure:(action:String,message:String)?
    private var apps=[ManagerApp](), visibleApps=[ManagerApp](), device:ManagerDevice?, ipa:ManagerIPA?, ipaURL:URL?
    private var busy=false, receivedResult=false, receivedDone=false, lastError:String?
    private var selectedApp:ManagerApp? {visibleApps.indices.contains(table.selectedRow) ? visibleApps[table.selectedRow]:nil}

    override init(){super.init();makePanel()}
    private func label(_ field:NSTextField,_ frame:NSRect,_ size:CGFloat,weight:NSFont.Weight = .regular,secondary:Bool=false){
        field.frame=frame;field.font = .systemFont(ofSize:size,weight:weight)
        field.textColor=secondary ? .secondaryLabelColor:.labelColor
        field.lineBreakMode = .byTruncatingTail;field.maximumNumberOfLines=1
    }
    private func caption(_ title:String,_ frame:NSRect,in parent:NSView)->NSTextField {
        let f=NSTextField(labelWithString:title);label(f,frame,11,weight:.medium,secondary:true);parent.addSubview(f);return f
    }
    private func symbol(_ name:String,_ frame:NSRect,size:CGFloat=18)->NSImageView {
        let v=NSImageView(frame:frame)
        v.image=NSImage(systemSymbolName:name,accessibilityDescription:nil)?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize:size,weight:.regular))
        v.contentTintColor = .secondaryLabelColor;v.imageScaling = .scaleProportionallyDown;return v
    }
    private func button(_ title:String,_ frame:NSRect,_ action:Selector,icon:String?=nil)->NSButton {
        let b=NSButton(title:title,target:self,action:action);b.frame=frame;b.bezelStyle = .rounded
        b.font = .systemFont(ofSize:12,weight:.medium)
        if let icon=icon,let image=NSImage(systemSymbolName:icon,accessibilityDescription:nil) {
            b.image=image.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize:12,weight:.medium)) ?? image;b.imagePosition = .imageLeading
        }
        return b
    }
    private func makePanel(){
        panel.title="iPhoneMirror — Apps & Device";panel.isReleasedWhenClosed=false
        let root=NSView(frame:NSRect(x:0,y:0,width:680,height:520));panel.contentView=root
        let title=NSTextField(labelWithString:"App Manager")
        label(title,NSRect(x:20,y:478,width:360,height:29),24,weight:.semibold)
        root.addSubview(title);_ = caption("Manage your iPhone over USB",NSRect(x:20,y:458,width:400,height:17),in:root)
        refreshButton=button("Refresh",NSRect(x:548,y:476,width:112,height:30),#selector(refreshAction(_:)),icon:"arrow.clockwise")

        let card=ManagerCard(frame:NSRect(x:20,y:252,width:224,height:196))
        root.addSubview(card)
        card.addSubview(symbol("iphone",NSRect(x:12,y:151,width:28,height:34),size:25))
        label(deviceLabel,NSRect(x:48,y:164,width:164,height:19),13,weight:.semibold)
        label(detailLabel,NSRect(x:48,y:145,width:164,height:16),10,secondary:true)
        card.addSubview(deviceLabel);card.addSubview(detailLabel)
        let divider=NSBox(frame:NSRect(x:12,y:132,width:200,height:1));divider.boxType = .separator;card.addSubview(divider)
        for (icon,title,field,y) in [("battery.100","Battery",batteryLabel,106.0),("internaldrive","Storage free",storageLabel,68.0),("hammer","Developer Mode",modeLabel,30.0)] {
            card.addSubview(symbol(icon,NSRect(x:13,y:y-8,width:23,height:24),size:16))
            _ = caption(title,NSRect(x:44,y:y,width:166,height:14),in:card)
            label(field,NSRect(x:44,y:y-19,width:166,height:18),13,weight:.medium);card.addSubview(field)
        }

        drop.addSubview(symbol("shippingbox",NSRect(x:12,y:142,width:25,height:25),size:20))
        let installTitle=NSTextField(labelWithString:"Install IPA")
        label(installTitle,NSRect(x:43,y:145,width:168,height:23),15,weight:.semibold);drop.addSubview(installTitle)
        label(ipaLabel,NSRect(x:12,y:112,width:200,height:20),13,weight:.medium)
        label(ipaDetail,NSRect(x:12,y:67,width:200,height:40),11,secondary:true)
        ipaDetail.maximumNumberOfLines=3;ipaDetail.lineBreakMode = .byWordWrapping
        developer.frame=NSRect(x:12,y:12,width:96,height:20);developer.state = .on
        developer.font = .systemFont(ofSize:11)
        developer.toolTip="Use Developer package only when appropriate for the existing signature. An embedded profile alone does not prove a valid signature or that Developer package is needed. This does not sign the IPA."
        chooseButton=button("Choose IPA…",NSRect(x:8,y:38,width:104,height:28),#selector(chooseIPA(_:)))
        signButton=button("Sign IPA…",NSRect(x:114,y:38,width:102,height:28),#selector(sign(_:)))
        signButton.toolTip="Sign a local copy using a matching Xcode development profile and Keychain identity"
        installButton=button("Install",NSRect(x:114,y:8,width:102,height:28),#selector(install(_:)),icon:"arrow.down.to.line")
        installButton.bezelColor = .systemBlue
        installButton.toolTip="Install the selected, already-signed IPA on the connected iPhone"
        drop.accept={[weak self] url in self?.inspect(url)}
        for v in [ipaLabel,ipaDetail,developer,chooseButton!,signButton!,installButton!] as [NSView] {drop.addSubview(v)}

        let listTitle=NSTextField(labelWithString:"Installed apps")
        label(listTitle,NSRect(x:260,y:425,width:260,height:23),17,weight:.semibold);root.addSubview(listTitle)
        label(countLabel,NSRect(x:516,y:427,width:144,height:19),11,weight:.medium,secondary:true);countLabel.alignment = .right
        search.placeholderString="Search apps, bundle IDs or versions";search.sendsSearchStringImmediately=true
        search.delegate=self;search.target=self;search.action=#selector(searchChanged(_:))
        search.setAccessibilityLabel("Search installed apps")
        let scroll=NSScrollView(frame:NSRect(x:260,y:60,width:400,height:326))
        scroll.hasVerticalScroller=true;scroll.autohidesScrollers=true;scroll.borderType = .noBorder
        scroll.drawsBackground=false
        table.headerView=nil;table.style = .inset;table.rowHeight=38;table.intercellSpacing=NSSize(width:6,height:2)
        table.backgroundColor = .clear;table.usesAlternatingRowBackgroundColors=false;table.allowsMultipleSelection=false
        table.allowsEmptySelection=true;table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        for (id,title,width) in [("app","Application",296.0),("version","Version",76.0)] {
            let c=NSTableColumn(identifier:NSUserInterfaceItemIdentifier(id));c.title=title;c.width=CGFloat(width);c.minWidth=CGFloat(width)/2;table.addTableColumn(c)
        }
        scroll.documentView=table
        label(emptyList,NSRect(x:272,y:202,width:376,height:26),12,secondary:true);emptyList.alignment = .center
        let footerDivider=NSBox(frame:NSRect(x:20,y:52,width:640,height:1));footerDivider.boxType = .separator;root.addSubview(footerDivider)
        label(status,NSRect(x:20,y:26,width:260,height:19),11,secondary:true)
        errorButton=button("Error Details…",NSRect(x:282,y:12,width:122,height:30),#selector(showError(_:)),icon:"exclamationmark.circle")
        errorButton.toolTip="Read or copy the original device error";errorButton.isHidden=true
        progress.frame=NSRect(x:20,y:12,width:380,height:9);progress.style = .bar;progress.minValue=0;progress.maxValue=100;progress.isIndeterminate=true;progress.isHidden=true
        removeButton=button("Remove…",NSRect(x:424,y:12,width:136,height:30),#selector(remove(_:)),icon:"trash")
        removeButton.toolTip="Uninstall the selected application after confirmation"
        doneButton=button("Done",NSRect(x:574,y:12,width:86,height:30),#selector(done(_:)))
        for v in [refreshButton!,drop,countLabel,search,scroll,emptyList,status,progress,errorButton!,removeButton!,doneButton!] as [NSView] {root.addSubview(v)}
        table.dataSource=self;table.delegate=self
        updateFilteredApps(preserveSelection:false)
    }
    func show(in window:NSWindow){
        guard !busy,window.attachedSheet==nil else{return}
        parent=window;window.beginSheet(panel,completionHandler:nil);refresh()
    }
    private func syncControls(){
        refreshButton.isEnabled = !busy;chooseButton.isEnabled = !busy;doneButton.isEnabled = !busy
        developer.isEnabled = !busy;drop.allowed = !busy;search.isEnabled = !busy
        errorButton.isHidden=lastFailure==nil;errorButton.isEnabled = !busy && lastFailure != nil
        installButton.isEnabled = !busy && device != nil && ipa != nil && ipaURL != nil
        signButton.isEnabled = !busy && device != nil && ipa != nil && ipaURL != nil
        removeButton.isEnabled = !busy && device != nil && selectedApp != nil
        removeButton.toolTip=selectedApp.map{"Remove \($0.name) (\($0.bundleID)) after confirmation"} ?? "Select an installed app first"
    }
    @objc private func searchChanged(_ sender:Any?){updateFilteredApps()}
    func controlTextDidChange(_ notification:Notification){
        guard let field=notification.object as? NSSearchField,field === search else{return}
        updateFilteredApps()
    }
    private func updateFilteredApps(preserveSelection:Bool=true){
        let previous=preserveSelection ? selectedApp?.bundleID:nil
        table.deselectAll(nil)
        visibleApps=ManagerApp.filtered(apps,query:search.stringValue)
        table.reloadData()
        if let previous=previous,let row=visibleApps.firstIndex(where:{$0.bundleID==previous}) {
            table.selectRowIndexes(IndexSet(integer:row),byExtendingSelection:false)
        }
        countLabel.stringValue=visibleApps.count==apps.count ? "\(apps.count) apps":"\(visibleApps.count) of \(apps.count) apps"
        emptyList.isHidden = !visibleApps.isEmpty
        emptyList.stringValue=device==nil ? "Connect an iPhone to see its apps.":(apps.isEmpty ? "No installed user apps":"No apps match your search")
        syncControls()
    }
    func numberOfRows(in tableView:NSTableView)->Int {visibleApps.count}
    func tableView(_ tableView:NSTableView,viewFor tableColumn:NSTableColumn?,row:Int)->NSView? {
        guard visibleApps.indices.contains(row),let column=tableColumn else{return nil}
        let app=visibleApps[row],width=max(1,column.width)
        let cell=NSTableCellView(frame:NSRect(x:0,y:0,width:width,height:table.rowHeight))
        if column.identifier.rawValue=="version" {
            let version=NSTextField(labelWithString:app.version)
            label(version,NSRect(x:3,y:10,width:max(0,width-8),height:18),11,secondary:true)
            version.alignment = .right;version.autoresizingMask = [.width];version.toolTip=app.version
            cell.addSubview(version);cell.textField=version;return cell
        }
        let icon=symbol("app",NSRect(x:6,y:8,width:23,height:23),size:19)
        let name=NSTextField(labelWithString:app.name),bundle=NSTextField(labelWithString:app.bundleID)
        label(name,NSRect(x:38,y:19,width:max(0,width-44),height:17),12,weight:.medium)
        label(bundle,NSRect(x:38,y:3,width:max(0,width-44),height:14),10,secondary:true)
        name.autoresizingMask = [.width];bundle.autoresizingMask = [.width]
        name.toolTip=app.name;bundle.toolTip=app.bundleID
        cell.addSubview(icon);cell.addSubview(name);cell.addSubview(bundle);cell.textField=name;cell.imageView=icon
        return cell
    }
    func tableViewSelectionDidChange(_ notification:Notification){syncControls()}
    @objc private func done(_ sender:Any?){guard !busy else{return};parent?.endSheet(panel);panel.orderOut(nil)}
    @objc private func refreshAction(_ sender:Any?){refresh()}
    private func refresh(note:String?=nil){
        guard !busy else{return}
        device=nil;apps=[];clearDeviceMetrics();updateFilteredApps(preserveSelection:false);deviceLabel.stringValue="Checking USB…";detailLabel.stringValue="Unlock and trust if prompted."
        run("snapshot",arguments:[]){[weak self] ok in
            guard let self=self else{return}
            if ok, self.device != nil {self.status.stringValue=note.map{$0+" · \(self.apps.count) user apps"} ?? "\(self.apps.count) user apps"}
            else{self.invalidateDevice();self.deviceLabel.stringValue="No ready USB device";self.detailLabel.stringValue="Connect one trusted iPhone.";self.detailLabel.toolTip="Connect exactly one unlocked, trusted iPhone."}
        }
    }
    @objc private func chooseIPA(_ sender:Any?){
        guard !busy else{return};let picker=NSOpenPanel();picker.allowedFileTypes=["ipa"];picker.canChooseFiles=true;picker.canChooseDirectories=false;picker.allowsMultipleSelection=false;picker.prompt="Choose IPA"
        if picker.runModal() == .OK,let url=picker.url{inspect(url)}
    }
    private func inspect(_ url:URL){
        guard !busy,url.isFileURL,url.pathExtension.lowercased()=="ipa" else{return}
        ipa=nil;ipaURL=nil;ipaLabel.stringValue=url.lastPathComponent;ipaLabel.toolTip=url.lastPathComponent;ipaDetail.stringValue="Reading IPA metadata…";ipaDetail.toolTip=nil
        run("inspect",arguments:["--path",url.path]){[weak self] ok in
            guard let self=self else{return}
            if ok,let metadata=self.ipa {
                self.ipaURL=url;self.developer.state=metadata.profile ? .on:.off
                self.status.stringValue="IPA selected · signature not verified"
                self.status.toolTip="iOS verifies the existing signature and provisioning during installation. Use Sign IPA to sign a copy with an Apple Development profile."
            }else{self.ipa=nil;self.ipaDetail.stringValue="Choose a valid IPA archive."}
        }
    }
    @objc private func sign(_ sender:Any?){
        guard !busy,let target=device,let package=ipa,let url=ipaURL else{return}
        let profilePicker=NSOpenPanel();profilePicker.allowedFileTypes=["mobileprovision"];profilePicker.canChooseFiles=true;profilePicker.canChooseDirectories=false;profilePicker.allowsMultipleSelection=false;profilePicker.prompt="Choose Profile"
        profilePicker.message="Free Personal Team supported. Choose the iOS development profile created by Xcode for this iPhone. Its matching Apple Development private key must be in Keychain."
        let home=FileManager.default.homeDirectoryForCurrentUser
        for relative in ["Library/Developer/Xcode/UserData/Provisioning Profiles","Library/MobileDevice/Provisioning Profiles"] {
            let directory=home.appendingPathComponent(relative,isDirectory:true)
            var isDirectory:ObjCBool=false
            if FileManager.default.fileExists(atPath:directory.path,isDirectory:&isDirectory),isDirectory.boolValue {
                profilePicker.directoryURL=directory;break
            }
        }
        guard profilePicker.runModal() == .OK,let profileURL=profilePicker.url else{return}
        let alert=NSAlert();alert.messageText="Sign a copy of \(package.name)?"
        alert.informativeText="Use the Apple Development identity matching the selected profile for \(target.name). Enter the exact bundle identifier authorized by the profile. A different identifier creates a separate app and may change access to app data. No Apple Account password is collected. Only unencrypted apps you are authorized to sign are supported."
        let accessory=NSView(frame:NSRect(x:0,y:0,width:320,height:66))
        let field=NSTextField(string:package.bundleID);field.frame=NSRect(x:0,y:36,width:320,height:24);field.setAccessibilityLabel("Bundle identifier authorized by profile")
        let reduced=NSButton(checkboxWithTitle:"Allow removing unsupported capabilities",target:nil,action:nil);reduced.frame=NSRect(x:0,y:6,width:320,height:22);reduced.state = .off
        reduced.toolTip="Unsupported capabilities and shared app data access may stop working. Only select if you accept those changes."
        accessory.addSubview(field);accessory.addSubview(reduced);alert.accessoryView=accessory
        alert.addButton(withTitle:"Continue");alert.addButton(withTitle:"Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else{return}
        let identifier=field.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !identifier.isEmpty else{recordFailure("sign","Enter the bundle identifier authorized by the profile.");return}
        let save=NSSavePanel();save.allowedFileTypes=["ipa"];save.nameFieldStringValue=url.deletingPathExtension().lastPathComponent+"-signed.ipa";save.prompt="Save Signed IPA";save.message="Choose a new file. The original IPA and any existing output are never overwritten."
        guard save.runModal() == .OK,let output=save.url else{return}
        var arguments=["--path",url.path,"--device",target.id,"--bundle",package.bundleID,"--new-bundle",identifier,"--profile",profileURL.path,"--output",output.path]
        let reducedApproved=reduced.state == .on
        if reducedApproved{arguments.append("--allow-reduced")}
        run("sign",arguments:arguments){[weak self] ok in
            guard let self=self else{return}
            if ok,let signed=self.ipa,signed.bundleID==identifier {
                self.ipaURL=output;self.developer.state = .on
                self.status.stringValue="Signed copy saved · ready to install"
                self.status.toolTip="The signed IPA was saved locally. iOS still verifies its signature and provisioning."+(reducedApproved ? " Unsupported capabilities may have been removed with your approval.":"")
            }else{
                self.ipa=package;self.ipaURL=url
                self.ipaLabel.stringValue="\(package.name) · \(package.version)"
                self.ipaDetail.stringValue="\(package.bundleID) · \(ByteCountFormatter.string(fromByteCount:package.size,countStyle:.file)) · \(package.profile ? "Profile present":"No embedded profile")"
            }
        }
    }
    @objc private func install(_ sender:Any?){
        guard !busy,let target=device,let package=ipa,let url=ipaURL else{return}
        let alert=NSAlert();alert.messageText="Install \(package.name)?"
        alert.informativeText="Install \(package.bundleID) on \(target.name) (\(target.model), iOS \(target.ios)). The original IPA will be uploaded and checked by SHA-256 before iOS receives the install request. It must already have a valid iOS signature and provisioning for this device. Existing app data may be affected if replacing an app."
        if !package.profile || !package.resources {
            alert.alertStyle = .warning
            if !package.profile { alert.informativeText += "\n\nNo embedded provisioning profile was found. Developer Mode does not supply a profile or sign the IPA." }
            if !package.resources { alert.informativeText += "\n\nCodeResources was not found. The existing signature may be missing or invalid." }
        }
        alert.addButton(withTitle:"Install");alert.addButton(withTitle:"Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else{return}
        var arguments=["--path",url.path,"--device",target.id,"--bundle",package.bundleID]
        if developer.state == .on {arguments.append("--developer")}
        run("install",arguments:arguments){[weak self] ok in
            guard let self=self else{return};if ok{self.refresh(note:"Installation complete")}else{self.invalidateDevice()}
        }
    }
    @objc private func remove(_ sender:Any?){
        guard !busy,let target=device,let app=selectedApp else{return}
        let alert=NSAlert();alert.alertStyle = .warning;alert.messageText="Remove \(app.name)?"
        alert.informativeText="This will uninstall \(app.bundleID) and may permanently delete its local data from \(target.name)."
        alert.addButton(withTitle:"Remove");alert.addButton(withTitle:"Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else{return}
        run("uninstall",arguments:["--device",target.id,"--bundle",app.bundleID]){[weak self] ok in
            guard let self=self else{return};if ok{self.refresh(note:"App removed")}else{self.invalidateDevice()}
        }
    }
    private func clearDeviceMetrics(){
        for field in [batteryLabel,storageLabel,modeLabel]{field.stringValue="—";field.toolTip=nil}
        deviceLabel.toolTip=nil;detailLabel.toolTip=nil
    }
    private func invalidateDevice(){device=nil;apps=[];clearDeviceMetrics();updateFilteredApps(preserveSelection:false);deviceLabel.stringValue="Refresh required";detailLabel.stringValue="Check iPhone and refresh.";detailLabel.toolTip="Check the iPhone before retrying a change."}
    private func apply(_ event:ManagerEvent){
        switch event.event {
        case "progress":
            if let text=event.text{status.stringValue=text}
            if let value=event.percent,value.isFinite,value>=0,value<=100 {progress.stopAnimation(nil);progress.isIndeterminate=false;progress.doubleValue=value}
        case "snapshot":
            guard let target=event.device,let list=event.apps else{return};device=target;apps=list;receivedResult=true
            deviceLabel.stringValue=target.name;deviceLabel.toolTip=target.name
            detailLabel.stringValue="\(target.model) · iOS \(target.ios)";detailLabel.toolTip=detailLabel.stringValue+" · USB"
            batteryLabel.stringValue=target.battery.map{"\($0)%"} ?? "Unavailable"
            if let free=target.free,let total=target.total {
                let freeText=ByteCountFormatter.string(fromByteCount:free,countStyle:.file),totalText=ByteCountFormatter.string(fromByteCount:total,countStyle:.file)
                storageLabel.stringValue=freeText+" / "+totalText;storageLabel.toolTip="\(freeText) free of \(totalText)"
            }else{storageLabel.stringValue="Unavailable";storageLabel.toolTip=nil}
            modeLabel.stringValue=target.developerMode.map{$0 ? "Enabled":"Disabled"} ?? "Unavailable"
            updateFilteredApps(preserveSelection:false)
        case "ipa":
            guard let package=event.ipa else{return};ipa=package;receivedResult=true
            ipaLabel.stringValue="\(package.name) · \(package.version)";ipaLabel.toolTip=ipaLabel.stringValue
            ipaDetail.stringValue="\(package.bundleID) · \(ByteCountFormatter.string(fromByteCount:package.size,countStyle:.file)) · \(package.profile ? "Profile present":"No embedded profile")"
            ipaDetail.toolTip=ipaDetail.stringValue+" · CodeResources \(package.resources ? "present":"not found"). Metadata is not signature verification."
        case "done":receivedDone=true
        case "error":lastError=event.text ?? "Device operation failed."
        default:break
        }
    }
    private func failureTitle(_ action:String)->String {
        switch action {
        case "sign":return "IPA signing failed"
        case "install":return "IPA installation failed"
        case "inspect":return "Could not read IPA"
        case "uninstall":return "Could not remove app"
        default:return "Could not refresh iPhone"
        }
    }
    private func recordFailure(_ action:String,_ message:String,present:Bool=true){
        let detail=message.isEmpty ? "No error details were returned. Refresh before retrying.":message
        lastFailure=(action,detail);status.stringValue=failureTitle(action);status.textColor = .systemRed;status.toolTip=detail
        syncControls()
        if present,action != "snapshot",panel.isVisible {showError(nil)}
    }
    @objc private func showError(_ sender:Any?){
        guard !busy,let failure=lastFailure else{return}
        let alert=NSAlert();alert.alertStyle = .warning;alert.messageText=failureTitle(failure.action)
        alert.informativeText=failure.message
        alert.addButton(withTitle:"Done");alert.addButton(withTitle:"Copy Error")
        if alert.runModal() == .alertSecondButtonReturn {
            let pb=NSPasteboard.general;pb.clearContents()
            if pb.setString(failureTitle(failure.action)+"\n"+failure.message,forType:.string){status.stringValue="Error copied to clipboard"}
        }
    }
    private func run(_ action:String,arguments:[String],completion:@escaping (Bool)->Void){
        guard !busy else{return}
        lastFailure=nil;status.textColor = .secondaryLabelColor;status.toolTip=nil;syncControls()
        guard let resources=Bundle.main.resourceURL,let script=Bundle.main.url(forResource:"device_tools",withExtension:"py") else{completion(false);recordFailure(action,"Missing device tools. Reinstall the app.");return}
        let runtime=resources.appendingPathComponent("runtime",isDirectory:true),python=runtime.appendingPathComponent("bin/python3.13")
        let embedded=FileManager.default.isExecutableFile(atPath:python.path)
        var executable=python
        var command=["-I","-B","-u",script.path]
        if !embedded {
            guard let url=Bundle.main.url(forResource:"uv-path",withExtension:"txt"),let raw=try? String(contentsOf:url,encoding:.utf8) else{completion(false);recordFailure(action,"Missing Python runtime. Reinstall the app.");return}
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
            var launchFailure:String?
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
            } catch {code = -1;launchFailure=error.localizedDescription}
            let exitCode=code,launchError=launchFailure
            DispatchQueue.main.async {[weak self] in
                guard let self=self else{return}
                let needsResult=action=="inspect" || action=="snapshot" || action=="sign"
                let ok=exitCode==0 && self.receivedDone && self.lastError==nil && (!needsResult || self.receivedResult)
                self.busy=false;self.progress.stopAnimation(nil);self.progress.isHidden=true
                if ok {
                    self.status.stringValue="Complete";self.status.textColor = .secondaryLabelColor
                    completion(true);if self.status.toolTip==nil {self.status.toolTip=self.status.stringValue};self.syncControls()
                } else {
                    let message=self.lastError ?? launchError.map{"Could not start the USB helper: \($0)"} ?? "USB helper exited with status \(exitCode) without a complete result. Check the connected iPhone and refresh before retrying."
                    completion(false);self.recordFailure(action,message)
                }
            }
        }
    }
    #if MIRROR_UI_TESTS
    func smokeChecks()->[(String,Bool)] {
        var checks=[("manager-no-device-no-install",!installButton.isEnabled),
         ("manager-no-device-no-sign",!signButton.isEnabled),
         ("manager-no-device-no-remove",!removeButton.isEnabled),
         ("manager-offline-choose",chooseButton.isEnabled),
         ("manager-offline-refresh",refreshButton.isEnabled),
         ("manager-offline-done",doneButton.isEnabled),
         ("manager-no-error-at-launch",errorButton.isHidden && !errorButton.isEnabled),
         ("manager-empty-list",table.numberOfRows==0 && !emptyList.isHidden),
         ("manager-two-column-list",table.tableColumns.count==2 && table.headerView==nil),
         ("manager-search-present",search.window === panel),
         ("manager-drag-ipa",drop.registeredDraggedTypes.contains(.fileURL)),
         ("manager-device-window",panel.contentView != nil),
         ("manager-no-credentials",ipaDetail.stringValue.contains("already signed"))]
        guard let root=panel.contentView else{return checks+[("manager-layout",false)]}
        root.layoutSubtreeIfNeeded()
        for appearance in [NSAppearance.Name.aqua,.darkAqua] {
            root.appearance=NSAppearance(named:appearance);root.layoutSubtreeIfNeeded()
            let views:[NSView]=[search,countLabel,drop,refreshButton!,chooseButton!,signButton!,installButton!,developer,removeButton!,doneButton!,status,progress,errorButton!]
            checks.append(("manager-\(appearance.rawValue)-controls-fit",views.allSatisfy{root.bounds.contains($0.convert($0.bounds,to:root))}))
            checks.append(("manager-\(appearance.rawValue)-separate-columns",drop.frame.maxX < search.frame.minX))
        }
        device=ManagerDevice(id:"fixture",name:"Test iPhone",model:"iPhone13,4",ios:"27.2.1",developerMode:true,battery:100,total:256000000000,free:198000000000)
        apps=[ManagerApp(bundleID:"test.a",name:"Authenticator",version:"1"),ManagerApp(bundleID:"test.b",name:"Authenticator",version:"2"),ManagerApp(bundleID:"test.c",name:"Bách Hóa",version:"3")]
        updateFilteredApps(preserveSelection:false)
        table.selectRowIndexes(IndexSet(integer:1),byExtendingSelection:false)
        search.stringValue="test.b";updateFilteredApps()
        checks.append(("manager-filter-keeps-selected-bundle",visibleApps.count==1 && table.selectedRow==0 && selectedApp?.bundleID=="test.b" && removeButton.isEnabled))
        search.stringValue="bach";updateFilteredApps()
        checks.append(("manager-filter-clears-hidden-selection",visibleApps.count==1 && selectedApp==nil && !removeButton.isEnabled))
        search.stringValue="not-found";updateFilteredApps()
        checks.append(("manager-filter-empty-state",table.numberOfRows==0 && !emptyList.isHidden && !removeButton.isEnabled))
        search.stringValue="";updateFilteredApps()
        checks.append(("manager-filter-restores-all",table.numberOfRows==3 && emptyList.isHidden))
        busy=true;syncControls()
        checks.append(("manager-busy-mutation-lock",!removeButton.isEnabled && !installButton.isEnabled && !signButton.isEnabled && !search.isEnabled && !drop.allowed))
        busy=false;invalidateDevice()
        let detail="ApplicationVerificationFailed: No valid provisioning profile."
        recordFailure("install",detail,present:false)
        checks.append(("manager-error-details-visible",!errorButton.isHidden && errorButton.isEnabled && status.toolTip==detail && lastFailure?.message==detail))
        checks.append(("manager-error-does-not-enable-install",!installButton.isEnabled && !removeButton.isEnabled))
        return checks
    }
    #endif
}
#endif
