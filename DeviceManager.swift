import Foundation
#if !MIRROR_PORTABLE_TESTS
import AppKit
import Darwin
import CryptoKit
#endif

private struct ManagerDevice: Decodable {
    let id:String, name:String, model:String, ios:String
    let developerMode:Bool?, battery:Int?, total:Int64?, free:Int64?
    var charging:Bool?
}
// Foundation-only filtering: used by both the native table and portable tests.
struct ManagerApp: Decodable {
    let bundleID:String, name:String, version:String
    var profileExpiry:Double?
    var librarySaved:Bool?
    var renewable:Bool?
    var iconPNG:String?
    var profileRenewable:Bool?
    var renewalMethod:String?
    var renewalReason:String?
    // Only the helper's validated device-scoped library record can establish
    // provenance. Display names and the generated ID prefix are not matches.
    var updateOriginal:String?
    var updateBuild:String?
    var updateReady:Bool?
    var updatePending:Bool?
    var canLinkIPA:Bool?
    var externalLinked:Bool?
    var linkedRenewal:Bool?
    func expiryLabel(now:Date = Date())->String {
        guard let seconds=profileExpiry,seconds.isFinite,abs(seconds)<253402300800 else{return "Unknown"}
        let remaining=seconds-now.timeIntervalSince1970
        if remaining<=0{return "Expired"}
        if remaining<86400{return "<1 day"}
        let days=Int(remaining/86400)
        return days==1 ? "1 day":"\(days) days"
    }
    var knownExpiry:Double? {
        guard let expiry=profileExpiry,expiry.isFinite,abs(expiry)<253402300800 else{return nil}
        return expiry
    }
    // A device profile can be renewed even when no local IPA was saved.
    var canRenew:Bool {renewable==true && knownExpiry != nil && (profileRenewable==true || librarySaved==true)}
    var canRecoverRenewal:Bool {knownExpiry==nil && librarySaved==true && renewalMethod=="recover" && updatePending != true}
    // A handoff requires an unlocked phone and an explicit choice every time.
    // Keep it out of the Mac's Renew All, Auto Renew and ready count.
    var canRefreshOnPhone:Bool {
        renewalMethod=="iphone" && !canRenew && updatePending != true &&
            (knownExpiry ?? 0)>Date().timeIntervalSince1970
    }
    var canLinkExisting:Bool {canLinkIPA==true && knownExpiry != nil && librarySaved != true && updatePending != true}
    var canRenewLinked:Bool {canLinkExisting && externalLinked==true && linkedRenewal==true && !canRenew && !canRefreshOnPhone}
    var needsLink:Bool {canLinkExisting && !canRenew && !canRefreshOnPhone && !canRenewLinked}
    var canManualRenew:Bool {canRenew || canRecoverRenewal || canRefreshOnPhone || canRenewLinked}
    var canActOnRenew:Bool {canManualRenew || needsLink}
    var manualButtonTitle:String {canRefreshOnPhone ? "Refresh…":(needsLink ? "Link IPA…":(canRenewLinked ? "Renew…":"Renew"))}
    var renewalLabel:String {
        if updatePending==true && profileRenewable != true {return "Update needs verification"}
        if canRefreshOnPhone {return "Refresh on iPhone · SideStore"}
        if profileRenewable==true && canRenew {return "Profile renewal · no IPA needed"}
        if canRenew {return "Cached IPA renewal"}
        if canRecoverRenewal {return "Expiry unknown · manual Renew"}
        if canRenewLinked {return "Linked IPA · manual Renew"}
        if needsLink {return externalLinked==true ? "Link current IPA version":"Link Existing IPA"}
        if librarySaved==true {return "Original IPA saved · check profile"}
        return knownExpiry==nil ? "No matching development profile":"Renewal unavailable"
    }
    var renewalHint:String {renewalReason ?? (canRenew ? "Renew with matching saved IPA":"No compatible profile or cached IPA. Check Xcode signing.")}

    var showsRenew:Bool {knownExpiry != nil || librarySaved==true}
    static func arranged(_ apps:[ManagerApp],query:String,filter:Int,sortByExpiry:Bool,now:Date=Date())->[ManagerApp] {
        let time=now.timeIntervalSince1970
        let result=filtered(apps,query:query).filter { app in
            switch filter {
            case 1:return app.knownExpiry != nil
            case 2:return app.knownExpiry.map{$0<=time+3*86400 && $0>time} ?? false
            case 3:return app.knownExpiry.map{$0<=time} ?? false
            case 4:return app.librarySaved==true
            default:return true
            }
        }
        guard sortByExpiry else{return result}
        return result.enumerated().sorted { a,b in
            let left=a.element.knownExpiry ?? Double.infinity,right=b.element.knownExpiry ?? Double.infinity
            return left==right ? a.offset<b.offset:left<right
        }.map{$0.element}
    }
    static func managedUpdateMatches(_ apps:[ManagerApp],original:String)->[ManagerApp] {
        apps.filter{$0.updateOriginal==original}.sorted{
            if $0.name != $1.name {return $0.name.localizedStandardCompare($1.name) == .orderedAscending}
            return $0.bundleID<$1.bundleID
        }
    }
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
// The dashboard shows totals for the whole connected device, not the filtered
// table. Keep the original definitions: signed = known profile, due = expired
// or expiring within 24h, ready = eligible for renewal.
struct ManagerMetricSummary {
    enum Tone:Equatable {case green,orange,blue,neutral}
    struct Metric:Equatable {
        let value:String, status:String
        let tone:Tone, valueTone:Tone?
    }
    static func make(apps:[ManagerApp],connected:Bool,now:Date=Date())->[Metric] {
        guard connected else {
            return Array(repeating:Metric(value:"—",status:"Offline",tone:.neutral,valueTone:.neutral),count:3)
        }
        let time=now.timeIntervalSince1970
        let expiries=apps.compactMap(\.knownExpiry)
        let expired=expiries.filter{$0<=time}.count
        let due=expiries.filter{$0<=time+86400}.count
        let ready=apps.filter(\.canRenew).count
        let signedStatus=expiries.isEmpty ? "No apps":(expired==0 ? "Active":(expired==expiries.count ? "Expired":"Needs renew"))
        return [
            Metric(value:String(expiries.count),status:signedStatus,tone:expiries.isEmpty ? .neutral:(expired==0 ? .green:.orange),valueTone:nil),
            Metric(value:String(due),status:due==0 ? "All clear":(expired>0 ? "Overdue":"Due soon"),tone:due==0 ? .neutral:.orange,valueTone:due==0 ? .neutral:.orange),
            Metric(value:String(ready),status:ready==0 ? "Not ready":"Ready",tone:ready==0 ? .neutral:.blue,valueTone:ready==0 ? .neutral:.green)
        ]
    }
}

// Fit the three reference-style cards into the existing 644-point list area.
struct ManagerMetricLayout {
    static let baseHeight:CGFloat=650, maximumHeight:CGFloat=750
    static func preferredHeight(availableHeight:CGFloat)->CGFloat {
        min(maximumHeight,max(baseHeight,floor(availableHeight-56)))
    }
    static let cardWidth:CGFloat=208,cardHeight:CGFloat=112,gap:CGFloat=10
    static let firstX:CGFloat=278,rowY:CGFloat=446
    static let searchFrame=CGRect(x:278,y:378,width:644,height:28)
    static let filterFrame=CGRect(x:473,y:413,width:124,height:26)
    static let listTitleFrame=CGRect(x:278,y:412,width:180,height:23)
    static let listCountFrame=CGRect(x:778,y:416,width:144,height:19)
    static let tableFrame=CGRect(x:278,y:160,width:644,height:210)
    static let emptyFrame=CGRect(x:290,y:252,width:620,height:26)
    static func cardFrame(_ index:Int)->CGRect {
        CGRect(x:firstX+CGFloat(index)*(cardWidth+gap),y:rowY,width:cardWidth,height:cardHeight)
    }
    static func contentFrames(in bounds:CGRect)->(icon:CGRect,badge:CGRect,title:CGRect,value:CGRect) {
        let left=bounds.minX+16,right=bounds.maxX-16,top=bounds.maxY
        return (CGRect(x:left,y:top-44,width:32,height:32),
                CGRect(x:right-96,y:top-38,width:96,height:20),
                CGRect(x:left,y:top-67,width:max(0,right-left),height:17),
                CGRect(x:left,y:top-104,width:max(0,right-left),height:36))
    }
}

// Bind row actions to the device and exact app identity, never the table's
// selected row or a mutable row index. Re-resolve after filtering/refresh.
struct ManagerRenewalTarget:Equatable {
    let deviceID:String,bundleID:String,version:String
    func resolveInstalled(in apps:[ManagerApp],deviceID current:String?,busy:Bool)->ManagerApp? {
        guard !busy,current==deviceID else{return nil}
        return apps.first{$0.bundleID==bundleID && $0.version==version}
    }
    func resolve(in apps:[ManagerApp],deviceID current:String?,busy:Bool)->ManagerApp? {
        guard let app=resolveInstalled(in:apps,deviceID:current,busy:busy),app.canActOnRenew else{return nil}
        return app
    }
}
struct AutoRenewPolicy {
    static let allowedHours=[24,48,72]
    static let hoursKey="iPhoneMirror.autoRenew.hours.v1"
    static func validatedHours(_ hours:Int)->Int {allowedHours.contains(hours) ? hours:24}
    static var configuredHours:Int {validatedHours(UserDefaults.standard.integer(forKey:hoursKey))}
    static func due(_ app:ManagerApp,now:Date=Date(),hours:Int=24)->Bool {
        guard allowedHours.contains(hours),app.canRenew,let expiry=app.knownExpiry else{return false}
        return expiry<=now.timeIntervalSince1970+Double(hours)*3600
    }
    static func key(device:String,bundle:String)->String {device+":"+bundle}
}

// Dates are emitted by the USB helper only after its existing readback checks.
// Unknown previous expiry stays unknown; never infer a new expiry from the UI.
struct RenewalReadback:Equatable {
    let previousExpiry:Double?, renewedExpiry:Double
    init?(previousExpiry:Double?,renewedExpiry:Double?) {
        func valid(_ value:Double)->Bool {value.isFinite && value>0 && value<253402300800}
        guard let expiry=renewedExpiry,valid(expiry),
              previousExpiry.map({valid($0) && expiry>$0}) ?? true else{return nil}
        self.previousExpiry=previousExpiry;self.renewedExpiry=expiry
    }
}

enum RenewalOutcome:String,Codable,Equatable {
    case verified="Verified", unchanged="Expiry unchanged", failed="Stopped", unverified="Needs verification"
}

struct RenewalHistoryEntry:Codable,Equatable {
    let id:UUID?
    let date:Date, name:String, version:String, automatic:Bool
    let previousExpiry:Double?, newExpiry:Double?
    let outcome:RenewalOutcome, detail:String
    var appKey:String? = nil
    var nextStep:String? = nil
}

struct RenewalHistoryStore {
    static let key="iPhoneMirror.renewalHistory.v1", limit=200
    enum Filter:Int,CaseIterable {
        case all, needsReview, verified
        var title:String {
            switch self {case .all:return "All Results";case .needsReview:return "Needs Review";case .verified:return "Verified"}
        }
    }
    static func visible(_ entries:[RenewalHistoryEntry],query:String,filter:Filter)->[RenewalHistoryEntry] {
        let search=query.trimmingCharacters(in:.whitespacesAndNewlines)
        return entries.reversed().filter { item in
            let matches=search.isEmpty || item.name.localizedCaseInsensitiveContains(search) || item.version.localizedCaseInsensitiveContains(search)
            return matches && (filter == .all || (filter == .verified ? item.outcome == .verified : item.outcome != .verified))
        }
    }
    static func selectedIndex(_ id:UUID?,in entries:[RenewalHistoryEntry])->Int? {
        guard let id=id else{return nil}
        return entries.firstIndex{$0.id==id}
    }
    static func dateText(_ seconds:Double?)->String {
        guard let value=seconds,value.isFinite,value>0,value<253402300800 else{return "Unknown"}
        return Date(timeIntervalSince1970:value).formatted(date:.abbreviated,time:.shortened)
    }
    static func detailText(_ item:RenewalHistoryEntry)->String {
        let mode=item.automatic ? "Automatic":"Manual"
        let expiry=item.outcome == .verified ? dateText(item.newExpiry) : "Not verified"
        return "\(item.name) · v\(item.version)\n\(mode) · \(item.outcome.rawValue) · \(item.date.formatted(date:.abbreviated,time:.shortened))\nPrevious expiry: \(dateText(item.previousExpiry))\nNew verified expiry: \(expiry)\n\(item.detail)"
    }
    static func failureDetail(_ code:String?)->String {
        switch code {
        case "apple_account_required","xcode_account_required":return "Sign in to the original Team in Apple Accounts, then renew manually."
        case "xcode_coredevice_unavailable","xcode_destination_unavailable","xcode_setup_required","xcode_sdk_unavailable":
            return "Check Xcode and the connected iPhone in Signing Doctor before retrying."
        case "profile_not_extended":return "Apple did not issue a newer profile; retry manually when appropriate."
        case "profile_folder_repair_required":return "Review the Xcode profile folder before renewing manually."
        case "install_readback_unverified","missing_readback":return "Refresh App Manager and inspect the app before retrying."
        case "phone_refresh_unverified":return "Check SideStore on iPhone, then use Reload List to check the profile expiry."
        case "app_id_limit_reached":return "Apple reported an app identifier limit."
        case "bundle_id_unavailable":return "Apple refused the application identifier."
        default:return "Renewal stopped. Refresh and inspect the iPhone before retrying."
        }
    }
    static func latestByApp(_ entries:[RenewalHistoryEntry])->[String:RenewalHistoryEntry] {
        var latest=[String:RenewalHistoryEntry]()
        for entry in entries {if let key=entry.appKey {latest[key]=entry}}
        return latest
    }
    static func shortNextStep(_ code:String?)->String {
        switch code {
        case "apple_account_required","xcode_account_required":return "Sign in to Apple Accounts"
        case "xcode_coredevice_unavailable","xcode_destination_unavailable","xcode_setup_required","xcode_sdk_unavailable":return "Open Signing Doctor"
        case "profile_not_extended":return "Expiry unchanged"
        case "profile_folder_repair_required":return "Review profiles"
        case "install_readback_unverified","missing_readback":return "Refresh to verify"
        case "phone_refresh_unverified":return "Check SideStore"
        case "app_id_limit_reached":return "App ID limit reached"
        case "bundle_id_unavailable":return "Check app identifier"
        default:return "Refresh and check iPhone"
        }
    }
    static func rowStatus(enrolled:Bool,result:RenewalHistoryEntry?)->String {
        let mode=enrolled ? "Auto Renew On":"Auto Renew Off"
        guard let result=result else {return mode+" · No linked result"}
        let last=result.outcome == .verified ? "Last: verified":"Last: "+(result.nextStep ?? "Needs review")
        return mode+" · "+last
    }
    static func entries(apps:[ManagerApp],readbacks:[String:RenewalReadback],automatic:Bool,completed:Bool,code:String?,date:Date=Date(),appKeys:[String:String]=[:])->[RenewalHistoryEntry] {
        func tidy(_ value:String)->String {String(value.split(whereSeparator: { $0.isNewline }).joined(separator:" ").prefix(160))}
        var result=[RenewalHistoryEntry]()
        for (index,app) in apps.enumerated() {
            let evidence=readbacks[app.bundleID]
            let laterVerified=apps.dropFirst(index+1).contains{readbacks[$0.bundleID] != nil}
            let outcome:RenewalOutcome
            let detail:String
            if evidence != nil {
                outcome = .verified;detail="New profile verified on iPhone. Launch the app to confirm."
            }else if completed || laterVerified {
                outcome = .unverified;detail=failureDetail("missing_readback")
            }else {
                let unverified=code=="install_readback_unverified" || code=="phone_refresh_unverified"
                outcome = code=="profile_not_extended" ? .unchanged:(unverified ? .unverified:.failed)
                detail=failureDetail(code)
            }
            result.append(.init(id:UUID(),date:date,name:tidy(app.name),version:tidy(app.version),automatic:automatic,
                                previousExpiry:evidence != nil ? evidence?.previousExpiry:app.knownExpiry,
                                newExpiry:evidence?.renewedExpiry,outcome:outcome,detail:detail,appKey:appKeys[app.bundleID],
                                nextStep:evidence != nil ? nil:shortNextStep(completed || laterVerified ? "missing_readback":code)))
            // The helper stops at the first unsuccessful target. Later apps
            // were not attempted and must not appear as failed or renewed.
            if evidence==nil && !completed && !laterVerified {break}
        }
        return result
    }
    static func load(_ defaults:UserDefaults = .standard)->[RenewalHistoryEntry] {
        guard let data=defaults.data(forKey:key),data.count<=1024*1024,
              let records=try? JSONDecoder().decode([RenewalHistoryEntry].self,from:data) else{return []}
        return Array(records.suffix(limit))
    }
    static func append(_ entries:[RenewalHistoryEntry],defaults:UserDefaults = .standard) {
        let records=Array((load(defaults)+entries).suffix(limit))
        if let data=try? JSONEncoder().encode(records){defaults.set(data,forKey:key)}
    }
    static func clear(_ defaults:UserDefaults = .standard){defaults.removeObject(forKey:key)}
}
// A success notice describes only a completed, readback-verified renewal.
// Keep its text Foundation-only so the portable tests cover the gate and copy.
struct RenewalNotice:Equatable {
    let title:String, body:String
    let recordID:UUID?
    static func success(appNames:[String],automatic:Bool,completed:Bool,recordID:UUID?=nil)->RenewalNotice? {
        guard completed,!appNames.isEmpty else{return nil}
        let title=automatic ? "Auto Renew successful":"IPA renewal successful"
        let body=appNames.count==1 ? "\(appNames[0]) was renewed. Open it on iPhone to confirm.":"\(appNames.count) apps were renewed. Open them on iPhone to confirm."
        return .init(title:title,body:body,recordID:appNames.count==1 ? recordID:nil)
    }
    static func failure(appNames:[String],automatic:Bool,code:String?,recordID:UUID?=nil)->RenewalNotice? {
        guard automatic,!appNames.isEmpty else{return nil}
        let subject=appNames.count==1 ? String(appNames[0].prefix(160)):"\(appNames.count) apps"
        let title=code=="profile_not_extended" ? "Auto Renew · expiry unchanged":"Auto Renew needs attention"
        return .init(title:title,body:subject+" · "+RenewalHistoryStore.failureDetail(code),recordID:appNames.count==1 ? recordID:nil)
    }
}
// Local filename changes never modify the archive or a managed renewal record.
struct IPARename {
    enum Failure:LocalizedError {
        case invalidName,invalidSource,managedArchive,destinationExists
        var errorDescription:String? {
            switch self {
            case .invalidName:return "Enter a valid IPA filename without slashes, control characters or a leading dot."
            case .invalidSource:return "Choose an existing regular IPA file, not a symbolic link."
            case .managedArchive:return "This is a managed renewal archive. Rename a separate copy outside IPA Library."
            case .destinationExists:return "A file with that name already exists. Choose another name."
            }
        }
    }
    static func filename(_ text:String)->String? {
        var name=text.trimmingCharacters(in:.whitespacesAndNewlines)
        if name.lowercased().hasSuffix(".ipa"){name=String(name.dropLast(4)).trimmingCharacters(in:.whitespacesAndNewlines)}
        guard !name.isEmpty,!name.hasPrefix("."),name.rangeOfCharacter(from:CharacterSet(charactersIn:"/\\:").union(.controlCharacters))==nil,
              (name+".ipa").decomposedStringWithCanonicalMapping.utf8.count<=255 else{return nil}
        return name+".ipa"
    }
    static func isProtected(_ url:URL,library:URL)->Bool {
        func inside(_ path:String,_ root:String)->Bool {path==root || path.hasPrefix(root+"/")}
        return inside(url.standardizedFileURL.path,library.standardizedFileURL.path) ||
               inside(url.resolvingSymlinksInPath().standardizedFileURL.path,library.resolvingSymlinksInPath().standardizedFileURL.path)
    }
    static func move(_ source:URL,to text:String,library:URL)throws->URL {
        guard let name=filename(text) else{throw Failure.invalidName}
        guard source.isFileURL,source.pathExtension.lowercased()=="ipa" else{throw Failure.invalidSource}
        guard !isProtected(source,library:library) else{throw Failure.managedArchive}
        let values=try source.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
        guard values.isRegularFile==true,values.isSymbolicLink != true else{throw Failure.invalidSource}
        if source.lastPathComponent==name{return source}
        let target=source.deletingLastPathComponent().appendingPathComponent(name,isDirectory:false)
        guard !isProtected(target,library:library) else{throw Failure.managedArchive}
        let fm=FileManager.default
        guard !fm.fileExists(atPath:target.path) else{throw Failure.destinationExists}
        try fm.moveItem(at:source,to:target)
        return target
    }
}
struct InstallerEdits {
    let name:String,bundle:String,version:String,build:String
    var error:String? {
        if name.count>80 || name.utf8.count>240 || name.rangeOfCharacter(from:.controlCharacters) != nil {return "Use a display name of up to 80 characters without control characters."}
        if !bundle.isEmpty && (bundle.utf8.count>255 || bundle.range(of:#"\A[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+\z"#,options:.regularExpression)==nil) {return "Use a reverse-DNS Bundle ID, such as com.example.app."}
        for value in [version,build] where !value.isEmpty {
            if value.range(of:#"\A[0-9]{1,9}(?:\.[0-9]{1,9}){0,2}\z"#,options:.regularExpression)==nil{return "Version and build must contain one to three numeric components."}
        }
        return nil
    }
    var signingArguments:[String] {
        var args=[String]()
        if !name.isEmpty{args.append("--display-name="+name)}
        if !version.isEmpty{args.append("--version-override="+version)}
        if !build.isEmpty{args.append("--build-override="+build)}
        return args
    }
}

struct IPAExtension:Decodable,Equatable {
    let bundleID:String,name:String,point:String
}

struct IPAExtensionSelection {
    // nil means keep all for a new install, or preserve a managed app's saved
    // policy for update. An explicit empty set resets a managed policy.
    var removed:Set<String>? = nil
    func keptCount(_ rows:[IPAExtension])->Int {
        rows.filter{removed?.contains($0.bundleID) != true}.count
    }
    var arguments:[String] {
        guard let removed=removed else{return []}
        // Bundle IDs are validated ASCII identifiers by the IPA inspector.
        // Encode the explicit selection as one argument, including [].
        guard let data=try? JSONEncoder().encode(removed.sorted()),let json=String(data:data,encoding:.utf8) else{return ["--extension-selection=invalid"]}
        return ["--extension-selection="+json]
    }
    var summary:String {
        guard let removed=removed else{return "Keep all extensions for a new signing; managed updates use saved extension settings."}
        if removed.isEmpty{return "Keep all selectable app extensions."}
        return "Remove \(removed.count) selected app extension(s) from the signed copy. Related app features may stop working. The original IPA stays unchanged."
    }
}

// Keep the comparison and exact target payload independent of AppKit.
struct ManagedIPAUpdate {
    struct Target:Codable,Equatable {
        let bundle:String,version:String,build:String
    }
    static func versionKey(_ value:String)->[Int]? {
        guard value.range(of:#"\A[0-9]{1,9}(?:\.[0-9]{1,9}){0,2}\z"#,options:.regularExpression) != nil else{return nil}
        let parts=value.split(separator:".").compactMap{Int($0)}
        return parts+Array(repeating:0,count:3-parts.count)
    }
    static func newer(version:String,build:String,than oldVersion:String,oldBuild:String)->Bool {
        guard let v=versionKey(version),let b=versionKey(build),let ov=versionKey(oldVersion),let ob=versionKey(oldBuild) else{return false}
        return v==ov ? ob.lexicographicallyPrecedes(b):ov.lexicographicallyPrecedes(v)
    }
    static func target(_ app:ManagerApp,original:String,version:String,build:String)->Target? {
        guard app.updateOriginal==original,app.updateReady==true,app.updatePending != true,let oldBuild=app.updateBuild,
              newer(version:version,build:build,than:app.version,oldBuild:oldBuild) else{return nil}
        return Target(bundle:app.bundleID,version:app.version,build:oldBuild)
    }
    static func reason(_ app:ManagerApp,version:String,build:String)->String {
        if app.updatePending==true {return "Previous update needs verification"}
        if app.updateReady != true {return "Saved installation or profile cannot be verified"}
        guard let oldBuild=app.updateBuild,versionKey(oldBuild) != nil,versionKey(app.version) != nil,versionKey(version) != nil,versionKey(build) != nil else{return "Version/build cannot be verified"}
        return newer(version:version,build:build,than:app.version,oldBuild:oldBuild) ? "Ready to update":"Already current or newer · not selected"
    }
}

private struct ManagerIPA: Decodable {
    let name:String, bundleID:String, version:String
    let size:Int64, profile:Bool, resources:Bool
    var buildVersion:String? = nil
    var extensions:[IPAExtension]? = nil
}

struct ManagerTeam: Decodable,Equatable {
    let id:String, name:String, identity:String
    var displayName:String {
        let raw=name.components(separatedBy:": ").dropFirst().joined(separator:": ")
        return raw.isEmpty ? name : raw
    }
    var caption:String {displayName+" · "+id+" · "+String(identity.suffix(8))}
}

// The selected certificate is distinct from a successful signing-access test.
// A disappeared key must never cause an unattended switch to another Team.
struct SigningChoice {
    let defaults:UserDefaults
    init(defaults:UserDefaults){self.defaults=defaults}
    private let teamKey="iPhoneMirror.quickSigningTeam.v1"
    private let selectedKey="Unimirror.selectedIdentity.v1"
    private let testedKey="iPhoneMirror.signingTestIdentity.v1"
    private let displayKey="Unimirror.signingDisplayName.v1"
    private let accountsKey="Unimirror.accountTeams.v1"
    var team:String? {defaults.string(forKey:teamKey)}
    var identity:String? {defaults.string(forKey:selectedKey) ?? defaults.string(forKey:testedKey)}
    var linked:[String] {defaults.stringArray(forKey:accountsKey) ?? []}
    func selected(_ rows:[ManagerTeam])->ManagerTeam? {
        rows.first{$0.id==team && $0.identity==identity}
    }
    func automatic(_ rows:[ManagerTeam])->ManagerTeam? {
        if team==nil && identity==nil && rows.count==1 {return rows.first}
        return selected(rows)
    }
    func needsTest(_ row:ManagerTeam)->Bool {
        row.id != team || row.identity != defaults.string(forKey:testedKey)
    }
    func select(_ row:ManagerTeam,connected:Bool=false,tested:Bool=false){
        if needsTest(row){invalidateTest()}
        defaults.set(row.id,forKey:teamKey)
        defaults.set(row.identity,forKey:selectedKey)
        defaults.set(row.displayName,forKey:displayKey)
        if connected {defaults.set(Array(Set(linked+[row.id])).sorted(),forKey:accountsKey)}
        if tested {defaults.set(row.identity,forKey:testedKey)}
    }
    func invalidateTest(){defaults.removeObject(forKey:testedKey)}
    func forget(_ id:String){
        defaults.set(linked.filter{$0 != id},forKey:accountsKey)
        if team==id {for key in [teamKey,selectedKey,testedKey,displayKey]{defaults.removeObject(forKey:key)}}
    }
    func label(_ rows:[ManagerTeam])->String {
        guard let id=team else{return "Sign in or select a local signing key"}
        let name=selected(rows)?.displayName ?? defaults.string(forKey:displayKey) ?? "Apple Development"
        return name+" · "+id
    }
}
// Non-secret login preferences. The actual session and provider binding live
// in Keychain, and the password/OTP never enter UserDefaults.
struct AccountSignInPreferences {
    let defaults:UserDefaults
    init(defaults:UserDefaults){self.defaults=defaults}
    private let remoteKey="Unimirror.authAllowRemote.v1"
    private let emailKey="Unimirror.rememberedAccountEmail.v1"
    var allowRemote:Bool {defaults.bool(forKey:remoteKey)}
    var rememberedEmail:String {defaults.string(forKey:emailKey) ?? ""}
    func setRemote(_ allowed:Bool){defaults.set(allowed,forKey:remoteKey)}
    func rememberEmail(_ email:String?){
        if let email=email,!email.isEmpty {defaults.set(email,forKey:emailKey)}
        else {defaults.removeObject(forKey:emailKey)}
    }
    static func requestMode(_ mode:String,allowRemote:Bool)->String {
        if ["local","remote-iloader","remote-sidestore"].contains(mode){return mode}
        return allowRemote ? "auto-remote":"auto-local"
    }
}
private struct ManagerProcess:Decodable {let pid:Int,name:String,cpu:Double?,memory:Int64?}
private struct ManagerPerformance:Decodable {let deviceID:String,processes:[ManagerProcess]}
private struct ManagerRemoteFile:Decodable {let name:String,directory:Bool,size:Int64}
// Plain-language troubleshooting is independent of AppKit, so the same
// guidance can be checked by portable tests and used in the status/dialog.
struct ManagerFailureHelp {
    let title:String, guidance:String
    var editBundle=false
    static func resolve(action:String,message:String,code:String?)->ManagerFailureHelp? {
        if code=="apple_account_required" {return .init(title:"Sign in to Apple Accounts",guidance:"Use the original Apple Team. After signing in, review the app and try again.")}
        if code=="account_operation_failed" {return .init(title:"Apple Account needs attention",guidance:"No automatic retry or certificate revocation was requested.")}
        if code=="phone_refresh_unverified" {
            return .init(title:"Check LiveContainer on iPhone",guidance:"Open SideStore → My Apps and check for a VPN or signing error. In App Manager, use Reload List to check the expiry before trying again.")
        }
        let m=message.lowercased()
        func has(_ terms:String...)->Bool {terms.contains{m.contains($0)}}
        let fresh=action=="quick-install", renewal=action=="renew" || action=="renew-all"
        let retry=renewal ? "Refresh App Manager and click Renew.":(action=="rename-app" ? "Refresh App Manager and retry Rename.":"Refresh the iPhone if needed, then retry.")
        if code=="install_readback_unverified" {
            return .init(title:"Installation result needs verification",guidance:"The iOS write may have completed. Reconnect, refresh and try opening the app on iPhone. Do not uninstall or repeat the install until you know its current state.")
        }
        if code=="xcode_coredevice_unavailable" || has("dvtcoredevicecore","no locator class for device extension","dvtpluginerrordomain") {
            return .init(title:"Xcode CoreDevice unavailable",guidance:"Open Xcode and finish installing components. In Xcode → Settings → Components, install iOS support; then Window → Devices and Simulators, unlock and trust the iPhone. If CoreDevice still fails, repair or reinstall a compatible Xcode. Use Signing Doctor to check again.")
        }
        if code=="xcode_destination_unavailable" || has("unable to find a device matching","platform doesn’t match") {
            return .init(title:"Xcode cannot use this iPhone",guidance:"USB mirroring and Xcode device preparation are separate. Open Xcode → Window → Devices and Simulators, unlock the selected iPhone and wait until it is ready. Never select My Mac as the signing destination.")
        }
        if code=="xcode_setup_required" || code=="xcode_sdk_unavailable" {
            return .init(title:"Xcode setup incomplete",guidance:"Open Xcode, complete first-launch setup and install iOS support in Settings → Components. Confirm a compatible Xcode is selected under Locations. Signing Doctor checks without requesting profiles or installing apps.")
        }
        if code=="xcode_account_required" {
            return .init(title:"Sign in to Xcode",guidance:"Apple needs a valid Xcode login. Open Xcode → Settings → Accounts and sign in with the original Apple Account and Team. "+retry)
        }
        if code=="profile_not_extended" {
            return .init(title:"Profile expiry unchanged",guidance:"Apple has not issued a newer compatible profile. The current expiry is unchanged. Try Renew closer to expiration.")
        }
        if code=="app_id_limit_reached" {
            return .init(title:"Apple App ID limit reached",guidance:"Apple rejected the registration because the account has reached its App ID limit. Avoid creating more IDs. For a new signing, open App Extensions… and uncheck unneeded extensions before retrying. This reduces profile requests but does not reset Apple’s quota. If a required ID is unavailable, wait until Apple allows new registrations. For updates keep the exact authorized ID; do not delete installed apps to free an App ID.")
        }
        if code=="bundle_id_unavailable" || (has("failed registering bundle identifier","cannot be registered to your development team") && has("not available","unavailable","unique string","already in use")) {
            if fresh {
                return .init(title:"Bundle ID unavailable",guidance:"Apple will not register this ID for the selected Team. For a NEW app, enter a unique custom Bundle ID or use Automatic only if you intend to use its generated ID. For an UPDATE, keep the exact installed Bundle ID and check the original Apple Team. Do not delete the old app. "+retry,editBundle:true)
            }
            return .init(title:"Bundle ID unavailable",guidance:"Apple rejected this app's identifier for the selected Team. Keep its installed Bundle ID and check the original signing account and Team. Do not change the ID or delete the app. "+retry)
        }
        if has("reverse-dns bundle id","invalid application bundle identifier","invalid bundle identifier","custom bundle id or an automatically generated separate copy") {
            return .init(title:"Invalid Bundle ID",guidance:"Use letters, digits, hyphens and dots, for example com.example.myapp. For a custom ID, turn off Install as separate copy. Leave the field empty only if you intend to use Automatic.",editBundle:fresh)
        }
        if has("profile does not authorize these existing capabilities") {
            return .init(title:"Unsupported app capabilities",guidance:"The selected development profile does not authorize all of the app's requested features. Choose a matching profile, or explicitly enable Allow reduced capabilities when signing if you accept that login, notifications or other features/data access may break. Do not remove capabilities silently.")
        }
        if has("different or ambiguous signing identity","different signing certificate","signing identity differs","application identifier differs","signing fingerprint cannot be matched","signing identity changed","certificate changed","original signing certificate is not authorized") {
            return .init(title:"Signing identity mismatch",guidance:"The installed app and the selected signing information do not match or cannot be verified. Use the original Apple Team, compatible certificate and exact installed Bundle ID. Do not uninstall the app to bypass this check.")
        }
        if has("private key","valid keychain identity","no matching apple development identity","signing access test failed","errsecinternalcomponent") {
            return .init(title:"Signing key unavailable",guidance:"Open Apple Accounts. Check the selected Team and the Apple Development certificate with its private key in Keychain. Unlock Keychain if needed. Do not revoke certificates just to retry.")
        }
        if has("maximum number of apps","maximum number of installed apps","maximum number of free developer apps","maximum number of applications","0xe8008029") {
            return .init(title:"Device app limit reached",guidance:"iOS reports an installed-app limit for development signing. Renew or update the intended existing app rather than creating another copy. Review the signing account's limits before removing any app; removing an app may delete its data.")
        }
        if has("provisioning profile expired","profile has expired","profile is expired") {
            return .init(title:"Provisioning profile expired",guidance:"The development profile is no longer valid. Refresh the existing app with Renew, or sign the IPA with a current compatible profile. Keep the original Bundle ID when updating.")
        }
        if has("does not authorize the connected iphone","register it in xcode","device is not registered","doesn't include the currently selected device","does not include the currently selected device") {
            return .init(title:"iPhone not authorized by profile",guidance:"Connect and unlock the iPhone, select the correct Team in Xcode and register this device or choose a profile that includes it. "+retry)
        }
        if has("no profiles for","no profiles found","no valid provisioning profile","did not issue a usable profile","did not produce a device provisioning profile","no matching development profile","selected profile does not authorize that bundle id") {
            return .init(title:"Development profile unavailable",guidance:"No usable Apple development profile was found for this app, Team and iPhone. Check the exact Bundle ID, Apple Account, device registration and signing key in Xcode. The log below may identify a more specific rejection.")
        }
        if has("enable developer mode","developermodeisnotenabled","developer mode is not enabled") {
            return .init(title:"Developer Mode required",guidance:"On iPhone, open Settings → Privacy & Security → Developer Mode. Enable it and follow iOS instructions, then reconnect and refresh.")
        }
        if has("usb connection was interrupted","usb operation timed out","connect and trust exactly one usb iphone","nottrustederror","notpairederror","accept trust this computer","connectionterminatederror","devicenotfounderror") {
            return .init(title:"iPhone connection problem",guidance:"Unlock the iPhone, connect one device with a working USB cable and accept Trust This Computer if prompted. Refresh App Manager before retrying.")
        }
        if has("free storage on the iphone","nospace","not enough space","notenoughspace") {
            return .init(title:"Not enough iPhone storage",guidance:"Check Settings → General → iPhone Storage and free sufficient space for the app and installation files. Then refresh and retry.")
        }
        if has("installation restrictions","installprohibited","device-management policy") {
            return .init(title:"Installation restricted",guidance:"Check iPhone installation restrictions or device management. Contact the device administrator if the restriction is managed.")
        }
        if has("unsupported architecture","minimumosversion","minimum os","check that the app supports") {
            return .init(title:"IPA not compatible",guidance:"Check the app's minimum iOS version and supported device architecture. Choose a compatible IPA.")
        }
        if has("encrypted executable","could not read a valid ipa","ipa contains an unsafe","ipa must contain one main") {
            return .init(title:"IPA cannot be signed",guidance:"Choose a valid, authorized, unencrypted IPA that supports this signing workflow. Do not alter or delete the original archive.")
        }
        return nil
    }
}

struct SmartSignOption:Decodable {
    enum Kind:String,Decodable {case profile,cached,update,linked,link,phone,new,blocked}
    let kind:Kind
    let label:String,detail:String
    let bundleID:String?,version:String?,build:String?,team:String?
    var actionable:Bool {kind != .blocked}
    func matches(_ app:ManagerApp)->Bool {bundleID==app.bundleID && version==app.version}
}
struct SmartSignReport:Decodable {
    let deviceID:String,bundleID:String,version:String,build:String,summary:String
    let options:[SmartSignOption]
    func matches(device:String,source:String,version:String,build:String?)->Bool {
        deviceID==device && bundleID==source && self.version==version && self.build==build
    }
}
struct SmartRenewalSearch:Decodable {
    let backups:[String],ipas:[String],partial:Bool,lookedForBackups:Bool
    static func canReveal(_ path:String,home:URL)->Bool {
        let file=URL(fileURLWithPath:path)
        guard path.hasPrefix("/"),["p12","ipa"].contains(file.pathExtension.lowercased()) else{return false}
        let root=home.resolvingSymlinksInPath().standardizedFileURL.path+"/"
        return file.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root)
    }
}
struct SmartRenewalReport:Decodable {
    enum Route:String,Decodable {case profile,cached,recover,linked,phone,found,choose,blocked}
    let deviceID:String,app:ManagerApp,build:String,route:Route,detail:String
    let team:String?,path:String?,digest:String?,omissions:[String]?
    var search:SmartRenewalSearch?
    var keyStatus:String?
    var actionTitle:String {
        switch route {
        case .profile:return "Renew Profile"
        case .cached:return "Renew Saved IPA"
        case .recover:return "Recover & Renew"
        case .linked:return "Re-sign & Renew"
        case .phone:return "Refresh on iPhone…"
        case .found:return omissions?.isEmpty==false ? "Omit Extensions & Link":"Link IPA"
        case .choose:return "Choose IPA…"
        case .blocked:return "Close"
        }
    }
    func valid(for target:ManagerRenewalTarget)->Bool {
        guard deviceID==target.deviceID,app.bundleID==target.bundleID,app.version==target.version else{return false}
        if route == .blocked {return true}
        guard !build.isEmpty,build != "Unknown",app.updatePending != true else{return false}
        let verifiedDigest=digest?.range(of:"^[0-9a-f]{64}$",options:.regularExpression) != nil
        switch route {
        case .profile:return app.profileRenewable==true && app.canRenew
        case .cached:return verifiedDigest && app.librarySaved==true && app.canRenew
        case .recover:return verifiedDigest && app.canRecoverRenewal
        case .linked:return verifiedDigest && app.canRenewLinked
        case .phone:return app.canRefreshOnPhone
        case .found:return app.canLinkExisting && verifiedDigest && path?.hasPrefix("/")==true && omissions != nil
        case .choose:return app.canLinkExisting
        case .blocked:return true
        }
    }
}

private struct ManagerEvent: Decodable {
    let options:[String]?
    let smartRenewal:SmartRenewalReport?
    let smartSign:SmartSignReport?
    let event:String
    let text:String?, percent:Double?, device:ManagerDevice?, apps:[ManagerApp]?, ipa:ManagerIPA?, teams:[ManagerTeam]?
    let files:[ManagerRemoteFile]?,more:Bool?,battery:Int?,charging:Bool?
    let installedBundle:String?,librarySaved:Bool?
    let previousExpiry:Double?,renewedExpiry:Double?
    let code:String?
}

#if !MIRROR_PORTABLE_TESTS
// Separate native sheets, with one device-operation coordinator.
@MainActor private func managerDark(_ view:NSView)->Bool {
    view.effectiveAppearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua
}
@MainActor private func managerGray(_ white:CGFloat)->NSColor {
    NSColor(srgbRed:white,green:white,blue:white,alpha:1)
}
@MainActor private final class ManagerSurface:NSView {
    override func draw(_ dirtyRect:NSRect){
        managerGray(managerDark(self) ? 0.115:0.955).setFill();dirtyRect.fill()
    }
    override func viewDidChangeEffectiveAppearance(){super.viewDidChangeEffectiveAppearance();needsDisplay=true}
}
@MainActor private class ManagerCard:NSView {
    var targeted=false {didSet{needsDisplay=true}}
    var accent:NSColor? {didSet{needsDisplay=true}}
    override init(frame:NSRect){super.init(frame:frame);wantsLayer=true}
    required init?(coder:NSCoder){fatalError("init(coder:) not supported")}
    override var wantsUpdateLayer:Bool {true}
    override func updateLayer(){
        guard let layer=layer else{return}
        let dark=managerDark(self)
        let base=managerGray(dark ? 0.17:0.995)
        let tint=targeted ? NSColor.systemBlue:accent
        let background=tint.flatMap{base.blended(withFraction:dark ? 0.09:0.045,of:$0)} ?? base
        layer.cornerRadius=14;layer.backgroundColor=background.cgColor
        layer.borderWidth=1;layer.borderColor=(targeted ? NSColor.systemBlue:managerGray(dark ? 0.27:0.87)).cgColor
        layer.masksToBounds=false;layer.shadowColor=NSColor.black.cgColor
        layer.shadowOpacity=dark ? 0.16:0.065;layer.shadowRadius=5;layer.shadowOffset=CGSize(width:0,height:-2)
        layer.shadowPath=CGPath(roundedRect:bounds,cornerWidth:14,cornerHeight:14,transform:nil)
    }
    override func viewDidChangeEffectiveAppearance(){super.viewDidChangeEffectiveAppearance();needsDisplay=true}
    override func setFrameSize(_ newSize:NSSize){super.setFrameSize(newSize);needsDisplay=true}
}

// Local stat-card styling. Draw only when the metric or appearance changes;
// the card is deliberately not a button or a new signing/renewal action.
@MainActor private final class ManagerMetricCard:ManagerCard {
    private let index:Int, metricTitle:String
    private let iconTile=NSView(), badgeTile=NSView(), badgeDot=NSView()
    private let icon=NSImageView(), titleField=NSTextField(labelWithString:"")
    private let valueField=NSTextField(labelWithString:"—"), badgeField=NSTextField(labelWithString:"Offline")
    private var current=ManagerMetricSummary.Metric(value:"—",status:"Offline",tone:.neutral,valueTone:.neutral)
    var displayedValue:String {valueField.stringValue}
    var displayedStatus:String {badgeField.stringValue}

    init(index:Int,title:String,symbol:String){
        self.index=index;metricTitle=title
        super.init(frame:ManagerMetricLayout.cardFrame(index))
        titleField.stringValue=title
        titleField.font = .systemFont(ofSize:12,weight:.medium)
        valueField.font = .monospacedDigitSystemFont(ofSize:31,weight:.semibold)
        badgeField.font = .systemFont(ofSize:10,weight:.semibold)
        for field in [titleField,valueField,badgeField] {
            field.maximumNumberOfLines=1;field.lineBreakMode = .byTruncatingTail
        }
        for view in [iconTile,badgeTile,badgeDot] {view.wantsLayer=true}
        icon.image=NSImage(systemSymbolName:symbol,accessibilityDescription:nil)?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize:16,weight:.medium))
        icon.imageScaling = .scaleProportionallyDown
        iconTile.addSubview(icon);badgeTile.addSubview(badgeDot);badgeTile.addSubview(badgeField)
        for view in [iconTile,badgeTile,titleField,valueField] as [NSView] {addSubview(view)}
        display(current)
        layoutContents()
    }
    required init?(coder:NSCoder){fatalError("init(coder:) not supported")}
    private func ink(_ tone:ManagerMetricSummary.Tone,dark:Bool)->NSColor {
        switch tone {
        case .green:return dark ? NSColor(srgbRed:0.40,green:0.83,blue:0.57,alpha:1):NSColor(srgbRed:0.06,green:0.49,blue:0.27,alpha:1)
        case .orange:return dark ? NSColor(srgbRed:1,green:0.69,blue:0.35,alpha:1):NSColor(srgbRed:0.70,green:0.33,blue:0.02,alpha:1)
        case .blue:return dark ? NSColor(srgbRed:0.46,green:0.68,blue:1,alpha:1):NSColor(srgbRed:0.12,green:0.34,blue:0.84,alpha:1)
        case .neutral:return managerGray(dark ? 0.76:0.36)
        }
    }
    func display(_ metric:ManagerMetricSummary.Metric){
        guard current != metric || toolTip==nil else{return}
        current=metric
        valueField.stringValue=metric.value;badgeField.stringValue=metric.status
        setAccessibilityLabel(metricTitle+": "+metric.value+" · "+metric.status)
        toolTip=metricTitle+": "+metric.value+" · "+metric.status
        let explanation=["Apps with a known development profile, including expired profiles.","Expired profiles and profiles expiring within 24 hours.","Apps eligible for renewal."][index]
        toolTip=metricTitle+": "+metric.value+" · "+metric.status+"\n"+explanation
        refreshPalette();layoutContents();needsDisplay=true
    }
    private func refreshPalette(){
        let dark=managerDark(self),base=managerGray(dark ? 0.17:0.995)
        let iconTone:[ManagerMetricSummary.Tone]=[.green,.orange,.blue]
        let symbolInk=ink(iconTone[index],dark:dark),statusInk=ink(current.tone,dark:dark)
        icon.contentTintColor=symbolInk
        iconTile.layer?.backgroundColor=(base.blended(withFraction:dark ? 0.20:0.12,of:symbolInk) ?? base).cgColor
        iconTile.layer?.cornerRadius=10
        badgeTile.layer?.backgroundColor=(base.blended(withFraction:dark ? 0.18:0.10,of:statusInk) ?? base).cgColor
        badgeTile.layer?.cornerRadius=10
        badgeDot.layer?.backgroundColor=statusInk.cgColor;badgeDot.layer?.cornerRadius=2.5
        badgeField.textColor=statusInk
        titleField.textColor = .secondaryLabelColor
        valueField.textColor=current.valueTone.map{ink($0,dark:dark)} ?? .labelColor
    }
    override func updateLayer(){
        super.updateLayer()
        // White/charcoal card surfaces with a subtle blue border for ready
        // renewals, rather than a colored full-card fill.
        if index==2,current.tone == .blue {
            layer?.borderColor=ink(.blue,dark:managerDark(self)).withAlphaComponent(0.38).cgColor
        }
        refreshPalette()
    }
    private func layoutContents(){
        let frames=ManagerMetricLayout.contentFrames(in:bounds)
        iconTile.frame=frames.icon
        icon.frame=NSRect(x:7,y:7,width:18,height:18)
        titleField.frame=frames.title;valueField.frame=frames.value
        // Keep the pill's right edge aligned; size it to its actual label.
        let labelWidth=ceil(badgeField.intrinsicContentSize.width)
        let width=min(frames.badge.width,max(46,labelWidth+25))
        badgeTile.frame=NSRect(x:frames.badge.maxX-width,y:frames.badge.minY,width:width,height:frames.badge.height)
        badgeDot.frame=NSRect(x:8,y:7.5,width:5,height:5)
        badgeField.frame=NSRect(x:18,y:3,width:max(0,width-24),height:14)
    }
    override func layout(){super.layout();layoutContents()}
    override func setFrameSize(_ size:NSSize){super.setFrameSize(size);needsLayout=true}
    override func viewDidChangeEffectiveAppearance(){super.viewDidChangeEffectiveAppearance();refreshPalette()}
    #if MIRROR_UI_TESTS
    var contentFits:Bool {
        layoutContents()
        let pieces:[NSView]=[iconTile,badgeTile,titleField,valueField]
        return pieces.allSatisfy{bounds.contains($0.frame)} &&
            pieces.enumerated().allSatisfy{n,view in pieces.dropFirst(n+1).allSatisfy{!view.frame.intersects($0.frame)}} &&
            badgeTile.bounds.contains(badgeField.frame) && badgeTile.bounds.contains(badgeDot.frame) &&
            !badgeField.frame.intersects(badgeDot.frame) && iconTile.bounds.contains(icon.frame) &&
            badgeField.intrinsicContentSize.width<=badgeField.frame.width+1
    }
    #endif
}

@MainActor private class ManagerActionButton:NSButton {
    enum Style {case neutral,primary,accent,danger,plain}
    var managerStyle:Style = .neutral {didSet{if oldValue != managerStyle {restyle()}}}
    private var tracking:NSTrackingArea?,hovered=false
    override var isEnabled:Bool {didSet{if oldValue != isEnabled {restyle()}}}
    override func updateTrackingAreas(){
        super.updateTrackingAreas()
        if let tracking=tracking {removeTrackingArea(tracking)}
        let area=NSTrackingArea(rect:.zero,options:[.mouseEnteredAndExited,.activeInKeyWindow,.inVisibleRect],owner:self,userInfo:nil)
        tracking=area;addTrackingArea(area)
    }
    override func mouseEntered(with event:NSEvent){hovered=true;restyle()}
    override func mouseExited(with event:NSEvent){hovered=false;restyle()}
    override func viewDidChangeEffectiveAppearance(){super.viewDidChangeEffectiveAppearance();restyle()}
    func restyle(){
        isBordered=false;wantsLayer=true
        // AppKit otherwise centers the title independently and pins a leading
        // image to the edge on borderless buttons. Keep the image + title
        // together as one centered group, even after title/enable changes.
        alignment = .center;imageHugsTitle=true
        let dark=managerDark(self),enabled=isEnabled
        let solid=managerStyle == .primary || managerStyle == .accent
        let active=hovered && enabled
        let fill:NSColor
        if managerStyle == .plain {fill=active ? managerGray(dark ? 0.26:0.92):.clear}
        else if !enabled {fill=managerGray(dark ? 0.19:0.95)}
        else if managerStyle == .primary {fill=NSColor(srgbRed:0.12,green:active ? 0.55:0.47,blue:0.30,alpha:1)}
        else if managerStyle == .accent {fill=NSColor(srgbRed:0.18,green:active ? 0.47:0.40,blue:0.78,alpha:1)}
        else {fill=managerGray(dark ? (active ? 0.28:0.22):(active ? 0.92:0.985))}
        layer?.cornerRadius=7;layer?.backgroundColor=fill.cgColor
        layer?.borderWidth=managerStyle == .plain ? 0:1
        layer?.borderColor=(solid && enabled ? fill:managerGray(dark ? (active ? 0.42:0.32):(active ? 0.73:0.85))).cgColor
        layer?.shadowColor=NSColor.black.cgColor;layer?.shadowRadius=active ? 4:2
        layer?.shadowOpacity=enabled && managerStyle != .plain ? (active ? 0.15:0.07):0
        layer?.shadowOffset=CGSize(width:0,height:-1);layer?.masksToBounds=false
        contentTintColor = !enabled ? .disabledControlTextColor:(solid ? .white:(managerStyle == .danger ? .systemRed:.labelColor))
        needsDisplay=true
    }
    override func mouseDown(with event:NSEvent){
        if isEnabled {layer?.opacity=0.82}
        super.mouseDown(with:event)
        layer?.opacity=1;restyle()
    }
}

@MainActor private final class ManagerAppRow:NSTableRowView {
    private var tracking:NSTrackingArea?,hovered=false
    override var interiorBackgroundStyle:NSView.BackgroundStyle {.normal}
    override func updateTrackingAreas(){
        super.updateTrackingAreas()
        if let tracking=tracking {removeTrackingArea(tracking)}
        let area=NSTrackingArea(rect:.zero,options:[.mouseEnteredAndExited,.activeInKeyWindow,.inVisibleRect],owner:self,userInfo:nil)
        tracking=area;addTrackingArea(area)
    }
    override func mouseEntered(with event:NSEvent){hovered=true;needsDisplay=true}
    override func mouseExited(with event:NSEvent){hovered=false;needsDisplay=true}
    override func drawBackground(in dirtyRect:NSRect){
        guard hovered && !isSelected else{return}
        let path=NSBezierPath(roundedRect:bounds.insetBy(dx:2,dy:2),xRadius:8,yRadius:8)
        managerGray(managerDark(self) ? 0.23:0.95).setFill();path.fill()
    }
    override func drawSelection(in dirtyRect:NSRect){
        guard selectionHighlightStyle != .none else{return}
        let rect=bounds.insetBy(dx:2,dy:2)
        let path=NSBezierPath(roundedRect:rect,xRadius:8,yRadius:8)
        let blue=NSColor.systemBlue
        blue.withAlphaComponent(managerDark(self) ? 0.19:0.10).setFill();path.fill()
        blue.withAlphaComponent(0.28).setStroke();path.lineWidth=1;path.stroke()
    }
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

@MainActor private final class ManagerEditingWindow:NSWindow {
    override func sendEvent(_ event:NSEvent) {
        if event.type == .keyDown, let editor=firstResponder as? NSTextView, editor.isFieldEditor,
           event.modifierFlags.intersection([.command,.option,.control,.shift]) == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "a": editor.selectAll(nil);return
            case "c": editor.copy(nil);return
            case "v": editor.paste(nil);return
            case "x": editor.cut(nil);return
            default:break
            }
        }
        super.sendEvent(event)
    }
}
// Row actions use the underlying identifier, not the truncated button title
// or whichever row happened to be selected. Context menus work on any column.
@MainActor private final class ManagerAppsTable:NSTableView {
    var menuForRow:((Int)->NSMenu?)?
    override func menu(for event:NSEvent)->NSMenu? {
        let index=row(at:convert(event.locationInWindow,from:nil))
        if index>=0,let menu=menuForRow?(index){return menu}
        return super.menu(for:event)
    }
}
@MainActor private final class ManagerBundleButton:NSButton {
    var bundleTarget:ManagerRenewalTarget?
    override func resetCursorRects(){
        super.resetCursorRects()
        if isEnabled {addCursorRect(bounds,cursor:.pointingHand)}
    }
}
@MainActor private final class ManagerRenewalStatusButton:NSButton {
    var recordID:UUID?
}
@MainActor private final class ManagerRenameButton:ManagerActionButton {
    var renameTarget:ManagerRenewalTarget?
}
@MainActor private final class ManagerRenewButton:ManagerActionButton {
    var renewalTarget:ManagerRenewalTarget?
}

// A modeless, local-only view can be opened from a notification without
// raising the mirror, restarting USB, or interrupting an in-progress operation.
@MainActor private final class RenewalHistoryBrowser:NSObject,NSTableViewDataSource,NSTableViewDelegate {
    private let panel=NSPanel(contentRect:NSRect(x:0,y:0,width:650,height:475),styleMask:[.titled,.closable],backing:.buffered,defer:false)
    private let table=NSTableView()
    private let search=NSSearchField()
    private let scope=NSPopUpButton()
    private let summary=NSTextField(labelWithString:"")
    private let detail=NSTextView()
    private let empty=NSTextField(labelWithString:"")
    private var entries=[RenewalHistoryEntry]()
    private var shown=[RenewalHistoryEntry]()
    private var copyButton:NSButton!
    private var clearButton:NSButton!
    private let scroll=NSScrollView()
    var onClear:(()->Void)?
    override init(){
        super.init()
        panel.title="Renewal History";panel.isReleasedWhenClosed=false;panel.isFloatingPanel=false
        let root=NSView(frame:NSRect(x:0,y:0,width:650,height:475))
        panel.contentView=root
        func place(_ view:NSView,_ x:CGFloat,_ y:CGFloat,_ width:CGFloat,_ height:CGFloat) {
            view.frame=NSRect(x:x,y:y,width:width,height:height);root.addSubview(view)
        }
        let heading=NSTextField(labelWithString:"Renewal History")
        heading.font = .systemFont(ofSize:21,weight:.semibold)
        heading.setAccessibilityLabel("Renewal History")
        place(heading,20,431,610,27)
        summary.textColor = .secondaryLabelColor;summary.font = .systemFont(ofSize:12)
        place(summary,20,407,610,18)
        search.placeholderString="Search by app or version";search.sendsSearchStringImmediately=true
        search.target=self;search.action=#selector(filtersChanged(_:))
        search.setAccessibilityLabel("Search renewal results")
        place(search,20,365,446,27)
        scope.addItems(withTitles:RenewalHistoryStore.Filter.allCases.map(\.title))
        scope.target=self;scope.action=#selector(filtersChanged(_:))
        scope.setAccessibilityLabel("Filter by renewal result")
        place(scope,478,365,152,27)
        panel.initialFirstResponder=search
        table.usesAlternatingRowBackgroundColors=true;table.style = .inset
        table.allowsMultipleSelection=false;table.allowsColumnReordering=false
        table.allowsColumnResizing=false;table.rowHeight=25
        table.dataSource=self;table.delegate=self
        for (key,title,width) in [("app","App",226.0),("outcome","Result",130.0),("mode","Mode",82.0),("date","Date",137.0)] {
            let col=NSTableColumn(identifier:NSUserInterfaceItemIdentifier(key));col.title=title;col.width=width;table.addTableColumn(col)
        }
        table.setAccessibilityLabel("Renewal results")
        scroll.borderType = .bezelBorder;scroll.hasVerticalScroller=true;scroll.documentView=table
        place(scroll,20,171,610,183)
        empty.alignment = .center;empty.textColor = .secondaryLabelColor
        place(empty,30,246,590,24)
        let details=NSScrollView()
        details.borderType = .bezelBorder;details.hasVerticalScroller=true
        detail.isEditable=false;detail.isSelectable=true
        detail.font = .systemFont(ofSize:12);detail.textContainerInset=NSSize(width:8,height:7)
        detail.isVerticallyResizable=true;detail.isHorizontallyResizable=false;detail.autoresizingMask=[.width]
        detail.textContainer?.widthTracksTextView=true;detail.setAccessibilityLabel("Selected renewal result")
        details.documentView=detail
        place(details,20,61,610,98)
        detail.frame=details.contentView.bounds
        clearButton=NSButton(title:"Clear History…",target:self,action:#selector(clear(_:)))
        copyButton=NSButton(title:"Copy History",target:self,action:#selector(copy(_:)))
        let done=NSButton(title:"Done",target:self,action:#selector(close(_:)))
        for button in [clearButton!,copyButton!,done] {button.bezelStyle = .rounded}
        done.keyEquivalent="\r"
        place(clearButton,20,17,121,30);place(copyButton,421,17,116,30);place(done,551,17,79,30)
        reload()
    }
    func show(recordID:UUID?) {
        search.stringValue="";scope.selectItem(at:0)
        reload(recordID:recordID)
        if !panel.isVisible {panel.center()}
        NSApp.activate(ignoringOtherApps:true);panel.makeKeyAndOrderFront(nil)
    }
    private func reload(recordID:UUID?=nil,records:[RenewalHistoryEntry]?=nil){
        entries=records ?? RenewalHistoryStore.load()
        let filter=RenewalHistoryStore.Filter(rawValue:scope.indexOfSelectedItem) ?? .all
        shown=RenewalHistoryStore.visible(entries,query:search.stringValue,filter:filter)
        table.reloadData();table.deselectAll(nil)
        if let index=RenewalHistoryStore.selectedIndex(recordID,in:shown) {
            table.selectRowIndexes(IndexSet(integer:index),byExtendingSelection:false);table.scrollRowToVisible(index)
        }else if !shown.isEmpty {
            table.selectRowIndexes(IndexSet(integer:0),byExtendingSelection:false);table.scrollRowToVisible(0)
        }
        let count=entries.count==shown.count ? "\(entries.count) saved locally" : "\(shown.count) of \(entries.count) results"
        let missing=recordID != nil && RenewalHistoryStore.selectedIndex(recordID,in:shown)==nil
        summary.stringValue=count+(missing ? " · Linked result is no longer available":"")
        empty.stringValue=entries.isEmpty ? "No renewal results yet." : "No results match this search."
        empty.isHidden = !shown.isEmpty
        copyButton.isEnabled = !entries.isEmpty;clearButton.isEnabled = !entries.isEmpty
        refreshDetail()
    }
    private func refreshDetail(){
        detail.string=shown.indices.contains(table.selectedRow) ? RenewalHistoryStore.detailText(shown[table.selectedRow]) : "Select a result to see the previous expiry, verified expiry and next step."
        detail.scrollRangeToVisible(NSRange(location:0,length:0))
    }
    @objc private func filtersChanged(_ sender:Any?){
        let selected=shown.indices.contains(table.selectedRow) ? shown[table.selectedRow].id:nil
        reload(recordID:nil,records:entries)
        if let index=RenewalHistoryStore.selectedIndex(selected,in:shown) {
            table.selectRowIndexes(IndexSet(integer:index),byExtendingSelection:false);table.scrollRowToVisible(index)
        }
    }
    @objc private func close(_ sender:Any?){panel.orderOut(nil)}
    @objc private func copy(_ sender:Any?){
        guard !entries.isEmpty else{return}
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entries.reversed().map(RenewalHistoryStore.detailText).joined(separator:"\n\n"),forType:.string)
    }
    @objc private func clear(_ sender:Any?){
        guard !entries.isEmpty,panel.attachedSheet==nil else{return}
        let alert=NSAlert();alert.messageText="Clear renewal history?"
        alert.informativeText="Only this Mac’s saved results will be cleared. iPhone apps, signing data and Auto Renew settings will not change."
        let destructive=alert.addButton(withTitle:"Clear History");destructive.keyEquivalent=""
        let cancel=alert.addButton(withTitle:"Cancel");cancel.keyEquivalent="\r"
        alert.beginSheetModal(for:panel){[weak self] response in
            if response == .alertFirstButtonReturn {RenewalHistoryStore.clear();self?.reload();self?.onClear?()}
        }
    }
    func numberOfRows(in tableView:NSTableView)->Int {shown.count}
    func tableViewSelectionDidChange(_ notification:Notification){refreshDetail()}
    func tableView(_ tableView:NSTableView,viewFor tableColumn:NSTableColumn?,row:Int)->NSView?{
        guard shown.indices.contains(row),let key=tableColumn?.identifier.rawValue else{return nil}
        let item=shown[row]
        var color=NSColor.labelColor
        let text:String
        switch key {
        case "app":text=item.name
        case "outcome":
            text=item.outcome.rawValue
            color=item.outcome == .verified ? .systemGreen : (item.outcome == .failed ? .systemRed : .systemOrange)
        case "mode":text=item.automatic ? "Auto":"Manual";color = .secondaryLabelColor
        default:text=item.date.formatted(date:.abbreviated,time:.shortened);color = .secondaryLabelColor
        }
        let field=NSTextField(labelWithString:text)
        field.lineBreakMode = .byTruncatingTail;field.font = .systemFont(ofSize:12,weight:key=="app" ? .medium:.regular)
        field.toolTip=text
        // Alternate semantic colors still use text to convey every outcome.
        field.textColor=color
        return field
    }
    #if MIRROR_UI_TESTS
    func smokeChecks(_ records:[RenewalHistoryEntry])->[(String,Bool)]{
        reload(recordID:records.first?.id,records:records)
        let target=(records.first?.id != nil && shown.indices.contains(table.selectedRow) && shown[table.selectedRow].id==records.first?.id)
        search.stringValue="no fixture matches";filtersChanged(nil)
        let emptyFilter=shown.isEmpty && !empty.isHidden
        search.stringValue="";scope.selectItem(at:RenewalHistoryStore.Filter.needsReview.rawValue);filtersChanged(nil)
        let reviews=shown.count==records.filter{$0.outcome != .verified}.count
        let views=[search as NSView,scope,table.enclosingScrollView ?? table,clearButton!,copyButton!]
        let fits=panel.contentView.map{ root in views.allSatisfy{root.bounds.contains($0.convert($0.bounds,to:root))}} ?? false
        reload(records:[])
        return [("history-deep-link-row",target),("history-empty-filter",emptyFilter),
                ("history-review-filter",reviews),("history-controls-fit",fits),("history-empty-actions-disabled",!copyButton.isEnabled && !clearButton.isEnabled)]
    }
    #endif
}

@MainActor final class DeviceManager:NSObject,NSTableViewDataSource,NSTableViewDelegate,NSSearchFieldDelegate {
    private let panel=NSWindow(contentRect:NSRect(x:0,y:0,width:960,height:650),styleMask:[.titled],backing:.buffered,defer:false)
    private let installerPanel=ManagerEditingWindow(contentRect:NSRect(x:0,y:0,width:600,height:594),styleMask:[.titled],backing:.buffered,defer:false)
    private var installerMode=false
    private var activeSheet:NSWindow {installerMode ? installerPanel:panel}
    private weak var parent:NSWindow?
    private let table=ManagerAppsTable()
    private let search=NSSearchField(frame:ManagerMetricLayout.searchFrame)
    private let countLabel=NSTextField(labelWithString:"0 apps")
    private let filter=NSPopUpButton(frame:ManagerMetricLayout.filterFrame,pullsDown:false)
    private var smartRenewalReport:SmartRenewalReport?
    private var smartRenewButton:NSButton!
    private var renewButton:NSButton!, renewAllButton:NSButton!, libraryButton:NSButton!, historyButton:NSButton!
    private var backgroundRefresh=false
    private var historyBrowser:RenewalHistoryBrowser?
    private var latestRenewals=[String:RenewalHistoryEntry]()
    private static let autoKey="iPhoneMirror.autoRenew.allowed.v1",attemptKey="iPhoneMirror.autoRenew.attempts.v1",resultKey="iPhoneMirror.autoRenew.result.v1"
    static var hasAutoRenew:Bool {!(UserDefaults.standard.stringArray(forKey:autoKey) ?? []).isEmpty}
    var autoAllowed:()->Bool = {false}
    var onRenewalSuccess:((RenewalNotice)->Void)?
    var onRenewalFailure:((RenewalNotice)->Void)?
    var performanceAPI:NativeAPI?
    private var autoButton:NSButton!,duplicateButton:NSButton!,backupButton:NSButton!,crashButton:NSButton!,performanceButton:NSButton!
    private var metricCards=[ManagerMetricCard]()
    private let autoStatus=NSTextField(labelWithString:"Auto Renew is off by default")
    private var crashPreview="", performanceTask:URLSessionDataTask?
    private var appWorkspaceViews=[NSView]()
    private var lastSearchQuery:String?,lastSearchFilter:Int?
    private var performancePane:ManagerCard?,performanceTable:NSTableView?,performanceTimer:Timer?
    private var performanceEpoch=0
    private let perfCPU=NSTextField(labelWithString:"—"),perfRAM=NSTextField(labelWithString:"—"),perfCount=NSTextField(labelWithString:"—"),perfStatus=NSTextField(labelWithString:"Waiting for sample")
    private var performanceRows=[ManagerProcess]()
    var hasActiveRenewal:Bool {!renewingBundles.isEmpty}
    var isDeviceOperationRunning:Bool {busy}
    var isDeviceWorkspaceVisible:Bool {panel.isVisible || installerPanel.isVisible}
    private var remoteFiles=[ManagerRemoteFile](), remoteMore=false
    private var logWindow:NSPanel?, logText:NSTextView?, batteryTimer:Timer?
    private let emptyList=NSTextField(labelWithString:"Connect an iPhone to see its apps.")
    private let deviceLabel=NSTextField(labelWithString:"No iPhone connected")
    private let detailLabel=NSTextField(labelWithString:"Connect one trusted iPhone via USB.")
    private let batteryLabel=NSTextField(labelWithString:"—")
    private let storageLabel=NSTextField(labelWithString:"—")
    private let modeLabel=NSTextField(labelWithString:"—")
    private let ipaLabel=NSTextField(labelWithString:"Drop an IPA here")
    private let ipaDetail=NSTextField(labelWithString:"Drop an IPA to sign and install. Sign in or choose a signing key below.")
    private let managerStatus=NSTextField(labelWithString:"Ready"),installerStatus=NSTextField(labelWithString:"Ready")
    private let managerProgress=NSProgressIndicator(),installerProgress=NSProgressIndicator()
    private var status:NSTextField {installerMode ? installerStatus:managerStatus}
    private var progress:NSProgressIndicator {installerMode ? installerProgress:managerProgress}
    private var managerErrorButton:NSButton!,installerErrorButton:NSButton!
    private var errorButton:NSButton {installerMode ? installerErrorButton:managerErrorButton}
    private let drop=IPADropArea(frame:NSRect(x:20,y:350,width:520,height:110))
    private let appInfoCard=ManagerCard(frame:NSRect(x:20,y:234,width:224,height:180))
    private let selectedName=NSTextField(labelWithString:"Select an app"),selectedBundle=NSTextField(labelWithString:"Bundle ID —"),selectedVersion=NSTextField(labelWithString:"Version —"),selectedArchive=NSTextField(labelWithString:"Renewal —")
    private let installerDevice=NSTextField(labelWithString:"No iPhone connected"),installerTeam=NSTextField(labelWithString:"Choose an Apple Account")
    private let displayNameField=NSTextField(string:""),bundleField=NSTextField(string:""),versionField=NSTextField(string:""),buildField=NSTextField(string:"")
    private var accountButton:NSButton!, resetBundleButton:NSButton!
    private let updateHint=NSTextField(labelWithString:"Blank fields keep defaults. Changes apply only to a newly signed copy.")
    private var updateCandidates:[ManagerApp] {
        guard !preparedForManualInstall,let package=ipa else{return []}
        return ManagerApp.managedUpdateMatches(apps,original:package.bundleID)
    }
    private var managedUpdateMode:Bool {copyOption?.state != .on && !updateCandidates.isEmpty}
    private var installerEdits:InstallerEdits {
        let values=[displayNameField,bundleField,versionField,buildField].map{$0.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)}
        return InstallerEdits(name:values[0],bundle:copyOption?.state == .on ? "":values[1],version:values[2],build:values[3])
    }
    private var extensionsButton:NSButton!,smartSignButton:NSButton!
    private var smartSignReport:SmartSignReport?
    private var extensionSelection=IPAExtensionSelection()
    private var renameIPAButton:NSButton!,installerRefresh:NSButton!,installerDone:NSButton!,copyBundleButton:NSButton!,deviceToolsButton:NSButton!
    private var copyOption:NSButton!,rememberOption:NSButton!,autoOption:NSButton!,reducedOption:NSButton!
    private let activity=NSTextField(labelWithString:"Choose or drop an IPA to begin.")
    private var installedBundle:String?
    private var libraryURL:URL {FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/iPhoneMirror Unified/IPA Library",isDirectory:true)}
    private var developerPackage=true, preparedForManualInstall=false
    private var chooseButton:NSButton!, quickButton:NSButton!, setupButton:NSButton!, advancedButton:NSButton!, removeButton:NSButton!, refreshButton:NSButton!, doneButton:NSButton!
    private var teams=[ManagerTeam]()
    private let signingChoice=SigningChoice(defaults:.standard)
    private var accountCanceled=false
    private let accountPreferences=AccountSignInPreferences(defaults:.standard)
    private var pendingRememberedEmail:String?
    private var canChangeIPA:Bool {!busy && device != nil && ipa != nil && ipaURL != nil}
    private var lastFailure:(action:String,message:String,code:String?)?
    private var doctorReport="",operationHistory=[String]()
    private var lastErrorCode:String?
    private var renewalRepairTarget:(apps:[ManagerApp],device:ManagerDevice)?
    private var autoAuthPaused=Set<String>()
    private var apps=[ManagerApp](), visibleApps=[ManagerApp](), device:ManagerDevice?, ipa:ManagerIPA?, ipaURL:URL?
    private var busy=false, receivedResult=false, receivedDone=false, lastError:String?
    private var selectedApp:ManagerApp? {visibleApps.indices.contains(table.selectedRow) ? visibleApps[table.selectedRow]:nil}
    private var renewableApps:[ManagerApp] {apps.filter(\.canRenew)}
    private var renewingBundles=Set<String>()
    private var renewalReadbacks=[String:RenewalReadback]()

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
        let b=ManagerActionButton(frame:frame);b.title=title;b.target=self;b.action=action;b.setButtonType(.momentaryPushIn);b.bezelStyle = .rounded
        b.font = .systemFont(ofSize:12,weight:.medium)
        if let icon=icon,let image=NSImage(systemSymbolName:icon,accessibilityDescription:nil) {
            b.image=image.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize:12,weight:.medium)) ?? image;b.imagePosition = .imageLeading
        }
        b.restyle();return b
    }
    private func makePanel(){
        panel.title="iPhoneMirror — App Manager";panel.isReleasedWhenClosed=false
        let root=ManagerSurface(frame:NSRect(x:0,y:0,width:960,height:650));panel.contentView=root
        let title=NSTextField(labelWithString:"App Manager")
        let mark=symbol("square.stack.3d.up.fill",NSRect(x:21,y:594,width:36,height:38),size:25)
        mark.contentTintColor = .systemBlue;root.addSubview(mark)
        label(title,NSRect(x:67,y:606,width:450,height:33),28,weight:.semibold)
        root.addSubview(title);let subtitle=caption("Installed apps · renewal · device diagnostics",NSRect(x:68,y:586,width:460,height:18),in:root)
        refreshButton=button("Reload List",NSRect(x:824,y:602,width:116,height:32),#selector(refreshAction(_:)),icon:"arrow.clockwise")
        refreshButton.toolTip="Read installed apps and expiry dates from the iPhone without renewing anything."

        let card=ManagerCard(frame:NSRect(x:20,y:426,width:224,height:148))
        root.addSubview(card)
        card.addSubview(symbol("iphone",NSRect(x:12,y:105,width:28,height:34),size:25))
        label(deviceLabel,NSRect(x:48,y:118,width:164,height:19),13,weight:.semibold)
        label(detailLabel,NSRect(x:48,y:99,width:164,height:16),10,secondary:true)
        card.addSubview(deviceLabel);card.addSubview(detailLabel)
        let divider=NSBox(frame:NSRect(x:12,y:92,width:200,height:1));divider.boxType = .separator;card.addSubview(divider)
        for (icon,title,field,y) in [("battery.100","Battery",batteryLabel,72.0),("internaldrive","Storage free",storageLabel,44.0),("hammer","Developer Mode",modeLabel,16.0)] {
            let glyph=symbol(icon,NSRect(x:13,y:y-8,width:23,height:24),size:16);glyph.contentTintColor=title=="Battery" ? .systemGreen:(title=="Developer Mode" ? .systemBlue:.secondaryLabelColor);card.addSubview(glyph)
            _ = caption(title,NSRect(x:44,y:y+4,width:166,height:12),in:card)
            label(field,NSRect(x:44,y:y-10,width:166,height:14),11,weight:.medium);card.addSubview(field)
        }

        let selectionTitle=NSTextField(labelWithString:"Selected application")
        label(selectionTitle,NSRect(x:12,y:146,width:200,height:23),15,weight:.semibold);appInfoCard.addSubview(selectionTitle)
        label(selectedName,NSRect(x:12,y:117,width:200,height:21),14,weight:.semibold)
        label(selectedBundle,NSRect(x:12,y:94,width:200,height:17),10,secondary:true)
        label(selectedVersion,NSRect(x:12,y:73,width:200,height:17),11,secondary:true)
        label(selectedArchive,NSRect(x:12,y:52,width:200,height:17),11,weight:.medium,secondary:true)
        copyBundleButton=button("Copy ID",NSRect(x:8,y:10,width:102,height:30),#selector(copySelectedBundle(_:)),icon:"doc.on.doc")
        deviceToolsButton=button("More…",NSRect(x:114,y:10,width:102,height:30),#selector(showDeviceTools(_:)),icon:"ellipsis")
        for v in [selectedName,selectedBundle,selectedVersion,selectedArchive,copyBundleButton!,deviceToolsButton!] as [NSView] {appInfoCard.addSubview(v)}

        let tools=ManagerCard(frame:NSRect(x:20,y:64,width:224,height:158));root.addSubview(tools)
        let toolTitle=NSTextField(labelWithString:"Device tools");label(toolTitle,NSRect(x:14,y:126,width:190,height:22),15,weight:.semibold);tools.addSubview(toolTitle)
        backupButton=button("App Data Backup…",NSRect(x:12,y:88,width:200,height:30),#selector(backupOptions(_:)),icon:"externaldrive")
        crashButton=button("Crash Logs…",NSRect(x:12,y:50,width:200,height:30),#selector(openCrashLogs(_:)),icon:"doc.text.magnifyingglass")
        performanceButton=button("Performance Monitor…",NSRect(x:12,y:12,width:200,height:30),#selector(openPerformance(_:)),icon:"waveform.path.ecg")
        for v in [backupButton!,crashButton!,performanceButton!] {tools.addSubview(v)}
        let listCard=ManagerCard(frame:NSRect(x:260,y:64,width:680,height:510));root.addSubview(listCard);appWorkspaceViews.append(listCard)
        for (index,item) in [("Signed apps","checkmark.circle"),("Due in 24h","clock"),("Renew ready","arrow.triangle.2.circlepath")].enumerated() {
            let metric=ManagerMetricCard(index:index,title:item.0,symbol:item.1)
            root.addSubview(metric);appWorkspaceViews.append(metric);metricCards.append(metric)
        }
        let listTitle=NSTextField(labelWithString:"Installed apps")
        label(listTitle,ManagerMetricLayout.listTitleFrame,17,weight:.semibold);root.addSubview(listTitle);appWorkspaceViews.append(listTitle)
        filter.addItems(withTitles:["All apps","Signed","Expiring","Expired","IPA library","Expiry order"]);filter.target=self;filter.action=#selector(searchChanged(_:));filter.toolTip="Filter apps or sort by expiry (earliest first)"
        label(countLabel,ManagerMetricLayout.listCountFrame,11,weight:.medium,secondary:true);countLabel.alignment = .right
        search.placeholderString="Search apps, bundle IDs or versions";search.sendsSearchStringImmediately=true
        search.delegate=self;search.target=self;search.action=#selector(searchChanged(_:))
        search.setAccessibilityLabel("Search installed apps")
        let scroll=NSScrollView(frame:ManagerMetricLayout.tableFrame)
        renewButton=button("Renew",NSRect(x:278,y:122,width:100,height:30),#selector(renewSelected(_:)),icon:"arrow.clockwise")
        renewAllButton=button("Renew All",NSRect(x:530,y:122,width:112,height:30),#selector(renewAll(_:)),icon:"arrow.clockwise")
        (renewButton as? ManagerActionButton)?.managerStyle = .primary
        (renewAllButton as? ManagerActionButton)?.managerStyle = .primary
        smartRenewButton=button("Smart Renew…",NSRect(x:382,y:122,width:144,height:30),#selector(smartRenewSelected(_:)),icon:"wand.and.stars")
        smartRenewButton.toolTip="Check the selected app, original signing key and saved IPA before asking for a file."
        smartRenewButton.setAccessibilityLabel("Smart Renew selected app")
        libraryButton=button("IPA Library…",NSRect(x:790,y:122,width:132,height:30),#selector(openLibrary(_:)),icon:"folder")
        duplicateButton=button("Duplicate…",NSRect(x:646,y:122,width:140,height:30),#selector(duplicateSelected(_:)),icon:"plus.square.on.square")
        autoButton=NSButton(checkboxWithTitle:"Auto Renew selected app",target:self,action:#selector(toggleAutoRenew(_:)));autoButton.frame=NSRect(x:278,y:86,width:216,height:25)
        label(autoStatus,NSRect(x:500,y:90,width:294,height:18),11,secondary:true)
        historyButton=button("History…",NSRect(x:802,y:83,width:120,height:30),#selector(openRenewalHistory(_:)),icon:"clock.arrow.circlepath")
        historyButton.toolTip="View verified renewals and stopped attempts saved on this Mac"
        scroll.hasVerticalScroller=true;scroll.autohidesScrollers=true;scroll.borderType = .noBorder
        scroll.drawsBackground=false
        table.headerView=NSTableHeaderView();table.style = .inset;table.rowHeight=58;table.intercellSpacing=NSSize(width:6,height:2)
        table.backgroundColor = .clear;table.usesAlternatingRowBackgroundColors=false;table.allowsMultipleSelection=false
        table.allowsEmptySelection=true;table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        for (id,title,width) in [("app","Application",330.0),("version","Version",80.0),("expiry","Profile expiry",204.0)] {
            let c=NSTableColumn(identifier:NSUserInterfaceItemIdentifier(id));c.title=title;c.width=CGFloat(width);c.minWidth=id=="expiry" ? 184:CGFloat(width)/2;table.addTableColumn(c)
        }
        scroll.documentView=table
        label(emptyList,ManagerMetricLayout.emptyFrame,12,secondary:true);emptyList.alignment = .center
        let footerDivider=NSBox(frame:NSRect(x:20,y:52,width:920,height:1));footerDivider.boxType = .separator;root.addSubview(footerDivider)
        label(status,NSRect(x:20,y:26,width:430,height:19),11,secondary:true)
        managerErrorButton=button("Error Details…",NSRect(x:460,y:12,width:130,height:30),#selector(showError(_:)),icon:"exclamationmark.circle")
        errorButton.toolTip="Read or copy the original device error";errorButton.isHidden=true
        progress.frame=NSRect(x:20,y:12,width:430,height:9);progress.style = .bar;progress.minValue=0;progress.maxValue=100;progress.isIndeterminate=true;progress.isHidden=true
        removeButton=button("Remove…",NSRect(x:704,y:12,width:136,height:30),#selector(remove(_:)),icon:"trash")
        removeButton.toolTip="Uninstall the selected application after confirmation"
        doneButton=button("Done",NSRect(x:854,y:12,width:86,height:30),#selector(done(_:)),icon:"checkmark")
        (doneButton as? ManagerActionButton)?.managerStyle = .accent
        (removeButton as? ManagerActionButton)?.managerStyle = .danger
        for v in [refreshButton!,appInfoCard,countLabel,filter,search,scroll,emptyList,renewButton!,smartRenewButton!,renewAllButton!,libraryButton!,duplicateButton!,autoButton!,autoStatus,historyButton!,status,progress,managerErrorButton!,removeButton!,doneButton!] as [NSView] {root.addSubview(v)}
        appWorkspaceViews += [countLabel,filter,search,scroll,emptyList,renewButton!,smartRenewButton!,renewAllButton!,libraryButton!,duplicateButton!,autoButton!,autoStatus,historyButton!]
        // Keep the original 960 x 650 layout as the baseline. Extra vertical
        // space belongs to the table, not larger text, buttons or metric cards.
        root.autoresizesSubviews=true
        let topViews:[NSView]=[mark,title,subtitle,refreshButton!,card,appInfoCard,tools,listTitle,countLabel,filter,search]
        for v in topViews+metricCards.map({$0 as NSView}) {v.autoresizingMask = [.minYMargin]}
        listCard.autoresizingMask = [.height];scroll.autoresizingMask = [.height]
        emptyList.autoresizingMask = [.minYMargin,.maxYMargin]
        makeInstallerPanel()
        table.dataSource=self;table.delegate=self
        table.menuForRow={[weak self] row in
            guard let self=self,self.visibleApps.indices.contains(row),let device=self.device else{return nil}
            let app=self.visibleApps[row]
            return self.bundleMenu(ManagerRenewalTarget(deviceID:device.id,bundleID:app.bundleID,version:app.version))
        }
        updateFilteredApps(preserveSelection:false)
    }
    private func makeInstallerPanel(){
        installerPanel.title="iPhoneMirror — IPA Installer";installerPanel.isReleasedWhenClosed=false
        let root=NSView(frame:NSRect(x:0,y:0,width:600,height:594));installerPanel.contentView=root
        let title=NSTextField(labelWithString:"IPA Installer");label(title,NSRect(x:18,y:550,width:350,height:30),26,weight:.semibold);root.addSubview(title)
        smartSignButton=button("Smart Sign…",NSRect(x:402,y:550,width:180,height:30),#selector(smartSignAction(_:)),icon:"wand.and.stars")
        smartSignButton.toolTip="Check the IPA, local signing keys and installed apps before choosing a signing route."
        smartSignButton.setAccessibilityLabel("Smart Sign and Renewal");root.addSubview(smartSignButton)
        _ = caption("USB sideloading · Apple Development signing",NSRect(x:18,y:530,width:564,height:16),in:root)
        drop.frame=NSRect(x:18,y:420,width:564,height:102)
        drop.addSubview(symbol("shippingbox",NSRect(x:14,y:57,width:32,height:32),size:27))
        label(ipaLabel,NSRect(x:58,y:72,width:490,height:21),14,weight:.semibold)
        label(ipaDetail,NSRect(x:58,y:36,width:490,height:33),11,secondary:true)
        ipaDetail.maximumNumberOfLines=2;ipaDetail.lineBreakMode = .byWordWrapping
        extensionsButton=button("App Extensions…",NSRect(x:14,y:6,width:256,height:27),#selector(chooseExtensions(_:)),icon:"puzzlepiece.extension")
        extensionsButton.setAccessibilityLabel("Choose app extensions to keep")
        renameIPAButton=button("Rename IPA…",NSRect(x:278,y:6,width:132,height:27),#selector(renameIPA(_:)),icon:"pencil")
        renameIPAButton.setAccessibilityLabel("Rename IPA file")
        chooseButton=button("Choose IPA…",NSRect(x:418,y:6,width:130,height:27),#selector(chooseIPA(_:)),icon:"folder")
        drop.accept={[weak self] url in self?.inspect(url)}
        for v in [ipaLabel,extensionsButton!,renameIPAButton!,ipaDetail,chooseButton!] as [NSView] {drop.addSubview(v)}
        root.addSubview(drop)

        let target=ManagerCard(frame:NSRect(x:18,y:301,width:564,height:109));root.addSubview(target)
        _ = caption("IPHONE · USB",NSRect(x:14,y:86,width:280,height:15),in:target)
        label(installerDevice,NSRect(x:14,y:63,width:378,height:20),13,weight:.medium);target.addSubview(installerDevice)
        _ = caption("APPLE ACCOUNT · SIGNING KEY",NSRect(x:14,y:40,width:360,height:14),in:target)
        label(installerTeam,NSRect(x:14,y:18,width:378,height:19),12,weight:.medium);target.addSubview(installerTeam)
        installerRefresh=button("Refresh",NSRect(x:400,y:70,width:148,height:26),#selector(refreshAction(_:)),icon:"arrow.clockwise")
        accountButton=button("Apple Accounts…",NSRect(x:400,y:39,width:148,height:26),#selector(openAppleAccount(_:)),icon:"person.crop.circle")
        setupButton=button("Test Key…",NSRect(x:400,y:8,width:148,height:26),#selector(setupSigning(_:)),icon:"key")
        accountButton.toolTip="Sign in, switch signing identities or remove a saved session."
        setupButton.toolTip="Test signing access with the selected key without installing an app"
        for v in [installerRefresh!,accountButton!,setupButton!] {target.addSubview(v)}

        let options=ManagerCard(frame:NSRect(x:18,y:91,width:564,height:200));root.addSubview(options)
        _ = caption("APP OPTIONS · EDIT SIGNED COPY",NSRect(x:14,y:177,width:536,height:15),in:options)
        _ = caption("Display name",NSRect(x:14,y:156,width:260,height:14),in:options)
        _ = caption("Bundle ID (optional)",NSRect(x:288,y:156,width:260,height:14),in:options)
        displayNameField.frame=NSRect(x:14,y:128,width:260,height:25);displayNameField.placeholderString="Keep original app name"
        bundleField.frame=NSRect(x:288,y:128,width:230,height:25);bundleField.placeholderString="Automatic · stable per team"
        resetBundleButton=button("",NSRect(x:522,y:128,width:26,height:25),#selector(resetBundle(_:)),icon:"arrow.counterclockwise")
        resetBundleButton.imagePosition = .imageOnly
        resetBundleButton.setAccessibilityLabel("Reset to original Bundle ID");resetBundleButton.toolTip="Reset to original Bundle ID"
        options.addSubview(resetBundleButton)
        bundleField.toolTip="Leave blank for automatic Bundle ID. An explicit ID may update an existing matching app. Do not combine with separate copy."
        _ = caption("Version",NSRect(x:14,y:107,width:260,height:14),in:options)
        _ = caption("Build number",NSRect(x:288,y:107,width:260,height:14),in:options)
        versionField.frame=NSRect(x:14,y:79,width:260,height:25);versionField.placeholderString="Keep original version"
        buildField.frame=NSRect(x:288,y:79,width:260,height:25);buildField.placeholderString="Keep original build"
        for (field,name) in [(displayNameField,"App display name"),(bundleField,"Destination Bundle ID"),(versionField,"App version"),(buildField,"App build number")] {
            field.font = .systemFont(ofSize:12);field.setAccessibilityLabel(name);options.addSubview(field)
        }
        copyOption=NSButton(checkboxWithTitle:"Install as separate copy",target:self,action:#selector(installerOptionsChanged(_:)));copyOption.frame=NSRect(x:14,y:49,width:268,height:23)
        copyOption.toolTip="Generate a new Bundle ID instead of using the entered ID. Uncheck to restore your custom ID."
        reducedOption=NSButton(checkboxWithTitle:"Allow reduced capabilities",target:self,action:#selector(installerOptionsChanged(_:)));reducedOption.frame=NSRect(x:288,y:49,width:260,height:23)
        reducedOption.toolTip="Leave off unless you accept losing unsupported app capabilities"
        rememberOption=NSButton(checkboxWithTitle:"Save original for renewal",target:self,action:#selector(installerOptionsChanged(_:)));rememberOption.frame=NSRect(x:14,y:25,width:268,height:23);rememberOption.state = .on
        autoOption=NSButton(checkboxWithTitle:"Auto Renew before expiry",target:self,action:#selector(installerOptionsChanged(_:)));autoOption.frame=NSRect(x:288,y:25,width:260,height:23)
        autoOption.toolTip="Opt in for this exact installed app when its profile has 24 hours or less remaining"
        for v in [copyOption!,reducedOption!,rememberOption!,autoOption!] {options.addSubview(v)}
        label(updateHint,NSRect(x:14,y:6,width:536,height:14),11,weight:.medium,secondary:true)
        options.addSubview(updateHint)
        label(activity,NSRect(x:18,y:68,width:564,height:16),11,secondary:true);root.addSubview(activity)
        label(installerStatus,NSRect(x:18,y:47,width:564,height:19),12,weight:.medium);root.addSubview(installerStatus)
        installerProgress.frame=NSRect(x:18,y:38,width:564,height:8);installerProgress.style = .bar;installerProgress.minValue=0;installerProgress.maxValue=100;installerProgress.isHidden=true;root.addSubview(installerProgress)
        advancedButton=button("Advanced…",NSRect(x:18,y:6,width:116,height:29),#selector(showAdvanced(_:)),icon:"slider.horizontal.3")
        advancedButton.toolTip="Export a signed IPA with a chosen profile, or install an already-signed IPA"
        installerErrorButton=button("Error…",NSRect(x:142,y:6,width:94,height:29),#selector(showError(_:)),icon:"exclamationmark.circle")
        quickButton=button("Sign & Install",NSRect(x:328,y:6,width:154,height:29),#selector(quickAction(_:)),icon:"arrow.down.to.line");(quickButton as? ManagerActionButton)?.managerStyle = .accent
        installerDone=button("Done",NSRect(x:490,y:6,width:92,height:29),#selector(done(_:)))
        for v in [advancedButton!,installerErrorButton!,quickButton!,installerDone!] {root.addSubview(v)}
    }
    @objc private func openAppleAccount(_ sender:Any?){
        withSigningTeam(force:true){[weak self] team in
            guard let self=self else{return}
            self.signingChoice.select(team)
            self.smartSignReport=nil
            self.status.stringValue="Selected Team "+team.id+" for new installs"
            self.syncControls()
        }
    }
    private func signInAccount(){
        guard !busy else{return}
        accountCanceled=false
        pendingRememberedEmail=nil
        // The private helper matches the email against these known Team IDs.
        // No email, password or token is put on the command line.
        var ids=signingChoice.linked
        if let team=signingChoice.team {ids.removeAll{$0==team};ids.insert(team,at:0)}
        var args=["--auth-provider","auto"]
        for id in ids.prefix(32) {args += ["--account-team",id]}
        run("account-login",arguments:args){[weak self] ok in
            guard let self=self else{return}
            defer {self.pendingRememberedEmail=nil}
            guard ok else{return}
            if self.accountCanceled {self.status.stringValue="Sign-in canceled";return}
            guard self.teams.count==1,let row=self.teams.first else{return}
            self.accountPreferences.rememberEmail(self.pendingRememberedEmail)
            self.signingChoice.select(row,connected:true)
            self.smartSignReport=nil
            self.status.stringValue="Signed in · Team "+row.id
            self.status.toolTip="New installs use this Team. Renewals keep the original Team."
            self.syncControls()
        }
    }
    private func signOutAccount(){
        let ids=signingChoice.linked
        guard !ids.isEmpty else{return}
        let alert=NSAlert();alert.messageText="Sign out on this Mac?"
        alert.informativeText="Remove this Team’s Unimirror session from Keychain. New profiles will require sign-in. Certificates and installed apps stay in place."
        let menu=accountMenu(ids.map{"Team "+$0},selected:ids.firstIndex(where:{$0==signingChoice.team}))
        alert.accessoryView=menu
        alert.addButton(withTitle:"Sign Out").hasDestructiveAction=true
        alert.addButton(withTitle:"Cancel")
        guard alert.runModal() == .alertFirstButtonReturn,ids.indices.contains(menu.indexOfSelectedItem) else{return}
        let id=ids[menu.indexOfSelectedItem]
        run("account-logout",arguments:["--team",id]){[weak self] ok in
            guard let self=self,ok else{return}
            self.signingChoice.forget(id);self.smartSignReport=nil
            if self.signingChoice.linked.isEmpty {self.accountPreferences.rememberEmail(nil)}
            self.status.stringValue="Signed out · Team "+id
            self.syncControls()
        }
    }
    private func accountMenu(_ options:[String],selected:Int?=nil)->NSPopUpButton {
        let picker=NSPopUpButton(frame:NSRect(x:0,y:0,width:460,height:28),pullsDown:false)
        for (index,title) in options.enumerated() {
            picker.addItem(withTitle:String(index+1)+". "+title)
            picker.item(at:index)?.toolTip=title
        }
        if let index=selected,options.indices.contains(index){picker.selectItem(at:index)}
        picker.setAccessibilityLabel("Apple signing account")
        return picker
    }
    private func accountReply(_ event:ManagerEvent)->[String]? {
        let alert=NSAlert()
        let options=event.options ?? []
        switch event.code {
        case "signin":
            alert.messageText="Sign in to Apple Account"
            alert.informativeText="Use your Apple Account to sign apps. Your password and verification code go only to Apple; the verified session is saved in Keychain."
            let width:CGFloat=430
            let box=NSView(frame:NSRect(x:0,y:0,width:width,height:204))
            let emailLabel=NSTextField(labelWithString:"Apple Account")
            emailLabel.frame=NSRect(x:0,y:183,width:width,height:18);emailLabel.font = .systemFont(ofSize:12,weight:.medium)
            let email=NSTextField(frame:NSRect(x:0,y:150,width:width,height:28))
            email.placeholderString="Email address";email.setAccessibilityLabel("Apple Account email")
            email.stringValue=accountPreferences.rememberedEmail
            let passwordLabel=NSTextField(labelWithString:"Password")
            passwordLabel.frame=NSRect(x:0,y:125,width:width,height:18);passwordLabel.font = .systemFont(ofSize:12,weight:.medium)
            let password=NSSecureTextField(frame:NSRect(x:0,y:92,width:width,height:28))
            password.placeholderString="Enter password";password.setAccessibilityLabel("Password")
            let remember=NSButton(checkboxWithTitle:"Remember email on this Mac",target:nil,action:nil)
            remember.frame=NSRect(x:0,y:66,width:width,height:20)
            remember.state=accountPreferences.rememberedEmail.isEmpty ? .off:.on
            let remote=NSButton(checkboxWithTitle:"Allow automatic Remote Anisette",target:nil,action:nil)
            remote.frame=NSRect(x:0,y:42,width:width,height:20)
            remote.state=accountPreferences.allowRemote ? .on:.off
            remote.toolTip="Allows iLoader and SideStore v3 for authentication metadata. No password or verification code is shared with them."
            let note=NSTextField(wrappingLabelWithString:"Remote uses iLoader or SideStore for provisioning metadata and may add a virtual Apple device association. Providers are independent third parties.")
            note.frame=NSRect(x:0,y:2,width:width,height:36)
            note.font = .systemFont(ofSize:10);note.textColor = .secondaryLabelColor
            email.nextKeyView=password;password.nextKeyView=remember
            let fields:[NSView]=[emailLabel,email,passwordLabel,password,remember,remote,note]
            for view in fields {box.addSubview(view)}
            alert.accessoryView=box;alert.window.initialFirstResponder=email.stringValue.isEmpty ? email:password
            alert.addButton(withTitle:"Sign In")
            alert.addButton(withTitle:"Cancel").keyEquivalent="\u{1b}"
            alert.addButton(withTitle:"Advanced…")
            var mode="automatic"
            defer {password.stringValue="";email.stringValue=""}
            while true {
                let response=alert.runModal()
                if response == .alertThirdButtonReturn {
                    let advanced=NSAlert();advanced.messageText="Authentication settings"
                    advanced.informativeText="Automatic chooses an available provider before account verification. Remote Anisette is optional and uses independent servers for provisioning metadata. It can create a virtual device association. Unimirror never retries a rejected Apple login using another provider."
                    let modes=["automatic","local","remote-iloader","remote-sidestore"]
                    let picker=accountMenu(["Automatic (recommended)","Local Anisette · This Mac","Remote v3 · iLoader (ani.iloader.app)","Remote v3 · SideStore (new.ani.sidestore.io)"],selected:modes.firstIndex(of:mode))
                    advanced.accessoryView=picker
                    advanced.addButton(withTitle:"Use Selected")
                    advanced.addButton(withTitle:"Cancel").keyEquivalent="\u{1b}"
                    if advanced.runModal() == .alertFirstButtonReturn,modes.indices.contains(picker.indexOfSelectedItem) {
                        mode=modes[picker.indexOfSelectedItem]
                        remote.isEnabled=mode=="automatic"
                        alert.informativeText=mode=="automatic" ? "Automatic authentication. Your password and verification code go only to Apple; the verified session is saved in Keychain.":"Selected: "+(picker.titleOfSelectedItem ?? mode)+". Your password and verification code go only to Apple."
                    }
                    continue
                }
                guard response == .alertFirstButtonReturn else{return nil}
                let address=email.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
                if address.isEmpty || password.stringValue.isEmpty {
                    alert.messageText="Enter your Apple Account and password";continue
                }
                accountPreferences.setRemote(remote.state == .on)
                pendingRememberedEmail=remember.state == .on ? address:nil
                if remember.state == .off {accountPreferences.rememberEmail(nil)}
                return [address,password.stringValue,AccountSignInPreferences.requestMode(mode,allowRemote:remote.state == .on)]
            }
        case "credentials":
            alert.messageText="Sign in to Apple Developer"
            alert.informativeText="Unimirror uses unofficial Apple services. Your password and verification code are used only to authenticate with Apple. The session and selected Anisette provider for the Team you choose are saved in macOS Keychain."
            let box=NSView(frame:NSRect(x:0,y:0,width:410,height:76))
            let email=NSTextField(frame:NSRect(x:0,y:42,width:410,height:28))
            let password=NSSecureTextField(frame:NSRect(x:0,y:4,width:410,height:28))
            email.placeholderString="Apple Account email";email.setAccessibilityLabel("Apple Account email")
            password.placeholderString="Password";password.setAccessibilityLabel("Password")
            email.nextKeyView=password;box.addSubview(email);box.addSubview(password)
            alert.accessoryView=box;alert.window.initialFirstResponder=email
            alert.addButton(withTitle:"Sign In");alert.addButton(withTitle:"Cancel")
            defer {password.stringValue="";email.stringValue=""}
            while alert.runModal() == .alertFirstButtonReturn {
                let address=email.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
                if !address.isEmpty && !password.stringValue.isEmpty {return [address,password.stringValue]}
                alert.messageText="Enter your Apple Account and password"
            }
            return nil
        case "verification":
            alert.messageText="Two-factor authentication"
            alert.informativeText="Enter the six-digit verification code from your trusted Apple device."
            let field=NSSecureTextField(frame:NSRect(x:0,y:0,width:340,height:42))
            field.font = .monospacedDigitSystemFont(ofSize:22,weight:.medium)
            field.alignment = .center
            field.placeholderString="6-digit code";field.setAccessibilityLabel("Verification code")
            alert.accessoryView=field;alert.window.initialFirstResponder=field
            alert.addButton(withTitle:"Verify");alert.addButton(withTitle:"Cancel")
            defer {field.stringValue=""}
            while alert.runModal() == .alertFirstButtonReturn {
                let code=field.stringValue.filter{!$0.isWhitespace}
                if code.range(of:"^[0-9]{6}$",options:.regularExpression) != nil {return [code]}
                alert.messageText="Enter exactly six digits"
            }
            return nil
        case "team","identity":
            guard !options.isEmpty else{return nil}
            let isTeam=event.code=="team"
            alert.messageText=isTeam ? "Choose Apple Team":"Choose signing key"
            alert.informativeText=isTeam ? "Use a Team you are authorized to manage. This will replace any saved Unimirror session for that Team.":"Choose the Apple Development identity for new installs."
            let picker=accountMenu(options);alert.accessoryView=picker
            alert.addButton(withTitle:isTeam ? "Use Team":"Use Key");alert.addButton(withTitle:"Cancel")
            guard alert.runModal() == .alertFirstButtonReturn,options.indices.contains(picker.indexOfSelectedItem) else{return nil}
            return [String(picker.indexOfSelectedItem)]
        case "create":
            guard options.count==1 else{return nil}
            alert.messageText="Create an Apple Development certificate?"
            alert.informativeText="No local signing key was found for Team "+options[0]+". This uses a certificate slot and adds a new key to Keychain. Existing certificates will not be revoked. To reuse a key from another Mac, cancel and import it first."
            alert.addButton(withTitle:"Create Certificate");alert.addButton(withTitle:"Cancel")
            return alert.runModal() == .alertFirstButtonReturn ? ["0"]:nil
        default:return nil
        }
    }
    @objc private func installerOptionsChanged(_ sender:Any?){syncControls()}
    @objc private func resetBundle(_ sender:Any?){
        guard !busy,let original=ipa?.bundleID else{return}
        guard installerPanel.makeFirstResponder(nil) else{return}
        bundleField.stringValue=original
    }
    private func copyBundle(_ app:ManagerApp,to paste:NSPasteboard = .general){
        paste.clearContents()
        if paste.setString(app.bundleID,forType:.string){status.stringValue="Bundle ID copied";status.toolTip=app.bundleID}
    }
    @objc private func copySelectedBundle(_ sender:Any?){
        guard !busy,let app=selectedApp else{return}
        copyBundle(app)
    }
    private func resolvedBundle(_ target:ManagerRenewalTarget?)->ManagerApp? {
        target?.resolveInstalled(in:apps,deviceID:device?.id,busy:busy)
    }
    @objc private func copyRowBundle(_ sender:ManagerBundleButton){
        guard let app=resolvedBundle(sender.bundleTarget) else{return}
        copyBundle(app)
    }
    private func bundleMenu(_ target:ManagerRenewalTarget)->NSMenu {
        let menu=NSMenu();menu.autoenablesItems=false
        for (title,action,icon) in [("View Bundle ID…",#selector(viewMenuBundle(_:)),"info.circle"),
                                    ("Copy Bundle ID",#selector(copyMenuBundle(_:)),"doc.on.doc")] {
            let item=NSMenuItem(title:title,action:action,keyEquivalent:"")
            item.target=self;item.representedObject=target;item.isEnabled=resolvedBundle(target) != nil
            item.image=NSImage(systemSymbolName:icon,accessibilityDescription:nil)
            menu.addItem(item)
        }
        if let app=resolvedBundle(target),app.canLinkExisting {
            menu.addItem(.separator())
            let link=NSMenuItem(title:app.externalLinked==true ? "Relink Existing IPA…":"Link Existing IPA…",action:#selector(linkMenuIPA(_:)),keyEquivalent:"")
            link.target=self;link.representedObject=target
            link.image=NSImage(systemSymbolName:"link",accessibilityDescription:nil)
            menu.addItem(link)
        }
        if resolvedBundle(target)?.updatePending==true {
            menu.addItem(.separator())
            let review=NSMenuItem(title:"Review Interrupted Update…",action:#selector(reviewInterruptedUpdate(_:)),keyEquivalent:"")
            review.target=self;review.representedObject=target
            review.image=NSImage(systemSymbolName:"exclamationmark.arrow.triangle.2.circlepath",accessibilityDescription:nil)
            menu.addItem(review)
        }
        return menu
    }
    @objc private func reviewInterruptedUpdate(_ sender:NSMenuItem){
        guard !busy,let target=device,let key=sender.representedObject as? ManagerRenewalTarget,
              let app=resolvedBundle(key),app.updatePending==true else{return}
        let alert=NSAlert();alert.messageText="Review Interrupted Update"
        alert.informativeText="\(app.name) · \(app.bundleID)\n\nEnsure the iPhone has finished installing and the app is stable. This checks the current installed version, build and signing identity and reconciles the saved IPA record only. It does not install, remove or downgrade anything. If the result is uncertain, both IPA archives remain saved."
        alert.addButton(withTitle:"Verify Current App");alert.addButton(withTitle:"Cancel")
        guard alert.runModal() == .alertFirstButtonReturn,!busy,device?.id==target.id,resolvedBundle(key)?.updatePending==true else{return}
        run("review-update",arguments:["--device",target.id,"--bundle",app.bundleID,"--approve-provisioning"]){[weak self] ok in
            if ok {self?.refresh(note:"Interrupted update reviewed · no app changed")}
        }
    }
    @objc private func copyMenuBundle(_ sender:NSMenuItem){
        guard let app=resolvedBundle(sender.representedObject as? ManagerRenewalTarget) else{return}
        copyBundle(app)
    }
    private func bundleDetailView(_ app:ManagerApp)->NSScrollView {
        let scroll=NSScrollView(frame:NSRect(x:0,y:0,width:460,height:110))
        scroll.hasVerticalScroller=true;scroll.borderType = .bezelBorder
        let text=NSTextView(frame:NSRect(origin:.zero,size:scroll.contentSize))
        text.isEditable=false;text.isSelectable=true
        text.isHorizontallyResizable=false;text.isVerticallyResizable=true
        text.autoresizingMask=[.width]
        text.textContainer?.widthTracksTextView=true
        text.textContainer?.lineBreakMode = .byCharWrapping
        text.textContainerInset=NSSize(width:8,height:8)
        text.font = .monospacedSystemFont(ofSize:12,weight:.regular)
        text.string=app.bundleID;text.setAccessibilityLabel("Full installed Bundle ID")
        scroll.documentView=text
        return scroll
    }
    @objc private func viewMenuBundle(_ sender:NSMenuItem){
        guard let target=sender.representedObject as? ManagerRenewalTarget,
              let app=resolvedBundle(target) else{return}
        let alert=NSAlert();alert.messageText="Bundle ID"
        alert.informativeText=app.name+" · Version "+app.version+"\nFull identifier of the app installed on your iPhone."
        alert.accessoryView=bundleDetailView(app)
        alert.addButton(withTitle:"Copy ID");alert.addButton(withTitle:"Done")
        if alert.runModal() == .alertFirstButtonReturn,let current=resolvedBundle(target){copyBundle(current)}
    }
    @objc private func showDeviceTools(_ sender:NSButton){
        guard !busy else{return}
        let menu=NSMenu();menu.autoenablesItems=false
        for (title,action,enabled) in [("Camera Roll Files…",#selector(cameraFiles(_:)),device != nil),("Shared Documents of Selected App…",#selector(sharedFiles(_:)),device != nil && selectedApp != nil && performancePane==nil),("Live Device Logs…",#selector(openDeviceLogs(_:)),device != nil),("Signing Doctor…",#selector(signingDoctor(_:)),device != nil),("Operation Diagnostics…",#selector(operationDiagnostics(_:)),true)] {
            let item=NSMenuItem(title:title,action:action,keyEquivalent:"");item.target=self;item.isEnabled=enabled;menu.addItem(item)
        }
        if let app=selectedApp,let target=device,app.canLinkExisting {
            let item=NSMenuItem(title:app.externalLinked==true ? "Relink Existing IPA…":"Link Existing IPA…",action:#selector(linkMenuIPA(_:)),keyEquivalent:"")
            item.target=self;item.representedObject=ManagerRenewalTarget(deviceID:target.id,bundleID:app.bundleID,version:app.version)
            menu.insertItem(item,at:0)
        }
        menu.popUp(positioning:nil,at:NSPoint(x:0,y:sender.bounds.height),in:sender)
    }
    @objc private func signingDoctor(_ sender:Any?){
        guard !busy,let target=device else{return}
        doctorReport=""
        run("signing-doctor",arguments:["--device",target.id]){[weak self] ok in
            guard let self=self,ok else{return}
            let alert=NSAlert();alert.messageText="Signing Doctor";alert.informativeText=self.doctorReport
            alert.addButton(withTitle:"Done");alert.addButton(withTitle:"Apple Accounts…")
            if alert.runModal() == .alertSecondButtonReturn {self.openAppleAccount(nil)}
        }
    }
    @objc private func openRenewalHistory(_ sender:Any?){showRenewalHistory()}
    func showRenewalHistory(recordID:UUID?=nil){
        if historyBrowser==nil {
            historyBrowser=RenewalHistoryBrowser()
            historyBrowser?.onClear={[weak self] in self?.reloadRenewalStatuses()}
        }
        historyBrowser?.show(recordID:recordID)
    }
    private func renewalAppKey(_ app:ManagerApp,deviceID:String)->String {
        SHA256.hash(data:Data((deviceID+"\u{0}"+app.bundleID).utf8)).map{String(format:"%02x",$0)}.joined()
    }
    private func reloadRenewalStatuses(){
        latestRenewals=RenewalHistoryStore.latestByApp(RenewalHistoryStore.load())
        table.reloadData()
    }
    @objc private func openRowRenewalStatus(_ sender:ManagerRenewalStatusButton){
        guard let id=sender.recordID else{return}
        showRenewalHistory(recordID:id)
    }
    @objc private func operationDiagnostics(_ sender:Any?){
        let alert=NSAlert();alert.messageText="Operation diagnostics"
        let summary=operationHistory.isEmpty ? "No operations recorded in this session." : operationHistory.joined(separator:"\n")
        let detail=NSTextView(frame:NSRect(x:0,y:0,width:500,height:240));detail.isEditable=false;detail.isSelectable=true;detail.string=summary;detail.font = .monospacedSystemFont(ofSize:11,weight:.regular)
        let scroll=NSScrollView(frame:detail.frame);scroll.documentView=detail;scroll.hasVerticalScroller=true;alert.accessoryView=scroll
        alert.informativeText="Session action names, elapsed time and result only. No device IDs, account details, app content or file paths."
        alert.addButton(withTitle:"Done");alert.addButton(withTitle:"Copy Report")
        if alert.runModal() == .alertSecondButtonReturn {NSPasteboard.general.clearContents();NSPasteboard.general.setString(summary,forType:.string)}
    }
    @discardableResult func show(in window:NSWindow,installer:Bool=false)->Bool {
        guard !busy,window.attachedSheet==nil else{return false}
        installerMode=installer;parent=window
        if !installer {
            let available=(window.screen ?? NSScreen.main)?.visibleFrame.height ?? ManagerMetricLayout.baseHeight
            panel.setContentSize(NSSize(width:960,height:ManagerMetricLayout.preferredHeight(availableHeight:available)))
        }
        syncControls();window.beginSheet(activeSheet,completionHandler:nil);refresh()
        batteryTimer?.invalidate()
        if !installer {
            let timer=Timer(timeInterval:60,repeats:true){[weak self] _ in DispatchQueue.main.async{self?.pollBattery()}}
            batteryTimer=timer;RunLoop.main.add(timer,forMode:.common)
        }
        return true
    }
    private func syncControls(){
        let appsVisible=performancePane==nil
        refreshButton.isEnabled = !busy;installerRefresh.isEnabled = !busy;chooseButton.isEnabled = !busy;doneButton.isEnabled = !busy;installerDone.isEnabled = !busy
        setupButton.isEnabled = !busy;accountButton.isEnabled = !busy;advancedButton.isEnabled = !busy;drop.allowed = !busy;search.isEnabled = !busy && appsVisible
        for b in [managerErrorButton!,installerErrorButton!] {b.isHidden=lastFailure==nil;b.isEnabled = !busy && lastFailure != nil}
        let protected=ipaURL.map{IPARename.isProtected($0,library:libraryURL)} ?? false
        renameIPAButton.isEnabled = !busy && ipa != nil && ipaURL != nil && !protected
        renameIPAButton.toolTip=protected ? "Managed renewal archive · rename a separate copy":"Rename the selected local IPA file"
        let customize = !busy && ipa != nil && !preparedForManualInstall
        let update=managedUpdateMode
        let extensionRows=ipa?.extensions ?? []
        extensionsButton.isEnabled=customize && (!extensionRows.isEmpty || update)
        let extensionTitle=update && extensionSelection.removed==nil ? "Saved settings":"\(extensionSelection.keptCount(extensionRows))/\(extensionRows.count) kept"
        extensionsButton.title="App Extensions… · "+extensionTitle
        extensionsButton.toolTip="Choose which optional extensions to keep before signing. Only supported directly embedded app extensions can be removed."
        let editMetadata=customize && !update
        for field in [displayNameField,versionField,buildField] where field.isEnabled != editMetadata {field.isEnabled=editMetadata}
        let editBundle=customize && !update && copyOption.state != .on
        if bundleField.isEnabled != editBundle {bundleField.isEnabled=editBundle}
        resetBundleButton.isEnabled=editBundle
        copyOption.isEnabled=customize;rememberOption.isEnabled=customize && !update;reducedOption.isEnabled=customize
        if update {rememberOption.state = .on;autoOption.state = .off}
        if rememberOption.state != .on {autoOption.state = .off}
        autoOption.isEnabled=customize && !update && rememberOption.state == .on
        bundleField.placeholderString=update ? "Choose installed apps…":"Automatic · stable per team"
        if update,bundleField.stringValue==ipa?.bundleID {bundleField.stringValue=""}
        if update,let package=ipa {
            let count=updateCandidates.count
            let ready=updateCandidates.filter{ManagedIPAUpdate.target($0,original:package.bundleID,version:package.version,build:package.buildVersion ?? "") != nil}.count
            updateHint.stringValue="\(count) existing app(s) detected · \(ready) ready · choose update targets below."
            updateHint.textColor=ready>0 ? .systemGreen:.secondaryLabelColor
            updateHint.toolTip="Matches are based on saved original Bundle IDs for this iPhone. Each selected copy keeps its existing identity. Select Install as separate copy only to create a new app."
            bundleField.toolTip="Existing Bundle IDs will be selected in the update dialog."
        }else{
            updateHint.stringValue="Blank fields keep defaults. Changes apply only to a newly signed copy."
            updateHint.textColor = .secondaryLabelColor
            updateHint.toolTip=nil
            bundleField.toolTip="Leave blank for automatic signing, or enter an exact destination Bundle ID. Do not combine with separate copy."
        }
        installerDevice.stringValue=device.map{"\($0.name) · iOS \($0.ios)"} ?? "Connect one trusted iPhone";installerDevice.toolTip=installerDevice.stringValue
        installerTeam.stringValue=signingChoice.label(teams)
        installerTeam.toolTip=signingChoice.selected(teams)?.caption ?? installerTeam.stringValue
        let selected=appsVisible ? selectedApp:nil
        selectedName.stringValue=selected?.name ?? "Select an app";selectedName.toolTip=selected?.name
        selectedBundle.stringValue=selected?.bundleID ?? "Bundle ID —";selectedBundle.toolTip=selected?.bundleID
        selectedVersion.stringValue=selected.map{"Version \($0.version) · \($0.expiryLabel())"} ?? "Version —"
        selectedArchive.stringValue=selected?.renewalLabel ?? "Renewal —"
        selectedArchive.toolTip=selected?.renewalHint
        selectedArchive.textColor=selected?.canRenew==true ? .systemGreen:.secondaryLabelColor
        copyBundleButton.isEnabled = !busy && selected != nil
        deviceToolsButton.isEnabled = !busy && device != nil
        quickButton.isEnabled=canChangeIPA
        smartSignButton.isEnabled=canChangeIPA && !preparedForManualInstall
        quickButton.title=preparedForManualInstall ? "Install Signed":(update ? "Sign & Update…":"Sign & Install")
        quickButton.toolTip=preparedForManualInstall ? "Install the signed copy you just saved":(update ? "Choose existing app copies to update; no new Bundle ID":"Automatically provision, sign and install the selected IPA on this iPhone")
        filter.isEnabled = !busy && appsVisible;libraryButton.isEnabled = !busy && appsVisible
        smartRenewButton.isEnabled = !busy && appsVisible && device != nil && selected != nil
        renewButton.title=selected?.manualButtonTitle ?? "Renew"
        renewButton.isEnabled = !busy && appsVisible && device != nil && selectedApp?.canActOnRenew==true
        renewButton.toolTip=selectedApp?.renewalHint ?? "Select an app with a compatible development profile or saved IPA"
        renewAllButton.isEnabled = !busy && appsVisible && device != nil && !renewableApps.isEmpty
        removeButton.isEnabled = !busy && appsVisible && device != nil && selectedApp != nil
        removeButton.toolTip=selectedApp.map{"Remove \($0.name) (\($0.bundleID)) after confirmation"} ?? "Select an installed app first"
        duplicateButton.isEnabled = !busy && appsVisible && device != nil && selectedApp?.librarySaved==true
        duplicateButton.toolTip=duplicateButton.isEnabled ? "Install a separate copy of the selected saved IPA":"Select an app whose original IPA was saved by Quick Install"
        backupButton.isEnabled = !busy && appsVisible && device != nil && selectedApp != nil
        backupButton.toolTip="Back up or restore the selected app’s shared Documents"
        crashButton.isEnabled = !busy && device != nil
        performanceButton.title=appsVisible ? "Performance Monitor…":"Back to Apps"
        performanceButton.isEnabled = !busy && (!appsVisible || (device != nil && performanceAPI != nil))
        let key=autoSelectionKey
        autoButton.isEnabled = !busy && appsVisible && key != nil && (selectedApp?.canRenew==true || (key.map{Self.autoConsent.contains($0)} ?? false))
        autoButton.state = key.map{Self.autoConsent.contains($0)}==true ? .on:.off
        let last=UserDefaults.standard.string(forKey:Self.resultKey)
        let hours=AutoRenewPolicy.configuredHours
        autoStatus.stringValue="Due within \(hours)h · "+(last ?? "Opt in per app")
        autoStatus.toolTip=autoStatus.stringValue+"\nDevice → Auto Renew Settings…"
        historyButton.isEnabled = !busy && appsVisible
        syncRowRenewButtons()
    }
    private func configureRowRenew(_ button:ManagerRenewButton,app:ManagerApp){
        let active=busy && renewingBundles.contains(app.bundleID)
        button.title=active ? "Renewing…" : app.manualButtonTitle
        button.setAccessibilityLabel((app.needsLink ? "Link Existing IPA: ":(app.canRefreshOnPhone ? "Refresh on iPhone: ":"Renew "))+app.name+" ("+app.bundleID+")")
        button.isEnabled=button.renewalTarget?.resolve(in:visibleApps,deviceID:device?.id,busy:busy) != nil
        button.managerStyle = .primary
        button.toolTip=active ? "Renewal in progress":(busy ? "Another device operation is in progress":app.renewalHint)
    }
    private func configureRowRename(_ button:ManagerRenameButton,app:ManagerApp){
        button.isEnabled = !busy && device != nil && app.librarySaved==true && app.knownExpiry != nil
        button.toolTip=button.isEnabled ? "Rename app on iPhone":"Requires a matching saved IPA and verified development profile"
    }
    private func syncRowRenewButtons(){
        let column=table.column(withIdentifier:NSUserInterfaceItemIdentifier("expiry"))
        guard column>=0 else{return}
        let range=table.rows(in:table.visibleRect)
        guard range.location != NSNotFound,range.length>0,range.location<visibleApps.count else{return}
        for row in range.location..<min(visibleApps.count,NSMaxRange(range)){
            if let cell=table.view(atColumn:column,row:row,makeIfNecessary:false) {
                for case let button as ManagerRenewButton in cell.subviews {configureRowRenew(button,app:visibleApps[row])}
            }
            if let appCell=table.view(atColumn:0,row:row,makeIfNecessary:false) {
                for case let rename as ManagerRenameButton in appCell.subviews {configureRowRename(rename,app:visibleApps[row])}
                for case let bundle as ManagerBundleButton in appCell.subviews {
                    bundle.isEnabled=resolvedBundle(bundle.bundleTarget) != nil
                    if let key=bundle.bundleTarget {bundle.menu=bundleMenu(key);appCell.menu=bundle.menu}
                }
            }
        }
    }
    @objc private func searchChanged(_ sender:Any?){
        // NSSearchField can send both a text-change notification and action.
        // Rebuild the table only once for the same query/filter pair.
        guard lastSearchQuery != search.stringValue || lastSearchFilter != filter.indexOfSelectedItem else{return}
        updateFilteredApps()
    }
    func controlTextDidChange(_ notification:Notification){
        guard let field=notification.object as? NSSearchField,field === search else{return}
        searchChanged(field)
    }
    private func updateFilteredApps(preserveSelection:Bool=true){
        lastSearchQuery=search.stringValue;lastSearchFilter=filter.indexOfSelectedItem
        let previous=preserveSelection ? selectedApp?.bundleID:nil
        table.deselectAll(nil)
        let choice=max(0,filter.indexOfSelectedItem)
        visibleApps=ManagerApp.arranged(apps,query:search.stringValue,filter:choice,sortByExpiry:choice==5)
        countLabel.toolTip="\(apps.filter{$0.knownExpiry != nil}.count) known profiles · \(renewableApps.count) renewable"
        reloadRenewalStatuses()
        if let previous=previous,let row=visibleApps.firstIndex(where:{$0.bundleID==previous}) {
            table.selectRowIndexes(IndexSet(integer:row),byExtendingSelection:false)
        }
        for (card,metric) in zip(metricCards,ManagerMetricSummary.make(apps:apps,connected:device != nil)){card.display(metric)}
        countLabel.stringValue=visibleApps.count==apps.count ? "\(apps.count) apps":"\(visibleApps.count) of \(apps.count) apps"
        emptyList.isHidden = performancePane != nil || !visibleApps.isEmpty
        emptyList.stringValue=device==nil ? "Connect an iPhone to see its apps.":(apps.isEmpty ? "No installed user apps":"No apps match your search")
        syncControls()
    }
    func numberOfRows(in tableView:NSTableView)->Int {tableView === performanceTable ? performanceRows.count:visibleApps.count}
    func tableView(_ tableView:NSTableView,rowViewForRow row:Int)->NSTableRowView? {tableView === table ? ManagerAppRow(frame:.zero):nil}
    func tableView(_ tableView:NSTableView,viewFor tableColumn:NSTableColumn?,row:Int)->NSView? {
        if tableView === performanceTable {return performanceCell(tableColumn,row:row)}
        guard visibleApps.indices.contains(row),let column=tableColumn else{return nil}
        let app=visibleApps[row],width=max(1,column.width)
        let cell=NSTableCellView(frame:NSRect(x:0,y:0,width:width,height:table.rowHeight))
        if column.identifier.rawValue=="expiry" {
            let expiry=NSTextField(labelWithString:app.expiryLabel())
            let textWidth=max(0,width-104)
            label(expiry,NSRect(x:3,y:31,width:textWidth,height:17),12,weight:.medium,secondary:true)
            expiry.autoresizingMask = [.width]
            let detail=NSTextField(labelWithString:"")
            label(detail,NSRect(x:3,y:13,width:textWidth,height:14),10,secondary:true)
            detail.autoresizingMask = [.width]
            if let seconds=app.profileExpiry,expiry.stringValue != "Unknown" {
                let date=Date(timeIntervalSince1970:seconds)
                let remaining=date.timeIntervalSinceNow
                expiry.textColor = remaining<=0 ? .systemRed:(remaining<=3*86400 ? .systemOrange:.systemGreen)
                detail.stringValue=DateFormatter.localizedString(from:date,dateStyle:.short,timeStyle:.none)
                expiry.toolTip="Matching device profile: "+DateFormatter.localizedString(from:date,dateStyle:.medium,timeStyle:.short)+" · Not a signature or revocation check."
            }else{
                expiry.frame.origin.y=20
                expiry.toolTip=app.canRecoverRenewal ? app.renewalHint : "No unambiguous matching device profile available. Store apps, inaccessible profiles and ambiguous matches are not assigned an expiry."
            }
            detail.toolTip=expiry.toolTip;cell.toolTip=expiry.toolTip
            cell.addSubview(expiry);cell.addSubview(detail);cell.textField=expiry
            if app.showsRenew {
                let renew=ManagerRenewButton(frame:NSRect(x:width-94,y:(table.rowHeight-28)/2,width:90,height:28))
                renew.setButtonType(.momentaryPushIn);renew.bezelStyle = .rounded;renew.controlSize = .small
                renew.font = .systemFont(ofSize:11,weight:.semibold)
                renew.image=NSImage(systemSymbolName:"arrow.clockwise",accessibilityDescription:nil)?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize:10,weight:.semibold));renew.imagePosition = .imageLeading
                renew.autoresizingMask = [.minXMargin]
                renew.target=self;renew.action=#selector(renewRow(_:))
                renew.renewalTarget=device.map{ManagerRenewalTarget(deviceID:$0.id,bundleID:app.bundleID,version:app.version)}
                configureRowRenew(renew,app:app)
                cell.addSubview(renew)
            }
            return cell
        }
        if column.identifier.rawValue=="version" {
            let version=NSTextField(labelWithString:app.version)
            label(version,NSRect(x:3,y:20,width:max(0,width-8),height:18),11,secondary:true)
            version.alignment = .right;version.autoresizingMask = [.width];version.toolTip=app.version
            cell.addSubview(version);cell.textField=version;return cell
        }
        let icon=symbol("shippingbox.fill",NSRect(x:6,y:14,width:30,height:30),size:17)
        icon.wantsLayer=true;icon.layer?.cornerRadius=7;icon.layer?.masksToBounds=true
        icon.layer?.backgroundColor=NSColor.systemBlue.withAlphaComponent(0.10).cgColor;icon.contentTintColor = .systemBlue
        if let encoded=app.iconPNG,let data=Data(base64Encoded:encoded),data.count<=131072,let image=NSImage(data:data){icon.image=image;icon.contentTintColor=nil;icon.layer?.backgroundColor=NSColor.clear.cgColor}
        let autoEnabled=device.map{Self.autoConsent.contains(AutoRenewPolicy.key(device:$0.id,bundle:app.bundleID))} ?? false
        let name=NSTextField(labelWithString:app.name)
        let bundle=ManagerBundleButton(frame:NSRect(x:44,y:22,width:max(0,width-82),height:16))
        label(name,NSRect(x:44,y:39,width:max(0,width-82),height:17),12,weight:.semibold)
        bundle.setButtonType(.momentaryChange);bundle.isBordered=false
        bundle.bezelStyle = .regularSquare;bundle.alignment = .left;bundle.imagePosition = .noImage
        bundle.font = .systemFont(ofSize:10)
        let paragraph=NSMutableParagraphStyle();paragraph.alignment = .left;paragraph.lineBreakMode = .byTruncatingTail
        bundle.attributedTitle=NSAttributedString(string:app.bundleID,
            attributes:[.font:NSFont.systemFont(ofSize:10),.foregroundColor:NSColor.controlAccentColor,.paragraphStyle:paragraph])
        bundle.cell?.lineBreakMode = .byTruncatingTail
        bundle.target=self;bundle.action=#selector(copyRowBundle(_:))
        bundle.bundleTarget=device.map{ManagerRenewalTarget(deviceID:$0.id,bundleID:app.bundleID,version:app.version)}
        bundle.isEnabled=resolvedBundle(bundle.bundleTarget) != nil
        bundle.setAccessibilityLabel("Copy Bundle ID: "+app.bundleID)
        name.autoresizingMask = [.width];bundle.autoresizingMask = [.width]
        name.toolTip=app.name;bundle.toolTip=app.bundleID+"\nClick to copy · Right-click to view full ID"
        if let key=bundle.bundleTarget {bundle.menu=bundleMenu(key);cell.menu=bundle.menu}
        cell.addSubview(icon);cell.addSubview(name);cell.addSubview(bundle);cell.textField=name;cell.imageView=icon
        let result=device.flatMap{latestRenewals[renewalAppKey(app,deviceID:$0.id)]}
        let renewalStatus:String
        if app.needsLink {
            renewalStatus="Link IPA · "+(app.renewalReason?.contains("private key")==true ? "Original signing key missing":"Check signing")
        }else if app.canRenewLinked && result==nil {
            renewalStatus="Linked IPA · manual renewal"
        }else if app.canRefreshOnPhone && result==nil {
            renewalStatus="Manual refresh via SideStore"
        }else {
            renewalStatus=RenewalHistoryStore.rowStatus(enrolled:autoEnabled,result:result)
        }
        if app.knownExpiry != nil || app.showsRenew || autoEnabled || result != nil {
            let frame=NSRect(x:44,y:5,width:max(0,width-82),height:16)
            if let result=result,let id=result.id {
                let summary=ManagerRenewalStatusButton(frame:frame)
                summary.title=renewalStatus;summary.isBordered=false;summary.alignment = .left
                summary.font = .systemFont(ofSize:10,weight:.medium);summary.cell?.lineBreakMode = .byTruncatingTail
                summary.contentTintColor=result.outcome == .verified ? .secondaryLabelColor:.systemOrange
                summary.target=self;summary.action=#selector(openRowRenewalStatus(_:));summary.recordID=id
                summary.toolTip=RenewalHistoryStore.detailText(result)
                summary.setAccessibilityLabel(renewalStatus+" for "+app.name+". View renewal details.")
                summary.autoresizingMask = [.width];cell.addSubview(summary)
            }else{
                let summary=NSTextField(labelWithString:renewalStatus)
                label(summary,frame,10,secondary:true);summary.autoresizingMask = [.width]
                summary.setAccessibilityElement(true);summary.setAccessibilityRole(.staticText)
                summary.toolTip=(app.canRefreshOnPhone || app.needsLink || app.canRenewLinked) ? app.renewalHint:"New renewal results will appear here. Older records are in Renewal History."
                cell.addSubview(summary)
            }
        }
        let rename=ManagerRenameButton(frame:NSRect(x:width-32,y:(table.rowHeight-28)/2,width:28,height:28))
        rename.title="";rename.image=NSImage(systemSymbolName:"pencil",accessibilityDescription:nil);rename.imagePosition = .imageOnly
        rename.autoresizingMask=[.minXMargin];rename.managerStyle = .plain
        rename.target=self;rename.action=#selector(renameRow(_:))
        rename.renameTarget=device.map{ManagerRenewalTarget(deviceID:$0.id,bundleID:app.bundleID,version:app.version)}
        rename.setAccessibilityLabel("Rename \(app.name) on iPhone")
        configureRowRename(rename,app:app);cell.addSubview(rename)
        return cell
    }
    func tableViewSelectionDidChange(_ notification:Notification){if notification.object as? NSTableView === table {syncControls()}}
    @objc private func openLibrary(_ sender:Any?) {
        guard !busy else{return}
        let url=libraryURL
        do {
            try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            NSWorkspace.shared.open(url)
        }catch{recordFailure("library",error.localizedDescription)}
    }
    @objc private func renameRow(_ sender:ManagerRenameButton){
        guard !busy,let target=device,let key=sender.renameTarget,key.deviceID==target.id,
              let app=apps.first(where:{$0.bundleID==key.bundleID && $0.version==key.version && $0.librarySaved==true && $0.knownExpiry != nil}) else{return}
        let alert=NSAlert();alert.messageText="Rename App"
        alert.informativeText="Change the name shown on your iPhone. This re-signs and reinstalls the matching saved IPA without uninstalling the current app. The Bundle ID stays the same. Back up important data first."
        let field=NSTextField(string:app.name);field.frame=NSRect(x:0,y:0,width:360,height:25)
        field.setAccessibilityLabel("Display name");alert.accessoryView=field
        alert.addButton(withTitle:"Rename & Install");alert.addButton(withTitle:"Cancel")
        alert.window.initialFirstResponder=field
        guard alert.runModal() == .alertFirstButtonReturn else{return}
        let name=field.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !name.isEmpty,name != app.name else{return}
        if let error=InstallerEdits(name:name,bundle:"",version:"",build:"").error {recordFailure("rename-app",error);return}
        guard device?.id==target.id,!busy else{return}
        run("rename-app",arguments:["--device",target.id,"--bundle",app.bundleID,"--app-version",app.version,"--display-name="+name,"--approve-provisioning"]){[weak self] ok in
            if ok {self?.refresh(note:"App renamed on iPhone")}
        }
    }
    @objc private func renewRow(_ sender:ManagerRenewButton){
        guard let target=device,let app=sender.renewalTarget?.resolve(in:visibleApps,deviceID:target.id,busy:busy) else{return}
        renewManually(app,target:target)
    }
    @objc private func smartRenewSelected(_ sender:Any?){
        guard let current=device,let app=selectedApp else{return}
        scanRenewal(ManagerRenewalTarget(deviceID:current.id,bundleID:app.bundleID,version:app.version))
    }
    private func scanRenewal(_ key:ManagerRenewalTarget,source:URL?=nil,build:String?=nil){
        guard !installerMode,performancePane==nil,resolvedBundle(key) != nil else{return}
        smartRenewalReport=nil
        var arguments=["--device",key.deviceID,"--bundle",key.bundleID,"--app-version="+key.version]
        if let source=source {arguments += ["--path",source.path]}
        if let build=build {arguments.append("--source-build="+build)}
        run("smart-renew",arguments:arguments){[weak self] ok in
            guard let self=self,ok else{return}
            guard let report=self.smartRenewalReport,report.valid(for:key),self.resolvedBundle(key) != nil,
                  let index=self.apps.firstIndex(where:{$0.bundleID==key.bundleID}) else{
                self.status.stringValue="App changed · reload the list and try again";return
            }
            var app=report.app;app.iconPNG=self.apps[index].iconPNG;self.apps[index]=app
            self.updateFilteredApps()
            self.reviewRenewal(report,key:key)
        }
    }
    private func chooseRenewalSource(_ key:ManagerRenewalTarget,build:String){
        guard resolvedBundle(key)?.canLinkExisting==true else{return}
        let picker=NSOpenPanel();picker.allowedFileTypes=["ipa"];picker.allowsMultipleSelection=false
        picker.canChooseDirectories=false;picker.canChooseFiles=true;picker.prompt="Check IPA"
        picker.message="Select a trusted IPA for "+key.bundleID+" · v"+key.version+" · Build "+build
        guard picker.runModal() == .OK,let source=picker.url else{return}
        scanRenewal(key,source:source,build:build)
    }
    @objc private func revealRenewalFile(_ sender:NSButton){
        guard let picker=sender.superview?.subviews.compactMap({$0 as? NSPopUpButton}).first,
              let path=picker.selectedItem?.representedObject as? String else{return}
        let url=URL(fileURLWithPath:path)
        guard SmartRenewalSearch.canReveal(path,home:FileManager.default.homeDirectoryForCurrentUser),
              let values=try? url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey]),
              values.isRegularFile==true,values.isSymbolicLink != true else{NSSound.beep();return}
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func renewalFileRow(_ title:String,paths:[String],in box:NSView,y:CGFloat)->NSPopUpButton {
        let row=NSView(frame:NSRect(x:0,y:y,width:472,height:56));box.addSubview(row)
        let heading=NSTextField(labelWithString:title)
        label(heading,NSRect(x:0,y:36,width:468,height:17),12,weight:.semibold);row.addSubview(heading)
        let picker=NSPopUpButton(frame:NSRect(x:0,y:3,width:338,height:28),pullsDown:false)
        picker.setAccessibilityLabel(title)
        for (index,path) in paths.enumerated() {
            let file=URL(fileURLWithPath:path)
            let caption=String(index+1)+". "+file.lastPathComponent+" · "+file.deletingLastPathComponent().lastPathComponent
            picker.addItem(withTitle:caption)
            picker.item(at:index)?.representedObject=path
            picker.item(at:index)?.toolTip=path
        }
        picker.selectItem(at:0);row.addSubview(picker)
        let reveal=button("Show in Finder",NSRect(x:343,y:3,width:128,height:28),#selector(revealRenewalFile(_:)),icon:"folder")
        reveal.setAccessibilityLabel("Reveal selected file in Finder");row.addSubview(reveal)
        return picker
    }

    private func reviewRenewal(_ report:SmartRenewalReport,key:ManagerRenewalTarget){
        guard let app=resolvedBundle(key),let target=device,report.valid(for:key) else{return}
        let alert=NSAlert()
        alert.messageText="Smart Renew · "+app.name
        var lines=[app.bundleID,"Version "+app.version+" · Build "+report.build]
        if let team=report.team {lines.append("Apple Team "+team)}
        if app.knownExpiry != nil {lines.append("Profile · "+app.expiryLabel())}
        if let status=report.keyStatus {lines.append(status)}
        lines += ["",report.detail]
        let backups=report.search?.backups ?? []
        let matches=report.search?.ipas ?? []
        let omissions=report.omissions ?? []
        let showMatches = !matches.isEmpty && (report.route == .choose || report.route == .blocked || report.route == .found)
        let selectMatch=showMatches && report.route == .choose
        if !backups.isEmpty {
            lines += ["","To try renewing without reinstalling, restore the original key first. Reveal a trusted .p12 in Finder, open it with Keychain Access, then click Check Again. A file name cannot verify a key."]
        }else if report.search?.lookedForBackups==true {
            lines += ["","No .p12 backup was found in the locations checked. If you have the original key on another Mac, restore it in Keychain Access and click Check Again."]
        }
        if report.search?.partial==true {lines.append("Search incomplete. Some locations or files were unavailable or the scan limit was reached.")}
        switch report.route {
        case .found:
            lines += ["",report.path ?? "","Review the renewal separately before installing."]
            if !omissions.isEmpty {lines.append("Omit these extensions from the signing copy to match the installed app. Their features will be unavailable.")}
        case .linked,.cached,.recover:
            lines += ["","Keep the installed app and Bundle ID. A newer profile is required. Back up important data before the iOS upgrade. Data retention is not guaranteed."]
        default:break
        }
        var ipaPicker:NSPopUpButton?
        var height:CGFloat=0
        if !backups.isEmpty {height+=58}
        if showMatches {height+=58}
        if !omissions.isEmpty {height+=82}
        if height>0 {
            let box=NSView(frame:NSRect(x:0,y:0,width:472,height:height))
            var y=height
            if !backups.isEmpty {
                y-=58
                _=renewalFileRow("Unverified .p12 backups (\(backups.count))",paths:backups,in:box,y:y)
            }
            if showMatches {
                y-=58
                ipaPicker=renewalFileRow("Matching IPA files (\(matches.count))",paths:matches,in:box,y:y)
            }
            if !omissions.isEmpty {
                let scroll=NSScrollView(frame:NSRect(x:0,y:0,width:472,height:80))
                let text=NSTextView(frame:NSRect(x:0,y:0,width:450,height:80))
                text.isEditable=false;text.isSelectable=true;text.isVerticallyResizable=true
                text.textContainer?.widthTracksTextView=true;text.string=omissions.joined(separator:"\n")
                scroll.hasVerticalScroller=true;scroll.borderType = .bezelBorder;scroll.documentView=text
                box.addSubview(scroll)
            }
            alert.accessoryView=box
        }
        alert.informativeText=lines.joined(separator:"\n")
        let title=selectMatch ? "Review Selected IPA…":report.actionTitle
        alert.addButton(withTitle:title)
        if report.route != .blocked {alert.addButton(withTitle:"Cancel").keyEquivalent="\u{1b}"}
        if report.route == .found || selectMatch {alert.addButton(withTitle:"Choose Another…")}
        var checkAgain:NSApplication.ModalResponse?
        if report.search != nil {
            checkAgain=NSApplication.ModalResponse(rawValue:NSApplication.ModalResponse.alertFirstButtonReturn.rawValue+alert.buttons.count)
            alert.addButton(withTitle:"Check Again")
        }
        status.stringValue=report.route == .blocked ? "Smart Renew · needs attention":"Smart Renew · "+title
        status.toolTip=report.detail
        let response=alert.runModal()
        guard resolvedBundle(key) != nil else{return}
        if let checkAgain=checkAgain,response==checkAgain {scanRenewal(key,build:report.build);return}
        if (report.route == .found || selectMatch) && response == .alertThirdButtonReturn {
            chooseRenewalSource(key,build:report.build);return
        }
        guard response == .alertFirstButtonReturn else{status.stringValue="Renewal canceled";return}
        if selectMatch {
            guard let path=ipaPicker?.selectedItem?.representedObject as? String,matches.contains(path) else{return}
            scanRenewal(key,source:URL(fileURLWithPath:path),build:report.build);return
        }
        switch report.route {
        case .blocked:return
        case .profile:startRenewal([app],target:target,profileOnlyBuild:report.build)
        case .cached,.linked,.recover:
            startRenewal([app],target:target,linked:report.route == .linked,reviewed:report)
        case .phone:renewManually(app,target:target)
        case .choose:chooseRenewalSource(key,build:report.build)
        case .found:
            guard let path=report.path,let digest=report.digest else{return}
            var args=["--device",key.deviceID,"--bundle",key.bundleID,"--app-version="+key.version,
                      "--source-build="+report.build,"--path",path,"--renewal-sha256",digest]
            if report.omissions?.isEmpty==false {args.append("--omit-linked-extensions")}
            run("link-ipa",arguments:args){[weak self] ok in
                if ok {self?.scanRenewal(key,build:report.build)}
            }
        }
    }
    @objc private func renewSelected(_ sender:Any?){
        guard let app=selectedApp,let target=device else{return}
        renewManually(app,target:target)
    }
    @objc private func linkMenuIPA(_ sender:NSMenuItem){
        guard let key=sender.representedObject as? ManagerRenewalTarget,
              let app=resolvedBundle(key),let target=device,app.canLinkExisting else{return}
        linkExistingIPA(app,target:target)
    }
    private func linkExistingIPA(_ app:ManagerApp,target:ManagerDevice,selectedURL:URL?=nil,requiresOmission:Bool=false){
        guard !busy,device?.id==target.id,app.canLinkExisting else{return}
        let key=ManagerRenewalTarget(deviceID:target.id,bundleID:app.bundleID,version:app.version)
        let url:URL
        if let selectedURL=selectedURL {url=selectedURL}
        else {
            let picker=NSOpenPanel();picker.allowedFileTypes=["ipa"];picker.canChooseFiles=true;picker.canChooseDirectories=false;picker.allowsMultipleSelection=false;picker.prompt="Link IPA"
            guard picker.runModal() == .OK,let chosen=picker.url else{return};url=chosen
        }
        guard resolvedBundle(key)?.canLinkExisting==true else{return}
        let alert=NSAlert();alert.messageText="Link Existing IPA"
        alert.informativeText="\(app.name) · \(app.version)\n\(app.bundleID)\n\nChoose the exact IPA used for this installed version and build. This saves a private copy on your Mac. Linking does not install, renew, recover a private key or change the iPhone. A later manual Renew checks the original Apple Team."
        let omit=NSButton(checkboxWithTitle:"Omit source extensions only if none are installed",target:nil,action:nil)
        omit.frame=NSRect(x:0,y:0,width:390,height:24);alert.accessoryView=omit
        if requiresOmission {alert.informativeText += "\n\nThis IPA contains extensions. The verified external-app route requires you to explicitly omit them to re-sign a copy without changing the installed app's entitlements."}
        alert.addButton(withTitle:"Link IPA");alert.addButton(withTitle:"Cancel")
        guard alert.runModal() == .alertFirstButtonReturn,resolvedBundle(key)?.canLinkExisting==true else{return}
        if requiresOmission && omit.state != .on {status.stringValue="No IPA linked · extension omission not approved";return}
        var arguments=["--device",target.id,"--bundle",app.bundleID,"--app-version="+app.version,"--path",url.path]
        if omit.state == .on {arguments.append("--omit-linked-extensions")}
        run("link-ipa",arguments:arguments){[weak self] ok in
            if ok {self?.refresh(note:"IPA linked · choose Renew to check signing")}
        }
    }
    private func renewManually(_ app:ManagerApp,target:ManagerDevice){
        if app.needsLink {linkExistingIPA(app,target:target);return}
        if app.canRenewLinked {
            let alert=NSAlert();alert.messageText="Renew linked IPA?"
            alert.informativeText="\(app.name) · \(app.bundleID)\n\nUniMirror will require a valid private key for the original Apple Team and a newer Apple profile. If the original key is missing, it may re-sign with another valid key from that same Team only after verifying the existing app identity and entitlements. External apps with installed extensions are not supported by this route.\n\nRequests an iOS upgrade, never uninstall. Data retention is controlled by iOS; back up important data first."
            alert.addButton(withTitle:"Check & Renew");alert.addButton(withTitle:"Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else{return}
            startRenewal([app],target:target,linked:true)
            return
        }
        if app.canRefreshOnPhone {
            let alert=NSAlert()
            alert.messageText="Refresh LiveContainer on \(target.name)?"
            alert.informativeText="""
            Requires LiveContainer + SideStore. Unlock the USB-connected iPhone and connect to Wi-Fi and the SideStore VPN.

            Open SideStore, then tap the days beside LiveContainer in My Apps. Or run your “Refresh IPA” shortcut on iPhone. Check its actions first. Refresh All Apps can renew other SideStore apps too.

            Unimirror will check the profile for up to a minute.
            """
            alert.addButton(withTitle:"Open SideStore")
            alert.addButton(withTitle:"Run Shortcut")
            alert.addButton(withTitle:"Cancel").keyEquivalent="\u{1b}"
            let route:PhoneRefreshRoute
            switch alert.runModal() {
            case .alertFirstButtonReturn:route = .sideStore
            case .alertSecondButtonReturn:route = .shortcut
            default:return
            }
            startRenewal([app],target:target,phoneRoute:route)
            return
        }
        if app.canRecoverRenewal {
            let alert=NSAlert();alert.messageText="Recover renewal for \(app.name)?"
            alert.informativeText="The current expiry is unknown. Check the original saved IPA and key, installed version/build, app identity and available signing metadata. If iOS hides the certificate fingerprint, the original key and matching live entitlements can support a manual upgrade; iOS makes the final signature and upgrade decision. No uninstall or automatic retry. Back up important data first."
            alert.addButton(withTitle:"Renew");alert.addButton(withTitle:"Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else{return}
        }
        startRenewal([app],target:target)
    }
    @objc private func renewAll(_ sender:Any?){confirmRenewal(renewableApps)}
    private func confirmRenewal(_ selection:[ManagerApp]){
        guard !busy,let target=device,!selection.isEmpty,selection.count<=32,selection.allSatisfy(\.canRenew) else{return}
        let alert=NSAlert();alert.messageText="Renew \(selection.count) app(s)?"
        alert.informativeText="iPhone: \(target.name)\n"+selection.map{"\($0.name) · \($0.expiryLabel())"}.joined(separator:"\n")+"\n\nRefresh the matching profile first. If preflight cannot refresh it, use an eligible cached IPA. Only proceed with a newer compatible profile. No uninstall or automatic retry. iOS controls data retention; back up important data first. The batch stops on the first failure."
        alert.addButton(withTitle:"Renew");alert.addButton(withTitle:"Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else{return}
        startRenewal(selection,target:target)
    }
    private func misplacedProfileIPAs()->[URL] {
        let home=FileManager.default.homeDirectoryForCurrentUser
        let fm=FileManager.default
        var result=[URL]()
        for relative in ["Library/Developer/Xcode/UserData/Provisioning Profiles","Library/MobileDevice/Provisioning Profiles"] {
            let root=home.appendingPathComponent(relative,isDirectory:true)
            guard (try? root.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink) != true,
                  let files=try? fm.contentsOfDirectory(at:root,includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey],options:[.skipsHiddenFiles]) else{continue}
            for file in files where file.pathExtension.lowercased()=="ipa" {
                guard let values=try? file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey]),values.isRegularFile==true,values.isSymbolicLink != true else{continue}
                result.append(file)
                if result.count>=32{return result}
            }
        }
        return result
    }
    private enum PhoneRefreshRoute:String {case sideStore="sidestore",shortcut}
    private func startRenewal(_ selection:[ManagerApp],target:ManagerDevice,automatic:Bool=false,repair:Bool=false,automaticHours:Int=24,phoneRoute:PhoneRefreshRoute?=nil,linked:Bool=false,profileOnlyBuild:String?=nil,reviewed:SmartRenewalReport?=nil){
        guard !busy,device?.id==target.id,!selection.isEmpty,selection.count<=32,
              Set(selection.map(\.bundleID)).count==selection.count,
              selection.allSatisfy({chosen in
                  guard let current=apps.first(where:{$0.bundleID==chosen.bundleID && $0.version==chosen.version}) else{return false}
                  if phoneRoute != nil {
                      return !automatic && !repair && selection.count==1 && current.canRefreshOnPhone && current.knownExpiry==chosen.knownExpiry
                  }
                  if linked {return !automatic && !repair && selection.count==1 && current.canRenewLinked}
                  if profileOnlyBuild != nil {return !automatic && !repair && selection.count==1 && current.profileRenewable==true && current.canRenew}
                  return current.canRenew || (!automatic && selection.count==1 && current.canRecoverRenewal)
              }),!automatic || !repair else{return}
        // Normal Renew starts immediately. Folder repair is only offered
        // after the actual provisioning attempt failed; never before cache lookup.
        renewalRepairTarget=nil
        renewingBundles=Set(selection.map(\.bundleID))
        renewalReadbacks.removeAll()
        let action:String
        var arguments=["--device",target.id]
        if linked {
            action="renew-linked"
            arguments += ["--approve-provisioning","--bundle",selection[0].bundleID,"--app-version="+selection[0].version]
        }else if let route=phoneRoute {
            action="refresh-iphone"
            arguments += ["--phone-route",route.rawValue,"--bundle",selection[0].bundleID,"--app-version="+selection[0].version]
        }else{
            action=selection.count==1 ? "renew":"renew-all"
            arguments.append("--approve-provisioning")
            arguments += selection.flatMap{[action=="renew" ? "--bundle":"--renew-bundle",$0.bundleID]}
            if automatic {arguments += ["--auto-renew","--auto-renew-hours",String(automaticHours)]}
            if repair {arguments.append("--repair-profile-folder")}
            if let build=profileOnlyBuild {arguments += ["--profile-only","--app-version="+selection[0].version,"--source-build="+build]}
        }
        if let report=reviewed,let digest=report.digest {
            if !linked {arguments.append("--app-version="+report.app.version)}
            arguments += ["--source-build="+report.build,"--renewal-sha256",digest]
        }
        run(action,arguments:arguments){[weak self] ok in
            guard let self=self else{return}
            self.renewingBundles.removeAll()
            let readbacks=self.renewalReadbacks
            self.renewalReadbacks.removeAll()
            let verified=ok && selection.allSatisfy{readbacks[$0.bundleID] != nil}
            let historyCode=ok && !verified ? "missing_readback":self.lastErrorCode
            let keys=Dictionary(uniqueKeysWithValues:selection.map{($0.bundleID,self.renewalAppKey($0,deviceID:target.id))})
            let history=RenewalHistoryStore.entries(apps:selection,readbacks:readbacks,automatic:automatic,completed:ok,code:historyCode,appKeys:keys)
            RenewalHistoryStore.append(history);self.reloadRenewalStatuses()
            let recordID=selection.count==1 ? history.first?.id:nil
            let auth=self.lastErrorCode=="xcode_account_required" || self.lastErrorCode=="apple_account_required"
            let environmentFailure=["xcode_coredevice_unavailable","xcode_destination_unavailable","xcode_setup_required","xcode_sdk_unavailable"].contains(self.lastErrorCode ?? "")
            let folder=self.lastErrorCode=="profile_folder_repair_required"
            let unchanged=self.lastErrorCode=="profile_not_extended"
            if phoneRoute==nil {
                if auth || environmentFailure || self.lastErrorCode=="account_operation_failed" || self.lastErrorCode=="install_readback_unverified" {self.autoAuthPaused.insert(target.id)}
                if ok && !verified {self.autoAuthPaused.insert(target.id)}
                if verified && !automatic {self.autoAuthPaused.remove(target.id)}
            }
            if automatic {
                let result=auth ? "Auto Renew paused · sign in to Apple Accounts, then Renew manually":(unchanged ? "Auto Renew · Apple returned unchanged expiry":((verified ? "Auto Renew complete: ":"Auto Renew needs attention: ")+selection.map(\.name).joined(separator:", ")))
                UserDefaults.standard.set(result,forKey:Self.resultKey)
            }
            if let notice=RenewalNotice.success(appNames:selection.map(\.name),automatic:automatic,completed:verified,recordID:recordID) {
                self.onRenewalSuccess?(notice)
            }else if let notice=RenewalNotice.failure(appNames:selection.filter{readbacks[$0.bundleID]==nil}.map(\.name),automatic:automatic,code:historyCode,recordID:recordID) {
                self.onRenewalFailure?(notice)
            }
            if ok{self.refresh(note:verified ? "Renewal successful · launch app to confirm":"Renewal finished · verify profile in App Manager",success:verified)}
            else if selection.count==1 && (auth || folder || unchanged || environmentFailure) {
                // Structured preflight failures have not touched this app.
                // Keep its row visible; the helper verifies the device again
                // on the next click. Never retry automatically on sign-in.
                if folder && !automatic && !repair && !linked && profileOnlyBuild==nil && reviewed==nil {self.renewalRepairTarget=(selection,target)}
            }else if phoneRoute != nil {
                self.updateFilteredApps()
            }else{self.invalidateDevice()}
        }
    }
    func checkExpiry(alreadyPairedOnly:Bool,allowRenewal:Bool,
                     completion:@escaping (Bool,[(String,String,Double)],Int,Int,[String],String?)->Void)->Bool {
        guard !busy,!panel.isVisible,!installerPanel.isVisible else{return false}
        backgroundRefresh=true
        let flags=allowRenewal ? (alreadyPairedOnly ? ["--already-paired"] : []) : ["--expiry-only"]
        run("snapshot",arguments:flags){[weak self] ok in
            guard let self=self else{return}
            self.backgroundRefresh=false
            guard ok,let target=self.device else{
                self.invalidateDevice();completion(false,[],0,0,[],self.lastError);return
            }
            let values:[(String,String,Double)]=self.apps.compactMap { app in
                guard let expiry=app.knownExpiry else{return nil}
                return (target.id+":"+app.bundleID,app.name,expiry)
            }
            let consent=Set(Self.autoConsent)
            let enrolled=self.apps.filter{consent.contains(AutoRenewPolicy.key(device:target.id,bundle:$0.bundleID))}
            let hours=AutoRenewPolicy.configuredHours
            let due=enrolled.filter{AutoRenewPolicy.due($0,hours:hours)}
                .sorted{($0.knownExpiry ?? .infinity)<($1.knownExpiry ?? .infinity)}.map(\.name)
            completion(true,values,enrolled.count,enrolled.filter{$0.knownExpiry == nil}.count,due,nil)
            if allowRenewal{self.attemptAutoRenewal()}
        }
        return true
    }
    private func pollBattery(){
        guard panel.isVisible,!busy,performancePane==nil,lastFailure==nil,let target=device else{return}
        run("battery",arguments:["--device",target.id]){[weak self] ok in
            if ok{self?.status.stringValue="Battery updated";self?.attemptAutoRenewal()}else{self?.invalidateDevice()}
        }
    }
    private static var autoConsent:[String] {UserDefaults.standard.stringArray(forKey:autoKey) ?? []}
    private var autoSelectionKey:String? {
        guard let target=device,let app=selectedApp else{return nil}
        return AutoRenewPolicy.key(device:target.id,bundle:app.bundleID)
    }
    @objc private func toggleAutoRenew(_ sender:NSButton){
        guard !busy,let key=autoSelectionKey,let app=selectedApp else{syncControls();return}
        var allowed=Self.autoConsent
        if sender.state == .off {allowed.removeAll{$0==key}}
        else {
            guard app.canRenew else{syncControls();return}
            let alert=NSAlert();alert.messageText="Enable Auto Renew for \(app.name)?"
            alert.informativeText="While Unimirror is running and this trusted iPhone is connected, automatically refresh the development profile (or use a matching cached IPA if necessary) when the known profile has \(AutoRenewPolicy.configuredHours) hours or less remaining. No uninstall. Apple may refuse a new profile. One automatic attempt per expiry; retry manually if it fails. Back up important data. Disable this checkbox to stop future attempts."
            alert.addButton(withTitle:"Enable Auto Renew");alert.addButton(withTitle:"Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else{syncControls();return}
            if !allowed.contains(key){allowed.append(key)}
        }
        UserDefaults.standard.set(allowed,forKey:Self.autoKey);table.reloadData();syncControls()
    }
    private func attemptAutoRenewal(){
        guard !busy,!installerMode,performancePane==nil,autoAllowed(),NSApp.modalWindow==nil,let target=device,!autoAuthPaused.contains(target.id) else{return}
        let allowed=Set(Self.autoConsent)
        let defaults=UserDefaults.standard
        var attempts=defaults.stringArray(forKey:Self.attemptKey) ?? []
        let hours=AutoRenewPolicy.configuredHours
        let due=renewableApps.filter{AutoRenewPolicy.due($0,hours:hours)}.sorted{($0.knownExpiry ?? .infinity)<($1.knownExpiry ?? .infinity)}
        for app in due {
            let key=AutoRenewPolicy.key(device:target.id,bundle:app.bundleID)
            guard allowed.contains(key),let expiry=app.knownExpiry else{continue}
            let token=key+":"+String(expiry)
            guard !attempts.contains(token) else{continue}
            attempts.append(token);defaults.set(Array(attempts.suffix(1024)),forKey:Self.attemptKey)
            startRenewal([app],target:target,automatic:true,automaticHours:hours);return
        }
    }
    @objc private func duplicateSelected(_ sender:Any?){
        guard !busy,let target=device,let app=selectedApp,app.librarySaved==true else{return}
        let alert=NSAlert();alert.messageText="Duplicate \(app.name)?"
        alert.informativeText="Install a separate copy with a new Bundle ID and no data from the original. The original stays installed and unchanged. Apple development app limits and capabilities still apply."
        let base=app.name.unicodeScalars.prefix(50).map{String($0)}.joined().trimmingCharacters(in:.whitespacesAndNewlines)
        let names=Set(apps.map{$0.name.lowercased()})
        var number=2
        while names.contains("\(base) (\(number))".lowercased()){number+=1}
        let field=NSTextField(string:"\(base) (\(number))")
        field.frame=NSRect(x:0,y:0,width:360,height:25);field.setAccessibilityLabel("Copy display name")
        field.placeholderString="Copy display name";alert.accessoryView=field
        alert.addButton(withTitle:"Duplicate & Install");alert.addButton(withTitle:"Cancel")
        alert.window.initialFirstResponder=field
        guard alert.runModal() == .alertFirstButtonReturn,!busy,device?.id==target.id else{return}
        let name=field.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
        let edits=InstallerEdits(name:name,bundle:"",version:"",build:"")
        if let error=edits.error{recordFailure("duplicate",error);return}
        run("duplicate",arguments:["--device",target.id,"--bundle",app.bundleID,"--approve-provisioning"]+edits.signingArguments){[weak self] ok in
            if ok{self?.refresh(note:"Separate copy installed")}else{self?.invalidateDevice()}
        }
    }
    @objc private func backupOptions(_ sender:Any?){
        guard !busy,let target=device,let app=selectedApp else{return}
        let alert=NSAlert();alert.messageText="App Data · \(app.name)"
        alert.informativeText="Backup and restore only the shared Documents exposed by iOS File Sharing (up to 2 GiB). Close the iPhone app before copying. Private databases, Library, Keychain, credentials and app settings may not be accessible. Restore requires the same iPhone, app and version, and refuses existing files."
        alert.addButton(withTitle:"Create Backup…");alert.addButton(withTitle:"Restore Missing Files…");alert.addButton(withTitle:"Cancel")
        let choice=alert.runModal(),args=["--device",target.id,"--bundle",app.bundleID,"--app-version",app.version]
        if choice == .alertFirstButtonReturn {
            let save=NSSavePanel();save.allowedFileTypes=["zip"];save.nameFieldStringValue="\(app.bundleID)-documents-\(UUID().uuidString.prefix(8)).zip";save.message="Choose a new private local backup file."
            guard save.runModal() == .OK,let url=save.url else{return}
            run("backup",arguments:args+["--output",url.path]){[weak self] ok in
                if ok{self?.status.stringValue="Backup saved";NSWorkspace.shared.activateFileViewerSelecting([url])}
            }
        }else if choice == .alertSecondButtonReturn {
            let pick=NSOpenPanel();pick.allowedFileTypes=["zip"];pick.canChooseFiles=true;pick.canChooseDirectories=false;pick.allowsMultipleSelection=false
            guard pick.runModal() == .OK,let url=pick.url else{return}
            let confirm=NSAlert();confirm.messageText="Restore missing Documents?"
            confirm.informativeText="The archive is checked before writing. Existing files will not be intentionally replaced. A transfer interruption can leave a partial restore. The backup must match this exact iPhone, bundle and version."
            confirm.addButton(withTitle:"Restore");confirm.addButton(withTitle:"Cancel")
            guard confirm.runModal() == .alertFirstButtonReturn else{return}
            run("restore",arguments:args+["--path",url.path,"--approve-restore"]){[weak self] ok in if ok{self?.status.stringValue="Restore complete"}}
        }
    }
    private func showTextWindow(title:String,content:String){
        logWindow?.close()
        let w=NSPanel(contentRect:NSRect(x:0,y:0,width:760,height:460),styleMask:[.titled,.closable,.resizable,.utilityWindow],backing:.buffered,defer:false)
        w.title=title;w.isReleasedWhenClosed=false;w.hidesOnDeactivate=false
        let scroll=NSScrollView(frame:NSRect(x:0,y:0,width:760,height:460));scroll.hasVerticalScroller=true;scroll.autoresizingMask=[.width,.height]
        let text=NSTextView(frame:scroll.bounds);text.isEditable=false;text.isSelectable=true;text.font = .monospacedSystemFont(ofSize:12,weight:.regular);text.autoresizingMask=[.width];text.string=content
        scroll.documentView=text;w.contentView=scroll;logWindow=w;logText=text;w.center();w.makeKeyAndOrderFront(nil)
    }
    @objc private func openCrashLogs(_ sender:Any?){
        guard !busy,let target=device else{return}
        remoteFiles=[];remoteMore=false
        run("crash-list",arguments:["--device",target.id]){[weak self] ok in
            guard let self=self,ok,self.device?.id==target.id else{return}
            let entries=self.remoteFiles
            guard !entries.isEmpty else{self.status.stringValue="No accessible crash reports";return}
            let alert=NSAlert();alert.messageText="Crash Logs"
            alert.informativeText="\(entries.count) accessible reports"+(self.remoteMore ? " (bounded list)":"")+". Reports can contain private information. Preview or export locally; nothing is deleted from iPhone."
            let picker=NSPopUpButton(frame:NSRect(x:0,y:0,width:520,height:30),pullsDown:false);picker.addItems(withTitles:entries.map{$0.name+" · "+ByteCountFormatter.string(fromByteCount:$0.size,countStyle:.file)})
            alert.accessoryView=picker;alert.addButton(withTitle:"Preview");alert.addButton(withTitle:"Export…");alert.addButton(withTitle:"Cancel")
            let response=alert.runModal(),index=picker.indexOfSelectedItem
            guard entries.indices.contains(index) else{return}
            let report=entries[index],args=["--device",target.id,"--remote",report.name]
            if response == .alertFirstButtonReturn {
                self.crashPreview=""
                self.run("crash-view",arguments:args){[weak self] ok in if ok,let self=self{self.showTextWindow(title:"Crash report · "+report.name,content:self.crashPreview)}}
            }else if response == .alertSecondButtonReturn {
                let save=NSSavePanel();save.nameFieldStringValue=URL(fileURLWithPath:report.name).lastPathComponent
                guard save.runModal() == .OK,let url=save.url else{return}
                self.run("crash-export",arguments:args+["--output",url.path]){[weak self] ok in if ok{self?.status.stringValue="Crash report exported";NSWorkspace.shared.activateFileViewerSelecting([url])}}
            }
        }
    }
    func setPerformanceConnection(_ api:NativeAPI?){
        if performanceAPI !== api {stopPerformance();performanceAPI=api;syncControls()}
    }
    @objc private func openPerformance(_ sender:Any?){
        guard !busy else{return}
        if performancePane != nil {stopPerformance();return}
        guard let target=device,performanceAPI != nil else{return}
        makePerformancePane()
        samplePerformance(target.id)
        let timer=Timer(timeInterval:5,repeats:true){[weak self] _ in DispatchQueue.main.async{self?.samplePerformance(target.id)}}
        performanceTimer=timer;RunLoop.main.add(timer,forMode:.common)
    }
    private func makePerformancePane(){
        guard let root=panel.contentView,performancePane==nil else{return}
        let pane=ManagerCard(frame:NSRect(x:260,y:64,width:680,height:510))
        let title=NSTextField(labelWithString:"Performance Monitor")
        label(title,NSRect(x:18,y:458,width:390,height:28),21,weight:.semibold);pane.addSubview(title)
        let subtitle=caption("Live iPhone process telemetry · CPU % of one core · RAM footprint",NSRect(x:18,y:437,width:644,height:18),in:pane)
        let back=button("Back to Apps",NSRect(x:528,y:458,width:134,height:30),#selector(backToApps(_:)),icon:"chevron.left")
        pane.addSubview(back)
        for v in [title,subtitle,back] as [NSView] {v.autoresizingMask = [.minYMargin]}
        for (index,item) in [("Top CPU",perfCPU),("Highest RAM",perfRAM),("Processes shown",perfCount)].enumerated() {
            let card=ManagerCard(frame:NSRect(x:18+index*216,y:357,width:212,height:66))
            _ = caption(item.0,NSRect(x:12,y:42,width:188,height:15),in:card)
            label(item.1,NSRect(x:12,y:9,width:188,height:28),20,weight:.semibold);card.addSubview(item.1);pane.addSubview(card)
            item.1.stringValue="—";item.1.toolTip=nil;card.autoresizingMask = [.minYMargin]
        }
        let scroll=NSScrollView(frame:NSRect(x:18,y:54,width:644,height:291))
        scroll.hasVerticalScroller=true;scroll.autohidesScrollers=true;scroll.borderType = .noBorder;scroll.drawsBackground=false
        let list=NSTableView();list.headerView=NSTableHeaderView();list.style = .inset;list.rowHeight=34;list.intercellSpacing=NSSize(width:6,height:2)
        list.usesAlternatingRowBackgroundColors=true;list.backgroundColor = .clear;list.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        for (id,title,width) in [("process","Process",330.0),("pid","PID",74.0),("cpu","CPU",94.0),("ram","RAM",110.0)] {
            let col=NSTableColumn(identifier:NSUserInterfaceItemIdentifier(id));col.title=title;col.width=CGFloat(width);list.addTableColumn(col)
        }
        performanceRows=[];performanceTable=list;list.dataSource=self;list.delegate=self;scroll.documentView=list;pane.addSubview(scroll)
        label(perfStatus,NSRect(x:18,y:17,width:644,height:22),11,secondary:true);perfStatus.stringValue="Waiting for iPhone telemetry…";pane.addSubview(perfStatus)
        pane.autoresizesSubviews=true;scroll.autoresizingMask = [.height]
        pane.setFrameSize(NSSize(width:680,height:510+max(0,root.bounds.height-ManagerMetricLayout.baseHeight)))
        pane.autoresizingMask = [.height]
        appWorkspaceViews.forEach{$0.isHidden=true};root.addSubview(pane);performancePane=pane;syncControls()
    }
    private func performanceCell(_ column:NSTableColumn?,row:Int)->NSView? {
        guard performanceRows.indices.contains(row),let column=column else{return nil}
        let p=performanceRows[row],id=column.identifier.rawValue
        let cell=NSTableCellView(frame:NSRect(x:0,y:0,width:column.width,height:34))
        let content:String
        switch id {
        case "process":content=p.name
        case "pid":content=String(p.pid)
        case "cpu":content=p.cpu.map{String(format:"%.1f%%",$0)} ?? "—"
        default:content=p.memory.map{ByteCountFormatter.string(fromByteCount:$0,countStyle:.memory)} ?? "—"
        }
        let field=NSTextField(labelWithString:content)
        label(field,NSRect(x:6,y:8,width:max(0,column.width-12),height:18),12,weight:id=="process" ? .medium:.regular,secondary:id != "process")
        if id=="cpu",(p.cpu ?? 0)>=80 {field.textColor = .systemOrange}
        if id != "process" {field.alignment = .right}
        field.autoresizingMask=[.width];field.toolTip=content;cell.addSubview(field);cell.textField=field;return cell
    }
    @objc private func backToApps(_ sender:Any?){stopPerformance()}
    private func stopPerformance(){
        performanceEpoch+=1;performanceTimer?.invalidate();performanceTimer=nil;performanceTask?.cancel();performanceTask=nil
        guard let pane=performancePane else{return}
        performancePane=nil;performanceTable=nil;performanceRows=[];pane.removeFromSuperview()
        appWorkspaceViews.forEach{$0.isHidden=false};emptyList.isHidden = !visibleApps.isEmpty;syncControls()
    }
    private func samplePerformance(_ deviceID:String){
        guard panel.isVisible,performancePane != nil,device?.id==deviceID else{stopPerformance();return}
        guard !busy,performanceTask==nil,let api=performanceAPI else{return}
        let epoch=performanceEpoch
        performanceTask=api.send("/native-performance",method:"POST",timeout:22){[weak self] result in DispatchQueue.main.async{
            guard let self=self,self.performanceEpoch==epoch,self.performancePane != nil,self.device?.id==deviceID else{return}
            self.performanceTask=nil
            do {
                let sample=try JSONDecoder().decode(ManagerPerformance.self,from:result.get())
                guard sample.deviceID==deviceID else{throw APIError(message:"Connected iPhone changed")}
                self.performanceRows=sample.processes
                let cpu=sample.processes.filter{$0.cpu != nil}.max{($0.cpu ?? 0)<($1.cpu ?? 0)}
                let ram=sample.processes.filter{$0.memory != nil}.max{($0.memory ?? 0)<($1.memory ?? 0)}
                self.perfCPU.stringValue=cpu?.cpu.map{String(format:"%.1f%%",$0)} ?? "—";self.perfCPU.toolTip=cpu?.name
                self.perfRAM.stringValue=ram?.memory.map{ByteCountFormatter.string(fromByteCount:$0,countStyle:.memory)} ?? "—";self.perfRAM.toolTip=ram?.name
                self.perfCount.stringValue=String(sample.processes.count)
                self.perfStatus.stringValue="Last sample · "+DateFormatter.localizedString(from:Date(),dateStyle:.none,timeStyle:.medium)+" · refresh every 5 seconds"
            }catch{
                self.performanceRows=[];self.perfCPU.stringValue="—";self.perfRAM.stringValue="—";self.perfCount.stringValue="—";self.perfCPU.toolTip=nil;self.perfRAM.toolTip=nil
                self.perfStatus.stringValue="Telemetry unavailable · \(error.localizedDescription)"
            }
            self.perfStatus.toolTip=self.perfStatus.stringValue;self.performanceTable?.reloadData()
        }}
    }
    @objc private func cameraFiles(_ sender:Any?){
        guard let target=device else{return}
        browseFiles(target:target,scope:"photos",bundle:nil,path:"/DCIM")
    }
    @objc private func sharedFiles(_ sender:Any?){
        guard let target=device,let app=selectedApp else{return}
        browseFiles(target:target,scope:"documents",bundle:app.bundleID,path:"/Documents")
    }
    private func browseFiles(target:ManagerDevice,scope:String,bundle:String?,path:String,page:Int=0){
        guard !busy,device?.id==target.id else{return}
        remoteFiles=[];remoteMore=false
        let args=["--device",target.id,"--scope",scope,"--remote",path]+(bundle.map{["--bundle",$0]} ?? [])
        run("file-list",arguments:args+["--page",String(page)]){[weak self] ok in
            guard let self=self,ok,self.device?.id==target.id else{return}
            self.presentFiles(target:target,scope:scope,bundle:bundle,path:path,page:page,args:args)
        }
    }
    private func presentFiles(target:ManagerDevice,scope:String,bundle:String?,path:String,page:Int,args:[String]){
        let entries=remoteFiles,more=remoteMore
        let alert=NSAlert();alert.messageText=scope=="photos" ? "Camera Roll Files":"Shared App Documents"
        alert.informativeText="\(path) · Page \(page+1)\n"+(scope=="photos" ? "Read-only camera-roll access.":"Only documents that iOS exposes for this app. Uploads use a unique filename; no deletion or overwrite.")
        let picker=NSPopUpButton(frame:NSRect(x:0,y:0,width:430,height:30),pullsDown:false)
        picker.addItems(withTitles:entries.map{item in item.directory ? "📁 "+item.name:item.name+" · "+ByteCountFormatter.string(fromByteCount:item.size,countStyle:.file)})
        let previousIndex=page>0 ? picker.numberOfItems:-1
        if page>0{picker.addItem(withTitle:"← Previous page")}
        let nextIndex=more ? picker.numberOfItems:-1
        if more{picker.addItem(withTitle:"Next page →")}
        if picker.numberOfItems==0{picker.addItem(withTitle:"No accessible files");picker.isEnabled=false}
        alert.accessoryView=picker;alert.addButton(withTitle:"Open / Download")
        if scope=="documents"{alert.addButton(withTitle:"Upload…")}
        alert.addButton(withTitle:"Up");alert.addButton(withTitle:"Close")
        let response=alert.runModal(),index=picker.indexOfSelectedItem
        if response == .alertFirstButtonReturn {
            if index==previousIndex && previousIndex>=0{browseFiles(target:target,scope:scope,bundle:bundle,path:path,page:page-1);return}
            if index==nextIndex && nextIndex>=0{browseFiles(target:target,scope:scope,bundle:bundle,path:path,page:page+1);return}
            guard entries.indices.contains(index) else{return}
            let item=entries[index],remote=path+"/"+item.name
            if item.directory{browseFiles(target:target,scope:scope,bundle:bundle,path:remote);return}
            let save=NSSavePanel();save.nameFieldStringValue=item.name;save.message="Choose a new local filename. Existing files will not be replaced."
            guard save.runModal() == .OK,let url=save.url else{return}
            let downloadArgs=["--device",target.id,"--scope",scope,"--remote",remote,"--output",url.path]+(bundle.map{["--bundle",$0]} ?? [])
            run("file-download",arguments:downloadArgs){[weak self] ok in if ok{self?.status.stringValue="Downloaded · "+url.lastPathComponent;NSWorkspace.shared.activateFileViewerSelecting([url])}}
        }else if scope=="documents" && response == .alertSecondButtonReturn {
            let picker=NSOpenPanel();picker.canChooseFiles=true;picker.canChooseDirectories=false;picker.allowsMultipleSelection=false
            picker.message="Upload one file to this shared Documents folder with a unique name."
            guard picker.runModal() == .OK,let url=picker.url else{return}
            run("file-upload",arguments:args+["--path",url.path]){[weak self] ok in if ok{self?.browseFiles(target:target,scope:scope,bundle:bundle,path:path,page:page)}}
        }else if (scope=="photos" && response == .alertSecondButtonReturn) || (scope=="documents" && response == .alertThirdButtonReturn) {
            let root=scope=="photos" ? "/DCIM":"/Documents"
            if path != root,let slash=path.lastIndex(of:"/"){browseFiles(target:target,scope:scope,bundle:bundle,path:String(path[..<slash]))}
        }
    }
    @objc private func openDeviceLogs(_ sender:Any?){
        guard !busy,let target=device else{return}
        let alert=NSAlert();alert.messageText="Live Device Logs"
        alert.informativeText="Capture live iPhone syslog for up to 30 seconds or 600 matching lines. Logs may include private information. They stay in memory; review before sharing."
        let field=NSTextField(frame:NSRect(x:0,y:0,width:390,height:24));field.placeholderString="Optional text filter (e.g. app or process name)"
        alert.accessoryView=field;alert.addButton(withTitle:"Start Capture");alert.addButton(withTitle:"Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else{return}
        logWindow?.close()
        let window=NSPanel(contentRect:NSRect(x:0,y:0,width:740,height:420),styleMask:[.titled,.closable,.resizable,.utilityWindow],backing:.buffered,defer:false)
        window.title="iPhone — Live Logs";window.isReleasedWhenClosed=false;window.isFloatingPanel=true;window.hidesOnDeactivate=false
        let scroll=NSScrollView(frame:NSRect(x:0,y:0,width:740,height:420));scroll.hasVerticalScroller=true;scroll.autoresizingMask=[.width,.height]
        let text=NSTextView(frame:scroll.bounds);text.isEditable=false;text.isSelectable=true;text.font = .monospacedSystemFont(ofSize:11,weight:.regular);text.autoresizingMask=[.width]
        scroll.documentView=text;window.contentView=scroll;window.center();window.orderFrontRegardless()
        logWindow=window;logText=text
        run("logs",arguments:["--device",target.id,"--query",field.stringValue]){[weak self] ok in
            self?.logText?.textStorage?.append(NSAttributedString(string:ok ? "\n— Capture finished —":"\n— Capture interrupted —"))
        }
    }
    @objc private func done(_ sender:Any?){guard !busy else{return};stopPerformance();batteryTimer?.invalidate();batteryTimer=nil;let sheet=activeSheet;parent?.endSheet(sheet);sheet.orderOut(nil);installerMode=false;syncControls()}
    @objc private func refreshAction(_ sender:Any?){refresh()}
    private func refresh(note:String?=nil,success:Bool=false){
        guard !busy else{return}
        stopPerformance();device=nil;apps=[];clearDeviceMetrics();updateFilteredApps(preserveSelection:false);deviceLabel.stringValue="Checking USB…";detailLabel.stringValue="Unlock and trust if prompted."
        run("snapshot",arguments:["--icons"]){[weak self] ok in
            guard let self=self else{return}
            if ok, self.device != nil {
                self.status.stringValue=note.map{$0+" · \(self.apps.count) user apps"} ?? "\(self.apps.count) user apps"
                if success {self.status.textColor = .systemGreen}
                if note==nil && self.installerMode && !self.preparedForManualInstall && self.ipaURL != nil {
                    self.scanSmartSign(showReview:false)
                }
            }
            else{self.invalidateDevice();self.deviceLabel.stringValue="No ready USB device";self.detailLabel.stringValue="Connect one trusted iPhone.";self.detailLabel.toolTip="Connect exactly one unlocked, trusted iPhone."}
        }
    }
    private func showIPAFileName(_ url:URL){
        ipaLabel.stringValue=url.lastPathComponent;ipaLabel.toolTip=url.lastPathComponent+(ipa.map{"\n\($0.name) · Version \($0.version)"} ?? "")
    }
    @objc private func renameIPA(_ sender:Any?){
        guard !busy,let source=ipaURL,ipa != nil,!IPARename.isProtected(source,library:libraryURL) else{return}
        let alert=NSAlert();alert.messageText="Rename IPA";alert.informativeText="Only the local filename changes. The installed app name and signature stay the same."
        let field=NSTextField(string:source.deletingPathExtension().lastPathComponent)
        field.frame=NSRect(x:0,y:0,width:320,height:26);alert.accessoryView=field;alert.addButton(withTitle:"Save");alert.addButton(withTitle:"Cancel")
        alert.window.initialFirstResponder=field
        guard alert.runModal() == .alertFirstButtonReturn,!busy,ipaURL==source else{return}
        do {
            let destination=try IPARename.move(source,to:field.stringValue,library:libraryURL)
            ipaURL=destination;showIPAFileName(destination);lastFailure=nil;status.textColor = .secondaryLabelColor
            status.stringValue=destination==source ? "Filename unchanged":"IPA renamed";status.toolTip=destination.path;syncControls()
        }catch{recordFailure("rename-ipa",error.localizedDescription)}
    }
    @objc private func chooseExtensions(_ sender:Any?){
        guard !busy,!preparedForManualInstall,let package=ipa,let url=ipaURL else{return}
        let rows=package.extensions ?? []
        let update=managedUpdateMode
        guard !rows.isEmpty || update else{return}
        let alert=NSAlert();alert.messageText="App Extensions"
        alert.informativeText="Checked extensions are kept. Uncheck only features you do not need (widgets, share extensions, etc.). Removed extensions will not request their own profiles. The main app and remaining code still require valid signing. Your original IPA is unchanged."
        if update {alert.informativeText += "\n\nApply replaces the extension selection for all chosen update targets. Use Saved Settings preserves each app's previous selection."}
        let width:CGFloat=510,rowHeight:CGFloat=58
        let content=NSView(frame:NSRect(x:0,y:0,width:width-18,height:max(42,CGFloat(rows.count)*rowHeight)))
        let scroll=NSScrollView(frame:NSRect(x:0,y:0,width:width,height:min(content.frame.height,290)))
        scroll.borderType = .bezelBorder;scroll.hasVerticalScroller=true;scroll.autohidesScrollers=true
        let entries=rows.enumerated().map { index,row -> (IPAExtension,NSButton) in
            let y=content.bounds.height-CGFloat(index+1)*rowHeight
            let check=NSButton(checkboxWithTitle:row.name,target:nil,action:nil)
            check.frame=NSRect(x:8,y:y+32,width:width-35,height:21)
            check.font = .systemFont(ofSize:13,weight:.medium)
            check.state=extensionSelection.removed?.contains(row.bundleID)==true ? .off:.on
            check.setAccessibilityLabel("Keep "+row.name+" · "+row.bundleID)
            check.toolTip=row.bundleID
            content.addSubview(check)
            let detail=NSTextField(labelWithString:row.bundleID)
            label(detail,NSRect(x:29,y:y+17,width:width-56,height:15),11,secondary:true)
            detail.toolTip=row.bundleID;content.addSubview(detail)
            if !row.point.isEmpty {
                let point=NSTextField(labelWithString:row.point)
                label(point,NSRect(x:29,y:y+2,width:width-56,height:15),10,secondary:true)
                point.toolTip=row.point;content.addSubview(point)
            }
            return (row,check)
        }
        if rows.isEmpty {
            let empty=NSTextField(labelWithString:"No selectable extensions in this IPA.")
            label(empty,NSRect(x:12,y:12,width:width-45,height:18),12,secondary:true);content.addSubview(empty)
        }
        scroll.documentView=content
        let clip=scroll.contentView
        clip.scroll(to:NSPoint(x:0,y:max(0,content.bounds.height-clip.bounds.height)));scroll.reflectScrolledClipView(clip)
        alert.accessoryView=scroll
        alert.addButton(withTitle:"Apply")
        alert.addButton(withTitle:"Cancel")
        if update {alert.addButton(withTitle:"Use Saved Settings")}
        let result=alert.runModal()
        guard !busy,ipaURL==url,ipa?.bundleID==package.bundleID else{return}
        if result == .alertFirstButtonReturn {
            let removed=entries.filter{$0.1.state != .on}.map{$0.0.bundleID}
            guard removed.count<=64,removed.reduce(0,{$0+$1.utf8.count})<=8192 else{recordFailure("extension-selection","Choose at most 64 extensions with a total of 8192 identifier bytes.");return}
            extensionSelection.removed=Set(removed)
        }else if update,result == .alertThirdButtonReturn{
            extensionSelection=IPAExtensionSelection()
        }else{return}
        syncControls()
    }
    @objc private func chooseIPA(_ sender:Any?){
        guard !busy else{return};let picker=NSOpenPanel();picker.allowedFileTypes=["ipa"];picker.canChooseFiles=true;picker.canChooseDirectories=false;picker.allowsMultipleSelection=false;picker.prompt="Choose IPA"
        if picker.runModal() == .OK,let url=picker.url{inspect(url)}
    }
    private func inspect(_ url:URL,quick:Bool=false){
        guard !busy,url.isFileURL,url.pathExtension.lowercased()=="ipa" else{return}
        preparedForManualInstall=false
        smartSignReport=nil
        extensionSelection=IPAExtensionSelection()
        for field in [displayNameField,bundleField,versionField,buildField]{field.stringValue=""}
        copyOption.state = .off;autoOption.state = .off;reducedOption.state = .off;ipa=nil;ipaURL=nil;ipaLabel.stringValue=url.lastPathComponent;ipaLabel.toolTip=url.lastPathComponent;ipaDetail.stringValue="Reading IPA metadata…";ipaDetail.toolTip=nil
        run("inspect",arguments:["--path",url.path]){[weak self] ok in
            guard let self=self else{return}
            if ok,let metadata=self.ipa {
                self.ipaURL=url;self.developerPackage=metadata.profile;self.showIPAFileName(url)
                self.displayNameField.placeholderString=metadata.name
                self.versionField.placeholderString=metadata.version
                self.buildField.placeholderString=metadata.buildVersion ?? "Keep original build"
                self.bundleField.stringValue=quick || !self.updateCandidates.isEmpty ? "":metadata.bundleID
                self.bundleField.toolTip="Original: "+metadata.bundleID+"\nClear to use an automatic signing ID, or enter an exact destination ID."
                self.status.stringValue="IPA selected · signature not verified"
                self.status.toolTip="Quick Install signs a temporary copy. Use Advanced to install an already-signed IPA or choose a profile manually."
                if self.canChangeIPA {self.scanSmartSign(showReview:quick)}
                else if quick {self.status.stringValue="Refresh iPhone, then Smart Sign"}
            }else{self.ipa=nil;self.ipaDetail.stringValue="Choose a valid IPA archive."}
        }
    }
    @objc private func setupSigning(_ sender:Any?){
        withSigningTeam{[weak self] team in
            guard let self=self else{return}
            let alert=NSAlert();alert.messageText="One-time signing setup"
            alert.informativeText="iPhoneMirror will sign and verify a disposable local executable using the selected Apple Development key. If macOS asks for access, select Always Allow for codesign and this key only. Only respond to macOS Keychain prompts during this test. Keychain may ask again after a key or system change. No IPA will be installed during this test."
            alert.addButton(withTitle:"Test Signing");alert.addButton(withTitle:"Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else{return}
            self.authorizeSigning(team,force:true){[weak self] in
                guard let self=self else{return}
                self.status.stringValue="Signing access test passed"
                self.status.toolTip="Your preferred signing identity is remembered. macOS manages future access; device prompts may still appear."
            }
        }
    }
    private func signingTestNeeded(_ team:ManagerTeam)->Bool {
        signingChoice.needsTest(team)
    }
    private func authorizeSigning(_ team:ManagerTeam,force:Bool=false,completion:@escaping ()->Void){
        guard !busy else{return}
        if !force,!signingTestNeeded(team){completion();return}
        // A prior test is not a permanent Keychain permission. Save only public
        // identity metadata after the actual test succeeds; never save a password.
        signingChoice.invalidateTest()
        run("authorize-signing",arguments:["--team",team.id,"--preferred-identity",team.identity]){[weak self] ok in
            guard let self=self,ok else{return}
            self.signingChoice.select(team,tested:true)
            completion()
        }
    }
    private func withSigningTeam(force:Bool=false,completion:@escaping (ManagerTeam)->Void){
        guard !busy else{return}
        run("teams",arguments:[]){[weak self] ok in
            guard let self=self,ok else{return}
            let choice=self.signingChoice,rows=self.teams
            if !force,let chosen=choice.automatic(rows){completion(chosen);return}
            if rows.isEmpty && choice.linked.isEmpty {self.signInAccount();return}
            let current=choice.selected(rows)
            let alert=NSAlert();alert.messageText="Apple Accounts"
            let picker=self.accountMenu(rows.map{$0.caption+(choice.linked.contains($0.id) ? " · Session saved":" · Local key")},selected:current.flatMap{rows.firstIndex(of:$0)})
            if rows.isEmpty {
                alert.informativeText="No local signing key is available. Sign in to add one or import your original key in Keychain Access."
            }else{
                let note=choice.team != nil && current==nil ? "The previous signing key is unavailable. Choose another explicitly. " : ""
                alert.informativeText=note+"Select a signing key for new installs. A local key alone may need sign-in for a fresh profile. Updates and renewals keep their original Team."
                alert.accessoryView=picker
            }
            alert.addButton(withTitle:rows.isEmpty ? "Sign In…":"Use Account")
            alert.addButton(withTitle:"Cancel").keyEquivalent="\u{1b}"
            if !rows.isEmpty {alert.addButton(withTitle:"Sign In…")}
            if !choice.linked.isEmpty {alert.addButton(withTitle:"Sign Out…")}
            let response=alert.runModal()
            if response == .alertFirstButtonReturn {
                if rows.isEmpty {self.signInAccount()}
                else if rows.indices.contains(picker.indexOfSelectedItem){completion(rows[picker.indexOfSelectedItem])}
            }else if response == .alertThirdButtonReturn && !rows.isEmpty {
                self.signInAccount()
            }else if !choice.linked.isEmpty && response.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue+alert.buttons.count-1 {
                self.signOutAccount()
            }else{self.status.stringValue="Account unchanged"}
        }
    }
    private func chooseManagedUpdate(target:ManagerDevice,package:ManagerIPA,url:URL,onlyBundle:String?=nil){
        let candidates=updateCandidates.filter{onlyBundle==nil || $0.bundleID==onlyBundle}
        guard !candidates.isEmpty else{return}
        let build=package.buildVersion ?? ""
        let alert=NSAlert();alert.messageText="Update existing apps"
        alert.informativeText="\(package.name) · v\(package.version) · Build \(build)\n\(target.name)\n\nChoose the copies to update. Their Bundle IDs, display names and original signing identities are kept. Close the selected iPhone apps and back up important data first. iOS may close an app during its update; the app itself may migrate data."
        let width:CGFloat=500,rowHeight:CGFloat=47
        let scroll=NSScrollView(frame:NSRect(x:0,y:0,width:width,height:min(CGFloat(candidates.count)*rowHeight,282)))
        scroll.hasVerticalScroller=true;scroll.autohidesScrollers=true;scroll.borderType = .bezelBorder
        let content=NSView(frame:NSRect(x:0,y:0,width:width-18,height:CGFloat(candidates.count)*rowHeight))
        let entries=candidates.enumerated().map { index,app -> (ManagerApp,NSButton) in
            let y=content.bounds.height-CGFloat(index+1)*rowHeight
            let eligible=ManagedIPAUpdate.target(app,original:package.bundleID,version:package.version,build:build) != nil
            let button=NSButton(checkboxWithTitle:"\(app.name) · v\(app.version) · Build \(app.updateBuild ?? "—")",target:nil,action:nil)
            button.frame=NSRect(x:8,y:y+22,width:width-35,height:21);button.font = .systemFont(ofSize:12,weight:.medium)
            button.isEnabled=eligible;button.state = eligible && onlyBundle != nil ? .on:.off;button.toolTip=app.bundleID
            button.setAccessibilityLabel("Update \(app.name) · \(app.bundleID)")
            content.addSubview(button)
            let detail=NSTextField(labelWithString:"…\(app.bundleID.suffix(12)) · "+ManagedIPAUpdate.reason(app,version:package.version,build:build))
            label(detail,NSRect(x:29,y:y+4,width:width-56,height:16),10,secondary:true);detail.toolTip=app.bundleID
            content.addSubview(detail)
            return (app,button)
        }
        scroll.documentView=content
        let clip=scroll.contentView
        clip.scroll(to:NSPoint(x:0,y:max(0,content.bounds.height-clip.bounds.height)));scroll.reflectScrolledClipView(clip)
        alert.accessoryView=scroll
        if candidates.contains(where:{$0.updatePending==true}) {
            alert.informativeText += "\n\nInterrupted update? Refresh App Manager, then right-click the pending app and choose Review Interrupted Update."
        }
        let ready=entries.contains{$0.1.isEnabled}
        let extensionEdits=extensionSelection
        alert.informativeText += "\n\n"+(extensionEdits.removed==nil ? "Preserve each app's saved extension settings.":"Apply to every selected copy: "+extensionEdits.summary)
        let reduced=reducedOption.state == .on
        if reduced {alert.informativeText += "\n\nYou enabled reduced capabilities. Unsupported entitlements may be removed; some app features or data access may be affected."}
        if ready {alert.addButton(withTitle:"Sign & Update Selected")}
        alert.addButton(withTitle:ready ? "Cancel":"Done")
        let response=alert.runModal()
        guard ready,response == .alertFirstButtonReturn else{return}
        let selection=entries.filter{$0.1.isEnabled && $0.1.state == .on}.map(\.0)
        guard !selection.isEmpty else{status.stringValue="No apps selected · nothing changed";return}
        guard selection.count<=32 else{recordFailure("update-apps","Choose at most 32 copies per update.");return}
        guard !busy,device?.id==target.id,ipaURL==url,ipa?.bundleID==package.bundleID,ipa?.version==package.version,ipa?.buildVersion==package.buildVersion else{return}
        let selected=selection.compactMap{ManagedIPAUpdate.target($0,original:package.bundleID,version:package.version,build:build)}
        guard selected.count==selection.count,Set(selected.map(\.bundle)).count==selected.count,
              selected.allSatisfy({entry in
                  apps.contains{ManagedIPAUpdate.target($0,original:package.bundleID,version:package.version,build:build)==entry}
              }) else{recordFailure("update-apps","Installed apps changed. Refresh before updating.");return}
        var arguments=["--path",url.path,"--device",target.id,"--bundle",package.bundleID,"--app-version",package.version,"--source-build",build,"--approve-provisioning"]
        if reduced {arguments.append("--allow-reduced")}
        arguments += extensionEdits.arguments
        for entry in selected {
            guard let data=try? JSONEncoder().encode(entry),let encoded=String(data:data,encoding:.utf8) else{
                recordFailure("update-apps","Could not prepare exact update targets.");return
            }
            arguments += ["--update-target",encoded]
        }
        run("update-apps",arguments:arguments){[weak self] ok in
            guard let self=self else{return}
            if ok {self.refresh(note:"Updated \(selected.count) apps · verified version/build")}
            else {self.invalidateDevice()}
        }
    }
    @objc private func smartSignAction(_ sender:Any?){scanSmartSign(showReview:true)}
    private func scanSmartSign(showReview:Bool){
        guard canChangeIPA,!preparedForManualInstall,let target=device,let package=ipa,let url=ipaURL else{return}
        smartSignReport=nil
        activity.stringValue="Smart Sign · checking IPA, device and local signing keys…"
        run("smart-sign",arguments:["--path",url.path,"--device",target.id]){[weak self] ok in
            guard let self=self,ok,let report=self.smartSignReport,self.device?.id==target.id,self.ipaURL==url,
                  report.matches(device:target.id,source:package.bundleID,version:package.version,build:package.buildVersion) else{return}
            let recommendation=report.options.first?.label ?? "No recommendation"
            self.activity.stringValue=report.summary;self.activity.toolTip=report.summary
            self.status.stringValue="Smart Sign: "+recommendation;self.status.toolTip="Open Smart Sign to review all routes. "+report.summary
            if showReview {self.reviewSmartSign(report,target:target,package:package,url:url)}
        }
    }
    private func reviewSmartSign(_ report:SmartSignReport,target:ManagerDevice,package:ManagerIPA,url:URL){
        guard !report.options.isEmpty else{return}
        let alert=NSAlert();alert.messageText="Smart Sign & Renewal"
        alert.informativeText="\(package.name) · \(package.version) (\(report.build))\n"+report.summary+"\n\nRead-only check. Choose a route after reviewing the details. No App IDs, profiles or apps were changed. Apple quota, newer-profile issuance, archive integrity and signing access are still checked when you continue."
        let box=NSView(frame:NSRect(x:0,y:0,width:510,height:270))
        let picker=NSPopUpButton(frame:NSRect(x:0,y:238,width:510,height:28),pullsDown:false)
        for (index,option) in report.options.enumerated() {
            picker.addItem(withTitle:(index==0 ? "Recommended: ":"")+option.label+(option.bundleID.map{" · …"+String($0.suffix(14))} ?? ""))
            picker.item(at:index)?.toolTip=option.bundleID ?? option.detail
        }
        box.addSubview(picker)
        let scroll=NSScrollView(frame:NSRect(x:0,y:0,width:510,height:229));scroll.borderType = .bezelBorder;scroll.hasVerticalScroller=true
        let detail=NSTextView(frame:NSRect(x:0,y:0,width:490,height:229))
        detail.isEditable=false;detail.isSelectable=true;detail.font = .systemFont(ofSize:12)
        detail.textContainerInset=NSSize(width:8,height:8)
        detail.autoresizingMask=[.width];detail.isVerticallyResizable=true
        detail.textContainer?.widthTracksTextView=true
        detail.string=report.options.enumerated().map{index,option in
            let mark=index==0 ? "RECOMMENDED · ":""
            let metadata=[option.bundleID,option.version.map{"v"+$0},option.build.map{"Build "+$0},option.team.map{"Team "+$0}].compactMap{$0}.joined(separator:" · ")
            return mark+option.label+"\n"+(metadata.isEmpty ? "":metadata+"\n")+option.detail
        }.joined(separator:"\n\n")
        scroll.documentView=detail;box.addSubview(scroll);alert.accessoryView=box
        alert.addButton(withTitle:"Continue…");alert.addButton(withTitle:"Close")
        guard alert.runModal() == .alertFirstButtonReturn,report.options.indices.contains(picker.indexOfSelectedItem),
              !busy,device?.id==target.id,ipaURL==url,ipa?.bundleID==package.bundleID,ipa?.version==package.version,ipa?.buildVersion==package.buildVersion else{return}
        let option=report.options[picker.indexOfSelectedItem]
        if option.kind == .blocked {
            let advice=NSAlert();advice.messageText=option.label;advice.informativeText=option.detail;advice.addButton(withTitle:"OK");advice.runModal();return
        }
        if option.kind == .new {
            // A new-copy recommendation must never accidentally overwrite
            // an installed app or reuse a user-entered Bundle ID.
            copyOption.state = .on;bundleField.stringValue="";syncControls()
            quickAction(nil);return
        }
        guard let app=apps.first(where:option.matches) else{status.stringValue="Installed app changed · refresh and scan again";return}
        switch option.kind {
        case .update:
            copyOption.state = .off;syncControls()
            chooseManagedUpdate(target:target,package:package,url:url,onlyBundle:app.bundleID)
        case .link:
            linkExistingIPA(app,target:target,selectedURL:url,requiresOmission:!(package.extensions ?? []).isEmpty)
        case .linked:
            guard app.canRenewLinked else{status.stringValue="Linked renewal changed · scan again";return}
            renewManually(app,target:target)
        case .phone:
            guard app.canRefreshOnPhone else{status.stringValue="Phone refresh changed · scan again";return}
            renewManually(app,target:target)
        case .profile,.cached:
            let confirm=NSAlert();confirm.messageText=option.label+"?"
            confirm.informativeText=option.detail+"\n\n"+app.bundleID+"\nBack up important data. No uninstall or automatic retry."
            confirm.addButton(withTitle:"Renew");confirm.addButton(withTitle:"Cancel")
            guard confirm.runModal() == .alertFirstButtonReturn else{return}
            if option.kind == .profile {
                guard let build=option.build,build != "Unknown" else{return}
                startRenewal([app],target:target,profileOnlyBuild:build)
            }else{startRenewal([app],target:target)}
        case .new,.blocked:break
        }
    }
    @objc private func quickAction(_ sender:Any?){
        if preparedForManualInstall {install(nil);return}
        guard installerPanel.makeFirstResponder(nil) else{return}
        guard canChangeIPA,let target=device,let package=ipa,let url=ipaURL else{return}
        if managedUpdateMode {chooseManagedUpdate(target:target,package:package,url:url);return}
        withSigningTeam{[weak self] team in
            guard let self=self,self.canChangeIPA,self.device?.id==target.id,self.ipaURL==url else{return}
            let edits=self.installerEdits,customName=edits.name
            let extensionEdits=self.extensionSelection
            if let error=edits.error{self.recordFailure("quick-install",error);return}
            if !edits.bundle.isEmpty && self.copyOption.state == .on {self.recordFailure("quick-install","Choose either a custom Bundle ID or an automatically generated separate copy.");return}
            let newCopy=self.copyOption.state == .on,remember=self.rememberOption.state == .on,reduced=self.reducedOption.state == .on,auto=remember && self.autoOption.state == .on
            let alert=NSAlert();alert.messageText="Install \(customName.isEmpty ? package.name:customName)?"
            alert.informativeText="iPhone: \(target.name) · iOS \(target.ios)\nSigning team: \(team.id)\n\nQuick Install may register this iPhone and an App ID with Apple, request a profile, sign a temporary copy, and install it. Each original bundle ID gets its own stable development ID; reinstalling the same app may replace it. Only use IPAs you are authorized to sign. Free Personal Team apps expire after 7 days and are subject to Apple limits."
            if self.signingTestNeeded(team) {
                alert.informativeText += "\n\nFirst-time signing access test: if macOS asks, choose Always Allow for codesign and your selected Apple Development key. iPhoneMirror never stores your password."
            }
            if !edits.bundle.isEmpty {alert.informativeText += "\n\nCustom Bundle ID: \(edits.bundle). An existing app with this identifier may be updated if the original signing identity matches."}
            if !edits.version.isEmpty || !edits.build.isEmpty {alert.informativeText += "\nVersion: \(edits.version.isEmpty ? package.version:edits.version) · Build: \(edits.build.isEmpty ? (package.buildVersion ?? "original"):edits.build)"}
            if newCopy {alert.informativeText += "\n\nInstall as a separate copy with a new Bundle ID and fresh data."}
            if reduced {alert.informativeText += "\n\nUnsupported capabilities may be removed with your approval."}
            if extensionEdits.removed != nil {alert.informativeText += "\n\n"+extensionEdits.summary}
            if auto {alert.informativeText += "\n\nAuto Renew: while Unimirror is running and this trusted iPhone is connected, attempt one renewal per expiry when due within \(AutoRenewPolicy.configuredHours) hours."}
            alert.addButton(withTitle:"Sign & Install");alert.addButton(withTitle:"Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else{return}
            var arguments=["--path",url.path,"--device",target.id,"--bundle",package.bundleID,"--team",team.id,"--preferred-identity",team.identity,"--approve-provisioning"]
            if reduced {arguments.append("--allow-reduced")}
            if remember {arguments.append("--remember")}
            if newCopy {arguments.append("--new-copy")}
            arguments += edits.signingArguments + extensionEdits.arguments
            if !edits.bundle.isEmpty{arguments.append("--new-bundle="+edits.bundle)}
            let approvedArguments=arguments
            self.authorizeSigning(team){[weak self] in
                guard let self=self,self.canChangeIPA,self.device?.id==target.id,self.ipaURL==url else{return}
                self.run("quick-install",arguments:approvedArguments){[weak self] ok in
                    guard let self=self else{return}
                    if ok {
                        if auto,let installed=self.installedBundle {
                            var allowed=Self.autoConsent
                            let key=AutoRenewPolicy.key(device:target.id,bundle:installed)
                            if !allowed.contains(key){allowed.append(key);UserDefaults.standard.set(allowed,forKey:Self.autoKey)}
                        }
                        let note=auto && self.installedBundle==nil ? "Installed · Auto Renew not enrolled; enable in App Manager":"Quick Install complete"
                        self.copyOption.state = .off;self.autoOption.state = .off
                        self.refresh(note:note)
                    }else{self.invalidateDevice()}
                }
            }
        }
    }
    @objc private func showAdvanced(_ sender:Any?){
        guard !busy else{return}
        let menu=NSMenu();menu.autoenablesItems=false
        let signItem=NSMenuItem(title:"Sign IPA with profile…",action:#selector(sign(_:)),keyEquivalent:"")
        signItem.target=self;signItem.isEnabled=canChangeIPA;menu.addItem(signItem)
        let installItem=NSMenuItem(title:"Install already-signed IPA…",action:#selector(install(_:)),keyEquivalent:"")
        installItem.target=self;installItem.isEnabled=canChangeIPA;menu.addItem(installItem)
        menu.addItem(.separator())
        let type=NSMenuItem(title:"Developer package (manual install)",action:#selector(toggleDeveloperPackage(_:)),keyEquivalent:"")
        type.target=self;type.isEnabled=true;type.state=developerPackage ? .on:.off;menu.addItem(type)
        menu.popUp(positioning:nil,at:NSPoint(x:0,y:advancedButton.bounds.height),in:advancedButton)
    }
    @objc private func toggleDeveloperPackage(_ sender:Any?){if !busy {developerPackage.toggle()}}
    @objc private func sign(_ sender:Any?){
        guard !busy,let target=device,let package=ipa,let url=ipaURL else{return}
        let profilePicker=NSOpenPanel();profilePicker.allowedFileTypes=["mobileprovision"];profilePicker.canChooseFiles=true;profilePicker.canChooseDirectories=false;profilePicker.allowsMultipleSelection=false;profilePicker.prompt="Choose Profile"
        profilePicker.message="Choose the iOS development profile issued for this iPhone. Its matching Apple Development private key must be in Keychain."
        let home=FileManager.default.homeDirectoryForCurrentUser
        for relative in ["Library/Developer/Xcode/UserData/Provisioning Profiles","Library/MobileDevice/Provisioning Profiles"] {
            let directory=home.appendingPathComponent(relative,isDirectory:true)
            var isDirectory:ObjCBool=false
            if FileManager.default.fileExists(atPath:directory.path,isDirectory:&isDirectory),isDirectory.boolValue {
                profilePicker.directoryURL=directory;break
            }
        }
        guard profilePicker.runModal() == .OK,let profileURL=profilePicker.url else{return}
        let extensionEdits=extensionSelection
        let alert=NSAlert();alert.messageText="Sign a copy of \(package.name)?"
        alert.informativeText="Use the Apple Development identity matching the selected profile for \(target.name). Enter the exact bundle identifier authorized by the profile. A different identifier creates a separate app and may change access to app data. No Apple Account password is collected. Only unencrypted apps you are authorized to sign are supported."
        if extensionEdits.removed != nil {alert.informativeText += "\n\n"+extensionEdits.summary}
        let accessory=NSView(frame:NSRect(x:0,y:0,width:320,height:66))
        let edits=installerEdits
        if let error=edits.error{recordFailure("sign",error);return}
        let field=NSTextField(string:edits.bundle.isEmpty ? package.bundleID:edits.bundle);field.frame=NSRect(x:0,y:36,width:320,height:24);field.setAccessibilityLabel("Bundle identifier authorized by profile")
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
        arguments += edits.signingArguments + extensionEdits.arguments
        run("sign",arguments:arguments){[weak self] ok in
            guard let self=self else{return}
            if ok,let signed=self.ipa,signed.bundleID==identifier {
                self.ipaURL=output;self.developerPackage=true;self.preparedForManualInstall=true;self.extensionSelection=IPAExtensionSelection();self.showIPAFileName(output)
                self.status.stringValue="Signed copy saved · ready to install"
                self.status.toolTip="The signed IPA was saved locally. iOS still verifies its signature and provisioning."+(reducedApproved ? " Unsupported capabilities may have been removed with your approval.":"")
            }else{
                self.ipa=package;self.ipaURL=url
                self.showIPAFileName(url)
                self.ipaDetail.stringValue="\(package.bundleID) · \(ByteCountFormatter.string(fromByteCount:package.size,countStyle:.file)) · \(package.profile ? "Profile present":"No embedded profile")"
            }
        }
    }
    @objc private func install(_ sender:Any?){
        guard !busy,let target=device,let package=ipa,let url=ipaURL else{return}
        let alert=NSAlert();alert.messageText="Install \(package.name)?"
        alert.informativeText="Install \(package.bundleID) on \(target.name) (\(target.model), iOS \(target.ios)). The original IPA will be uploaded and checked by SHA-256 before iOS receives the install request. It must already have a valid iOS signature and provisioning for this device. Existing app data may be affected if replacing an app."
        if !preparedForManualInstall,extensionSelection.removed?.isEmpty==false {alert.informativeText += "\n\nThis installs the already-signed IPA unchanged. Your extension removal selection only applies when signing a new copy."}
        if !package.profile || !package.resources {
            alert.alertStyle = .warning
            if !package.profile { alert.informativeText += "\n\nNo embedded provisioning profile was found. Developer Mode does not supply a profile or sign the IPA." }
            if !package.resources { alert.informativeText += "\n\nCodeResources was not found. The existing signature may be missing or invalid." }
        }
        alert.addButton(withTitle:"Install");alert.addButton(withTitle:"Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else{return}
        var arguments=["--path",url.path,"--device",target.id,"--bundle",package.bundleID]
        if developerPackage {arguments.append("--developer")}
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
    private func invalidateDevice(){stopPerformance();device=nil;apps=[];clearDeviceMetrics();updateFilteredApps(preserveSelection:false);deviceLabel.stringValue="Refresh required";detailLabel.stringValue="Check iPhone and refresh.";detailLabel.toolTip="Check the iPhone before retrying a change."}
    private func apply(_ event:ManagerEvent){
        switch event.event {
        case "progress":
            if let text=event.text{status.stringValue=text;if installerMode{activity.stringValue=text;activity.toolTip=text}}
            if let value=event.percent,value.isFinite,value>=0,value<=100 {progress.stopAnimation(nil);progress.isIndeterminate=false;progress.doubleValue=value}
        case "snapshot":
            guard let target=event.device,let list=event.apps else{return};device=target;apps=list;receivedResult=true
            deviceLabel.stringValue=target.name;deviceLabel.toolTip=target.name
            detailLabel.stringValue="\(target.model) · iOS \(target.ios)";detailLabel.toolTip=detailLabel.stringValue+" · USB"
            batteryLabel.stringValue=target.battery.map{"\($0)%"+(target.charging.map{$0 ? " · Charging":" · Not charging"} ?? "")} ?? "Unavailable"
            if let free=target.free,let total=target.total {
                let freeText=ByteCountFormatter.string(fromByteCount:free,countStyle:.file),totalText=ByteCountFormatter.string(fromByteCount:total,countStyle:.file)
                storageLabel.stringValue=freeText+" / "+totalText;storageLabel.toolTip="\(freeText) free of \(totalText)"
            }else{storageLabel.stringValue="Unavailable";storageLabel.toolTip=nil}
            modeLabel.stringValue=target.developerMode.map{$0 ? "Enabled":"Disabled"} ?? "Unavailable"
            updateFilteredApps(preserveSelection:false)
        case "smart-renew":
            guard let report=event.smartRenewal,device?.id==report.deviceID else{return}
            smartRenewalReport=report;receivedResult=true
        case "smart-sign":
            guard let report=event.smartSign,let rows=event.apps,device?.id==report.deviceID else{return}
            let icons=Dictionary(uniqueKeysWithValues:apps.compactMap{app in app.iconPNG.map{(app.bundleID,$0)}})
            apps=rows.map{row in var app=row;app.iconPNG=icons[row.bundleID];return app}
            smartSignReport=report;receivedResult=true;updateFilteredApps(preserveSelection:true)
        case "doctor":
            doctorReport=event.text ?? "No diagnostic result";receivedResult=true
        case "crash":
            crashPreview=event.text ?? "";receivedResult=true
        case "files":
            guard let files=event.files else{return};remoteFiles=files;remoteMore=event.more==true;receivedResult=true
        case "log":
            if let text=event.text {logText?.textStorage?.append(NSAttributedString(string:text+"\n"));if let view=logText{view.scrollRangeToVisible(NSRange(location:view.string.utf16.count,length:0))}}
        case "battery":
            receivedResult=true
            batteryLabel.stringValue=event.battery.map{"\($0)%"+(event.charging.map{$0 ? " · Charging":" · Not charging"} ?? "")} ?? "Unavailable"
        case "account-canceled":accountCanceled=true;receivedResult=true
        case "teams":
            guard let list=event.teams else{return};teams=list;receivedResult=true
        case "installed":
            if event.librarySaved==true{installedBundle=event.installedBundle}
        case "renewal-readback":
            if let bundle=event.installedBundle,renewingBundles.contains(bundle),renewalReadbacks[bundle]==nil,
               let evidence=RenewalReadback(previousExpiry:event.previousExpiry,renewedExpiry:event.renewedExpiry) {
                renewalReadbacks[bundle]=evidence
            }
        case "ipa":
            guard let package=event.ipa else{return};ipa=package;receivedResult=true
            ipaLabel.stringValue="\(package.name) · \(package.version)";ipaLabel.toolTip=ipaLabel.stringValue
            ipaDetail.stringValue="\(package.name) · v\(package.version) · Build \(package.buildVersion ?? "—")\n\(package.bundleID) · \(ByteCountFormatter.string(fromByteCount:package.size,countStyle:.file))"
            ipaDetail.toolTip=ipaDetail.stringValue+" · CodeResources \(package.resources ? "present":"not found"). Metadata is not signature verification."
        case "done":receivedDone=true
        case "error":lastError=event.text ?? "Device operation failed.";lastErrorCode=event.code
        default:break
        }
    }
    private func failureTitle(_ action:String)->String {
        switch action {
        case "smart-renew":return "Smart Renew check stopped"
        case "smart-sign":return "Smart Sign check stopped"
        case "quick-install":return "Quick Install failed"
        case "update-apps":return "Update stopped · refresh App Manager"
        case "review-update":return "Interrupted update could not be verified"
        case "link-ipa":return "Could not link existing IPA"
        case "renew-linked":return "Linked IPA renewal stopped"
        case "renew","renew-all":return "IPA renewal stopped"
        case "refresh-iphone":return "LiveContainer refresh not verified"
        case "library":return "IPA library unavailable"
        case "file-list","file-upload","file-download":return "File operation failed"
        case "logs":return "Device log capture failed"
        case "battery":return "Battery update unavailable"
        case "duplicate":return "Duplicate installation failed"
        case "backup","restore":return "App data operation failed"
        case "crash-list","crash-view","crash-export":return "Crash report operation failed"
        case "account-login","account-logout":return "Apple Account operation failed"
        case "teams":return "Signing setup failed"
        case "authorize-signing":return "Signing access test failed"
        case "sign":return "IPA signing failed"
        case "install":return "IPA installation failed"
        case "inspect":return "Could not read IPA"
        case "rename-ipa":return "Could not rename IPA"
        case "rename-app":return "Could not rename app on iPhone"
        case "uninstall":return "Could not remove app"
        default:return "Could not refresh iPhone"
        }
    }
    private func recordFailure(_ action:String,_ message:String,present:Bool=true,code:String?=nil){
        let detail=message.isEmpty ? "No error details were returned. Refresh before retrying.":message
        lastFailure=(action,detail,code)
        let help=ManagerFailureHelp.resolve(action:action,message:detail,code:code)
        status.stringValue=code=="profile_not_extended" ? "No newer profile · expiry unchanged":(code=="xcode_account_required" && (action=="renew" || action=="renew-all") ? "Sign in to Apple Accounts · Renew paused":(help?.title ?? failureTitle(action)))
        status.textColor=code=="profile_not_extended" ? .secondaryLabelColor:.systemRed;status.toolTip=detail
        syncControls()
        if present,action != "snapshot",action != "battery",activeSheet.isVisible {showError(nil)}
    }
    @objc private func showError(_ sender:Any?){
        guard !busy,let failure=lastFailure else{return}
        let alert=NSAlert();alert.alertStyle = .warning;alert.messageText=failureTitle(failure.action)
        let help=ManagerFailureHelp.resolve(action:failure.action,message:failure.message,code:failure.code)
        let auth=failure.code=="xcode_account_required" || failure.code=="apple_account_required"
        let environmentFailure=["xcode_coredevice_unavailable","xcode_destination_unavailable","xcode_setup_required","xcode_sdk_unavailable"].contains(failure.code ?? "")
        let edit=help?.editBundle==true && installerMode && ipa != nil && bundleField.isEnabled
        let repair=failure.code=="profile_folder_repair_required" && renewalRepairTarget != nil && !misplacedProfileIPAs().isEmpty
        if auth {alert.messageText="Sign in to Apple Accounts"}
        else if failure.code=="profile_not_extended" {alert.messageText="Profile expiry unchanged"}
        else if repair {alert.messageText="Repair Xcode profile folder?"}
        else if let help=help {alert.messageText=help.title}
        let detail=NSTextView(frame:NSRect(x:0,y:0,width:516,height:230))
        detail.isEditable=false;detail.isSelectable=true;detail.font = .systemFont(ofSize:12);detail.string=failure.message
        detail.isVerticallyResizable=true;detail.isHorizontallyResizable=false;detail.autoresizingMask=[.width]
        detail.textContainer?.widthTracksTextView=true
        let scroll=NSScrollView(frame:NSRect(x:0,y:0,width:516,height:230))
        scroll.hasVerticalScroller=true;scroll.borderType = .bezelBorder;scroll.documentView=detail
        if auth {
            alert.informativeText=help?.guidance ?? "Sign in to the original Team in Apple Accounts."
            alert.addButton(withTitle:"Apple Accounts…")
        }else if environmentFailure && device != nil {
            alert.informativeText=help?.guidance ?? "Run Signing Doctor to check Xcode and the selected iPhone."
            alert.addButton(withTitle:"Signing Doctor")
        }else if repair {
            let files=misplacedProfileIPAs()
            alert.informativeText="Xcode failed to create a profile. Move valid misplaced IPA files to Recovered IPAs without deleting them or any profiles, then retry?\n\n"+files.prefix(5).map(\.lastPathComponent).joined(separator:"\n")
            alert.addButton(withTitle:"Move & Renew")
        }else{
            alert.informativeText=help?.guidance ?? "Review the original diagnostic below. The exact cause is not yet classified; copy the error for troubleshooting."
            alert.addButton(withTitle:edit ? "Edit Bundle ID":"Done")
        }
        alert.accessoryView=scroll
        alert.addButton(withTitle:"Copy Error")
        if auth || repair || edit || (environmentFailure && device != nil) {alert.addButton(withTitle:"Cancel")}
        let response=alert.runModal()
        if response == .alertFirstButtonReturn {
            if auth {
                signInAccount()
            }else if environmentFailure && device != nil {
                signingDoctor(nil)
            }else if repair,let pending=renewalRepairTarget {
                renewalRepairTarget=nil;startRenewal(pending.apps,target:pending.device,repair:true)
            }else if edit {
                // Focus the field without rewriting the user's installed ID or
                // starting another provisioning request.
                installerPanel.makeFirstResponder(bundleField)
                bundleField.selectText(nil)
            }
        }else if response == .alertSecondButtonReturn {
            let pb=NSPasteboard.general;pb.clearContents()
            if pb.setString(failureTitle(failure.action)+"\n"+(help.map{$0.title+"\n"+$0.guidance+"\n\n"} ?? "")+failure.message,forType:.string){status.stringValue="Error copied to clipboard"}
        }
    }
    private func run(_ action:String,arguments:[String],completion:@escaping (Bool)->Void){
        guard !busy else{return}
        lastFailure=nil;lastErrorCode=nil;renewalRepairTarget=nil;status.textColor = .secondaryLabelColor;status.toolTip=nil;syncControls()
        guard let resources=Bundle.main.resourceURL,let script=Bundle.main.url(forResource:"device_tools",withExtension:"py") else{completion(false);recordFailure(action,"Missing device tools. Reinstall the app.");return}
        let runtime=resources.appendingPathComponent("runtime",isDirectory:true),python=runtime.appendingPathComponent("bin/python3.13")
        let embedded=FileManager.default.isExecutableFile(atPath:python.path)
        var executable=python
        var command=["-I","-B","-u",script.path]
        if !embedded {
            guard let url=Bundle.main.url(forResource:"uv-path",withExtension:"txt"),let raw=try? String(contentsOf:url,encoding:.utf8) else{completion(false);recordFailure(action,"Missing Python runtime. Reinstall the app.");return}
            executable=URL(fileURLWithPath:raw.trimmingCharacters(in:.whitespacesAndNewlines));command=["run","--managed-python","--script",script.path]
        }
        let input=action=="account-login" ? Pipe():nil
        if input != nil && !embedded {
            completion(false);recordFailure(action,"Sign-in requires a full build with the bundled Apple Account client.");return
        }
        command += [action,"--parent",String(ProcessInfo.processInfo.processIdentifier),"--apple-account"]+arguments
        var environment=ProcessInfo.processInfo.environment
        for key in Array(environment.keys) where key.hasPrefix("PYMOBILEDEVICE3_") || key=="PYTHONHOME" || key=="PYTHONPATH" || key=="MIRROR_TOKEN" {environment.removeValue(forKey:key)}
        for name in Array(environment.keys) {
            if ["HTTP_PROXY","HTTPS_PROXY","ALL_PROXY","REQUESTS_CA_BUNDLE","CURL_CA_BUNDLE","SSLKEYLOGFILE","SSL_CERT_FILE","SSL_CERT_DIR","NETRC"].contains(name.uppercased()){environment.removeValue(forKey:name)}
        }
        if embedded {environment["PATH"]=runtime.appendingPathComponent("bin").path+":/usr/bin:/bin:/usr/sbin:/sbin"}
        let home=FileManager.default.homeDirectoryForCurrentUser
        busy=true;receivedResult=false;receivedDone=false;lastError=nil;installedBundle=nil;syncControls()
        status.stringValue="Working…";progress.isHidden=false;progress.isIndeterminate=true;progress.startAnimation(nil)
        let program=executable,argv=command,env=environment,started=ProcessInfo.processInfo.systemUptime
        DispatchQueue.global(qos:.utility).async {[weak self] in
            let p=Process(),pipe=Pipe();p.executableURL=program;p.arguments=argv;p.environment=env;p.currentDirectoryURL=home;p.standardOutput=pipe;p.standardError=FileHandle.nullDevice
            if let input=input {
                p.standardInput=input
                _=fcntl(input.fileHandleForWriting.fileDescriptor,F_SETNOSIGPIPE,1)
            }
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
                            if event.event=="account-prompt",let input=input {
                                // Reply only on an explicitly started login. No secrets in argv,
                                // environment, diagnostic output, defaults or operation history.
                                DispatchQueue.main.sync {[weak self] in
                                    let reply=self?.accountReply(event)
                                    var data=(try? JSONEncoder().encode(reply)) ?? Data("null".utf8)
                                    data.append(10)
                                    if data.count>8192 {data=Data("null\n".utf8)}
                                    do {try input.fileHandleForWriting.write(contentsOf:data)}
                                    catch {try? input.fileHandleForWriting.close()}
                                }
                            }else{
                                DispatchQueue.main.async {[weak self] in self?.apply(event)}
                            }
                        }
                    }
                    if buffer.count>4*1024*1024 {buffer.removeAll()}
                }
                p.waitUntilExit();code=p.terminationStatus
            } catch {code = -1;launchFailure=error.localizedDescription}
            let exitCode=code,launchError=launchFailure
            DispatchQueue.main.async {[weak self] in
                guard let self=self else{return}
                let needsResult=["account-login","inspect","snapshot","sign","teams","smart-sign","smart-renew","signing-doctor","file-list","battery","crash-list","crash-view"].contains(action)
                let ok=exitCode==0 && self.receivedDone && self.lastError==nil && (!needsResult || self.receivedResult)
                if !["snapshot","battery","inspect","teams","smart-sign"].contains(action) {
                    let seconds=ProcessInfo.processInfo.systemUptime-started
                    let result=ok ? "OK" : "Failed ("+(self.lastErrorCode ?? "unclassified")+")"
                    self.operationHistory.append(String(format:"%@ · %.1fs · %@",action,seconds,result))
                    if self.operationHistory.count>80 {self.operationHistory.removeFirst(self.operationHistory.count-80)}
                }
                self.busy=false;self.progress.stopAnimation(nil);self.progress.isHidden=true
                if ok {
                    self.status.stringValue="Complete";self.status.textColor = .secondaryLabelColor
                    completion(true);if self.status.toolTip==nil {self.status.toolTip=self.status.stringValue};self.syncControls()
                } else {
                    let message=self.lastError ?? launchError.map{"Could not start the USB helper: \($0)"} ?? "USB helper exited with status \(exitCode) without a complete result. Check the connected iPhone and refresh before retrying."
                    let failureCode=self.lastErrorCode
                    completion(false);self.recordFailure(action,message,present:!arguments.contains("--auto-renew") && !(action=="renew" && failureCode=="profile_not_extended"),code:failureCode)
                }
            }
        }
    }
    #if MIRROR_UI_TESTS
    func smokeChecks()->[(String,Bool)] {
        var checks=[("manager-no-device-no-install",!quickButton.isEnabled),
         ("smart-renew-offline-disabled",!smartRenewButton.isEnabled),
         ("smart-sign-offline-disabled",!smartSignButton.isEnabled),
         ("manager-no-device-no-sign",!canChangeIPA),
         ("manager-setup-available",setupButton.isEnabled),
         ("manager-advanced-available",advancedButton.isEnabled),
         ("manager-no-device-no-remove",!removeButton.isEnabled),
         ("manager-offline-new-actions-disabled",!duplicateButton.isEnabled && !autoButton.isEnabled && !backupButton.isEnabled && !crashButton.isEnabled && !performanceButton.isEnabled),
         ("manager-offline-no-renew",!renewButton.isEnabled && !renewAllButton.isEnabled && libraryButton.isEnabled),
         ("manager-offline-choose",chooseButton.isEnabled),
         ("manager-offline-refresh",refreshButton.isEnabled),
         ("manager-offline-done",doneButton.isEnabled),
         ("manager-no-error-at-launch",errorButton.isHidden && !errorButton.isEnabled),
         ("manager-empty-list",table.numberOfRows==0 && !emptyList.isHidden),
         ("manager-three-column-list",table.tableColumns.map{$0.identifier.rawValue}==["app","version","expiry"] && table.headerView != nil),
         ("manager-search-present",search.window === panel),
         ("manager-drag-ipa",drop.registeredDraggedTypes.contains(.fileURL)),
         ("manager-device-window",panel.contentView != nil),
         ("installer-account-in-app",accountButton.action == #selector(openAppleAccount(_:)) && accountButton.isEnabled && !ipaDetail.stringValue.contains("Xcode")),
         ("installer-no-file-no-rename",!renameIPAButton.isEnabled),
         ("installer-separated",drop.window === installerPanel && appInfoCard.window === panel && installerPanel !== panel)]
        let accountFixture=accountMenu(["Duplicate name","Duplicate name"],selected:1)
        checks.append(("installer-distinct-accounts",accountFixture.numberOfItems==2 && accountFixture.indexOfSelectedItem==1))
        let searchBox=NSView(frame:NSRect(x:0,y:0,width:472,height:58))
        let paths=["/tmp/A/demo.ipa","/tmp/B/demo.ipa"]
        let sourceMenu=renewalFileRow("Matching IPA files",paths:paths,in:searchBox,y:0)
        sourceMenu.selectItem(at:1)
        checks.append(("smart-renew-distinct-paths",sourceMenu.numberOfItems==2 && (sourceMenu.selectedItem?.representedObject as? String)==paths[1] && sourceMenu.selectedItem?.toolTip==paths[1]))
        let fixtureDate=Date(timeIntervalSince1970:1_800_000_000)
        let historyFixture=[
            RenewalHistoryEntry(id:UUID(),date:fixtureDate,name:"Same App Name",version:"1.0",automatic:true,previousExpiry:nil,newExpiry:nil,outcome:.failed,detail:"Refresh and inspect before retrying."),
            RenewalHistoryEntry(id:UUID(),date:fixtureDate,name:"Same App Name",version:"2.0",automatic:false,previousExpiry:1_800_000_000,newExpiry:1_801_000_000,outcome:.verified,detail:"Launch the app to confirm.")
        ]
        checks += RenewalHistoryBrowser().smokeChecks(historyFixture)
        guard let root=panel.contentView else{return checks+[("manager-layout",false)]}
        root.layoutSubtreeIfNeeded()
        checks.append(("manager-dashboard-size",root.bounds.width>=960 && root.bounds.height>=650))
        checks.append(("manager-history-accessible",historyButton.isEnabled && historyButton.frame.minX>autoStatus.frame.maxX && !historyButton.frame.intersects(libraryButton.frame)))
        let baselineSearch=search.frame,baselineCard=metricCards.first?.frame,baselineTable=table.enclosingScrollView?.frame,baselineDone=doneButton.frame
        panel.setContentSize(NSSize(width:960,height:ManagerMetricLayout.maximumHeight));root.layoutSubtreeIfNeeded()
        let delta=ManagerMetricLayout.maximumHeight-ManagerMetricLayout.baseHeight
        checks.append(("manager-taller-table",baselineTable.map{old in table.enclosingScrollView?.frame == NSRect(x:old.minX,y:old.minY,width:old.width,height:old.height+delta)} ?? false))
        checks.append(("manager-taller-preserves-chrome",search.frame==baselineSearch.offsetBy(dx:0,dy:delta) && metricCards.first?.frame==baselineCard?.offsetBy(dx:0,dy:delta) && doneButton.frame==baselineDone))
        checks.append(("manager-metrics-offline",metricCards.count==3 && metricCards.allSatisfy{$0.displayedValue=="—" && $0.displayedStatus=="Offline"}))
        for appearance in [NSAppearance.Name.aqua,.darkAqua] {
            root.appearance=NSAppearance(named:appearance);root.layoutSubtreeIfNeeded()
            let views:[NSView]=[search,countLabel,filter,appInfoCard,refreshButton!,copyBundleButton!,deviceToolsButton!,renewButton!,smartRenewButton!,renewAllButton!,libraryButton!,duplicateButton!,autoButton!,autoStatus,historyButton!,backupButton!,crashButton!,performanceButton!,removeButton!,doneButton!,status,progress,errorButton]
            checks.append(("manager-\(appearance.rawValue)-controls-fit",views.allSatisfy{root.bounds.contains($0.convert($0.bounds,to:root))}))
            checks.append(("manager-\(appearance.rawValue)-separate-columns",appInfoCard.frame.maxX < search.frame.minX))
            let cards=metricCards.map(\.frame)
            checks.append(("manager-\(appearance.rawValue)-metrics-aligned",cards.count==3 && cards.allSatisfy{root.bounds.contains($0) && $0.size==cards[0].size && $0.minY==cards[0].minY} && zip(cards,cards.dropFirst()).allSatisfy{$0.1.minX-$0.0.maxX==ManagerMetricLayout.gap} && cards.last?.maxX==search.frame.maxX))
            checks.append(("manager-\(appearance.rawValue)-metric-content-fit",metricCards.allSatisfy{$0.contentFits && !$0.frame.intersects(search.frame) && !$0.frame.intersects(filter.frame)}))
            let managerActions=[refreshButton!,copyBundleButton!,deviceToolsButton!,backupButton!,crashButton!,performanceButton!,renewButton!,smartRenewButton!,renewAllButton!,duplicateButton!,libraryButton!,historyButton!,removeButton!,doneButton!]
            checks.append(("manager-\(appearance.rawValue)-centered-actions",managerActions.allSatisfy{$0.alignment == .center && $0.imageHugsTitle}))
            let installerActions=[installerRefresh!,accountButton!,setupButton!,advancedButton!,quickButton!,installerDone!,chooseButton!,renameIPAButton!,extensionsButton!,smartSignButton!]
            checks.append(("installer-\(appearance.rawValue)-centered-actions",installerActions.allSatisfy{$0.alignment == .center && $0.imageHugsTitle}))
            guard let installRoot=installerPanel.contentView else{return checks+[("installer-layout",false)]}
            installRoot.appearance=NSAppearance(named:appearance);installRoot.layoutSubtreeIfNeeded()
            let installerViews:[NSView]=[resetBundleButton!,drop,chooseButton!,quickButton!,setupButton!,advancedButton!,renameIPAButton!,extensionsButton!,installerRefresh!,installerDone!,accountButton!,displayNameField,bundleField,versionField,buildField,copyOption!,rememberOption!,reducedOption!,autoOption!,installerStatus,installerProgress,installerErrorButton!,smartSignButton!]
            checks.append(("installer-\(appearance.rawValue)-controls-fit",installerViews.allSatisfy{installRoot.bounds.contains($0.convert($0.bounds,to:installRoot))}))
            let buttons=[chooseButton!,renameIPAButton!,extensionsButton!]
            checks.append(("manager-\(appearance.rawValue)-quick-buttons-fit",buttons.allSatisfy{drop.bounds.contains($0.convert($0.bounds,to:drop))}))
            checks.append(("manager-\(appearance.rawValue)-quick-buttons-disjoint",buttons.enumerated().allSatisfy{index,button in buttons.dropFirst(index+1).allSatisfy{!button.frame.intersects($0.frame)}}))
        }
        device=ManagerDevice(id:"fixture",name:"Test iPhone",model:"iPhone13,4",ios:"27.2.1",developerMode:true,battery:100,total:256000000000,free:198000000000)
        apps=[ManagerApp(bundleID:"test.a",name:"Authenticator",version:"1",profileExpiry:Date().addingTimeInterval(5*86400+3600).timeIntervalSince1970,librarySaved:true,renewable:true),ManagerApp(bundleID:"test.b",name:"Authenticator",version:"2",profileExpiry:Date().addingTimeInterval(-3600).timeIntervalSince1970,renewable:true,profileRenewable:true,renewalMethod:"profile",renewalReason:"Refresh profile without IPA"),ManagerApp(bundleID:"test.c",name:"Bách Hóa",version:"3")]
        updateFilteredApps(preserveSelection:false)
        checks.append(("manager-metrics-live-counts",metricCards.map(\.displayedValue)==["2","1","2"] && metricCards.map(\.displayedStatus)==["Needs renew","Overdue","Ready"]))
        checks.append(("manager-metrics-live-content-fit",metricCards.allSatisfy{$0.contentFits}))
        let fixtureRecord=RenewalHistoryStore.entries(apps:[apps[0]],readbacks:[:],automatic:true,completed:false,
            code:"xcode_account_required",appKeys:[apps[0].bundleID:renewalAppKey(apps[0],deviceID:"fixture")])[0]
        latestRenewals=RenewalHistoryStore.latestByApp([fixtureRecord])
        let renameCells=(0..<3).compactMap{tableView(table,viewFor:table.tableColumns[0],row:$0) as? NSTableCellView}
        let statusButton=renameCells.first?.subviews.compactMap{$0 as? ManagerRenewalStatusButton}.first
        checks.append(("manager-renewal-status-exact-app",statusButton?.recordID==fixtureRecord.id && renameCells.dropFirst().allSatisfy{!$0.subviews.contains{$0 is ManagerRenewalStatusButton}}))
        checks.append(("manager-renewal-status-actionable",statusButton?.title.contains("Sign in to Apple Accounts")==true && statusButton?.action==#selector(openRowRenewalStatus(_:))))
        checks.append(("manager-renewal-status-fits",statusButton.map{button in
            renameCells.first?.bounds.contains(button.frame)==true && renameCells.first?.subviews.filter{$0 !== button}.allSatisfy{!$0.frame.intersects(button.frame)}==true
        }==true))
        let renameButtons=renameCells.compactMap{$0.subviews.compactMap{$0 as? ManagerRenameButton}.first}
        checks.append(("manager-rename-row-aligned",renameButtons.count==3 && renameButtons.allSatisfy{$0.frame==renameButtons.first?.frame}))
        checks.append(("manager-rename-only-matching-archive",renameButtons.count==3 && renameButtons[0].isEnabled && !renameButtons[1].isEnabled && !renameButtons[2].isEnabled))
        let idButtons=renameCells.compactMap{$0.subviews.compactMap{$0 as? ManagerBundleButton}.first}
        checks.append(("manager-bundle-actions-all-apps",idButtons.count==3 && idButtons.allSatisfy{$0.isEnabled && $0.action==#selector(copyRowBundle(_:)) && $0.menu?.items.map(\.title)==["View Bundle ID…","Copy Bundle ID"]}))
        checks.append(("manager-bundle-layout-no-overlap",idButtons.count==3 && renameButtons.count==3 && zip(idButtons,renameButtons).allSatisfy{!$0.0.frame.intersects($0.1.frame)} && idButtons.allSatisfy{$0.frame==idButtons.first?.frame}))
        table.selectRowIndexes(IndexSet(integer:0),byExtendingSelection:false)
        let other=resolvedBundle(idButtons.last?.bundleTarget)
        checks.append(("manager-bundle-exact-row-not-selection",other?.bundleID=="test.c" && selectedApp?.bundleID=="test.a"))
        let longID="com.iphonemirror.personal."+String(repeating:"a",count:210)
        let longApp=ManagerApp(bundleID:longID,name:"Long ID",version:"1")
        let detailView=bundleDetailView(longApp)
        let detailText=detailView.documentView as? NSTextView
        checks.append(("manager-full-id-view",detailText?.string==longID && detailText?.isSelectable==true && detailText?.isEditable==false))
        let isolatedPaste=NSPasteboard.withUniqueName()
        copyBundle(longApp,to:isolatedPaste)
        checks.append(("manager-full-id-copy",isolatedPaste.string(forType:.string)==longID))
        isolatedPaste.releaseGlobally()
        let expiryColumn=table.tableColumns[2]
        let expiryCell=tableView(table,viewFor:expiryColumn,row:0) as? NSTableCellView
        let expiredCell=tableView(table,viewFor:expiryColumn,row:1) as? NSTableCellView
        let unknownCell=tableView(table,viewFor:expiryColumn,row:2) as? NSTableCellView
        checks.append(("manager-expiry-cells",expiryCell?.textField?.stringValue=="5 days" && expiredCell?.textField?.stringValue=="Expired" && unknownCell?.textField?.stringValue=="Unknown"))
        checks.append(("manager-expiry-details",expiryCell?.toolTip?.contains("Matching device profile:")==true && unknownCell?.toolTip?.contains("No unambiguous")==true))
        let readyRenew=expiryCell?.subviews.compactMap{$0 as? ManagerRenewButton}.first
        let blockedRenew=expiredCell?.subviews.compactMap{$0 as? ManagerRenewButton}.first
        checks.append(("manager-row-renew-eligible",readyRenew?.isEnabled==true && readyRenew?.renewalTarget?.bundleID=="test.a"))
        checks.append(("manager-row-renew-no-archive",blockedRenew?.isEnabled==true && blockedRenew?.toolTip?.contains("without IPA")==true))
        checks.append(("manager-row-renew-primary-style",readyRenew?.managerStyle == .primary && blockedRenew?.managerStyle == .primary))
        checks.append(("manager-clean-list-background",!table.usesAlternatingRowBackgroundColors))
        checks.append(("manager-row-renew-hide-unknown",unknownCell?.subviews.contains{$0 is ManagerRenewButton}==false))
        if let b=readyRenew,let cell=expiryCell,let field=cell.textField {
            checks.append(("manager-row-renew-fit",cell.bounds.contains(b.frame) && !b.frame.intersects(field.frame) && abs(b.frame.midY-cell.bounds.midY)<1))
            checks.append(("manager-row-renew-aligned",blockedRenew?.frame==b.frame))
            checks.append(("manager-row-renew-icon-title-centered",b.alignment == .center && b.imageHugsTitle && blockedRenew?.imageHugsTitle==true))
            busy=true;renewingBundles=["test.a"];configureRowRenew(b,app:apps[0])
            checks.append(("manager-row-renew-busy",!b.isEnabled && b.title=="Renewing…" && b.imageHugsTitle && b.alignment == .center))
            busy=false;renewingBundles.removeAll();configureRowRenew(b,app:apps[0])
            checks.append(("manager-row-renew-restored",b.isEnabled && b.title=="Renew"))
        }else{checks.append(("manager-row-renew-layout",false))}
        table.selectRowIndexes(IndexSet(integer:0),byExtendingSelection:false);syncControls()
        checks.append(("manager-selected-eligible-actions",duplicateButton.isEnabled && autoButton.isEnabled && backupButton.isEnabled && crashButton.isEnabled))
        table.selectRowIndexes(IndexSet(integer:1),byExtendingSelection:false);syncControls()
        checks.append(("smart-renew-without-ipa",smartRenewButton.isEnabled && ipaURL==nil && smartRenewButton.action == #selector(smartRenewSelected(_:))))
        let actions=[renewButton!,smartRenewButton!,renewAllButton!,duplicateButton!,libraryButton!]
        checks.append(("smart-renew-buttons-disjoint",zip(actions,actions.dropFirst()).allSatisfy{$0.0.frame.maxX < $0.1.frame.minX}))
        checks.append(("manager-profile-only-controls",renewButton.isEnabled && autoButton.isEnabled && !duplicateButton.isEnabled && selectedArchive.stringValue.contains("no IPA")))
        let originalProfileApp=apps[1]
        apps[1]=ManagerApp(bundleID:"com.kdt.livecontainer.TESTTEAM01",name:"LiveContainer",version:"3.8.0",profileExpiry:Date().timeIntervalSince1970+86400,renewalMethod:"iphone")
        updateFilteredApps(preserveSelection:false)
        table.selectRowIndexes(IndexSet(integer:1),byExtendingSelection:false);syncControls()
        checks.append(("manager-phone-refresh-manual-only",renewButton.title=="Refresh…" && renewButton.isEnabled && !autoButton.isEnabled && selectedArchive.stringValue.contains("SideStore") && renewableApps.count==1))
        apps[1]=ManagerApp(bundleID:"test.b",name:"External",version:"1",profileExpiry:Date().timeIntervalSince1970+86400,canLinkIPA:true)
        updateFilteredApps(preserveSelection:false)
        table.selectRowIndexes(IndexSet(integer:1),byExtendingSelection:false);syncControls()
        if let target=device {
            let menu=bundleMenu(ManagerRenewalTarget(deviceID:target.id,bundleID:apps[1].bundleID,version:apps[1].version))
            checks.append(("manager-link-existing-action",renewButton.title=="Link IPA…" && renewButton.isEnabled && !autoButton.isEnabled && !duplicateButton.isEnabled && menu.items.contains{$0.title=="Link Existing IPA…"}))
        }else{checks.append(("manager-link-existing-action",false))}
        apps[1].externalLinked=true;apps[1].linkedRenewal=true
        updateFilteredApps(preserveSelection:false)
        table.selectRowIndexes(IndexSet(integer:1),byExtendingSelection:false);syncControls()
        checks.append(("manager-linked-manual-only",renewButton.title=="Renew…" && renewButton.isEnabled && !autoButton.isEnabled && renewableApps.count==1))
        apps[1]=originalProfileApp;updateFilteredApps(preserveSelection:false)
        table.selectRowIndexes(IndexSet(integer:1),byExtendingSelection:false);syncControls()
        search.stringValue="test.b";updateFilteredApps()
        checks.append(("manager-filter-keeps-selected-bundle",visibleApps.count==1 && table.selectedRow==0 && selectedApp?.bundleID=="test.b" && removeButton.isEnabled))
        search.stringValue="bach";updateFilteredApps()
        checks.append(("manager-filter-clears-hidden-selection",visibleApps.count==1 && selectedApp==nil && !removeButton.isEnabled))
        search.stringValue="not-found";updateFilteredApps()
        checks.append(("manager-filter-empty-state",table.numberOfRows==0 && !emptyList.isHidden && !removeButton.isEnabled))
        search.stringValue="";updateFilteredApps()
        checks.append(("manager-filter-restores-all",table.numberOfRows==3 && emptyList.isHidden))
        filter.selectItem(at:3);updateFilteredApps();checks.append(("manager-expired-filter",visibleApps.map{$0.bundleID}==["test.b"]))
        filter.selectItem(at:5);updateFilteredApps();checks.append(("manager-expiry-sort",visibleApps.map{$0.bundleID}==["test.b","test.a","test.c"]))
        filter.selectItem(at:0);updateFilteredApps()
        makePerformancePane()
        if let pane=performancePane {
            checks.append(("manager-performance-integrated",pane.superview === root && root.bounds.contains(pane.frame) && appWorkspaceViews.allSatisfy{$0.isHidden}))
            checks.append(("manager-performance-actions-locked",!smartRenewButton.isEnabled && !autoButton.isEnabled && !renewButton.isEnabled && !duplicateButton.isEnabled && !removeButton.isEnabled && !backupButton.isEnabled))
            performanceRows=[ManagerProcess(pid:1,name:"Test process",cpu:8.5,memory:1024)]
            if let list=performanceTable {
                list.reloadData()
                let cell=tableView(list,viewFor:list.tableColumns[2],row:0) as? NSTableCellView
                checks.append(("manager-performance-cell",list.numberOfRows==1 && cell?.textField?.stringValue=="8.5%"))
            }else{checks.append(("manager-performance-table",false))}
        }else{checks.append(("manager-performance-pane",false))}
        stopPerformance()
        checks.append(("manager-performance-back-to-apps",performancePane==nil && !search.isHidden && table.numberOfRows==3))
        ipa=ManagerIPA(name:"Demo",bundleID:"test.demo",version:"1",size:1024,profile:false,resources:false)
        ipaURL=URL(fileURLWithPath:"/tmp/fixture.ipa");syncControls()
        checks.append(("manager-quick-ready-with-ipa",quickButton.isEnabled && canChangeIPA))
        checks.append(("smart-sign-ready-with-ipa",smartSignButton.isEnabled))
        checks.append(("installer-no-extensions-disabled",!extensionsButton.isEnabled))
        ipa?.extensions=[IPAExtension(bundleID:"test.demo.share",name:"Share",point:"com.apple.share-services"),IPAExtension(bundleID:"test.demo.widget",name:"Widget",point:"com.apple.widgetkit-extension")]
        syncControls()
        checks.append(("installer-extension-default-all-kept",extensionsButton.isEnabled && extensionsButton.title.contains("2/2 kept")))
        extensionSelection.removed=["test.demo.share"];syncControls()
        checks.append(("installer-extension-summary",extensionsButton.title.contains("1/2 kept")))
        extensionSelection=IPAExtensionSelection()

        checks.append(("installer-rename-ready",renameIPAButton.isEnabled && renameIPAButton.title=="Rename IPA…"))
        checks.append(("installer-metadata-ready",bundleField.isEnabled && versionField.isEnabled && buildField.isEnabled && accountButton.isEnabled && quickButton.title=="Sign & Install"))
        bundleField.stringValue="hungden";syncControls()
        bundleField.stringValue="com.example.app";syncControls()
        checks.append(("installer-custom-bundle-preserved",installerEdits.bundle=="com.example.app" && installerEdits.error==nil))
        bundleField.stringValue="";syncControls()
        checks.append(("installer-clear-bundle",installerEdits.bundle.isEmpty && installerEdits.error==nil))
        resetBundle(nil)
        checks.append(("installer-reset-original-bundle",bundleField.stringValue=="test.demo"))
        let fixtureApps=apps
        apps=[
            ManagerApp(bundleID:"test.copy.a",name:"Demo A",version:"1",profileExpiry:Date().addingTimeInterval(86400).timeIntervalSince1970,librarySaved:true,updateOriginal:"test.demo",updateBuild:"1",updateReady:true),
            ManagerApp(bundleID:"test.copy.b",name:"Demo B",version:"1",profileExpiry:Date().addingTimeInterval(86400).timeIntervalSince1970,librarySaved:true,updateOriginal:"test.demo",updateBuild:"1",updateReady:true),
            ManagerApp(bundleID:"test.same.name",name:"Demo A",version:"1",updateOriginal:"test.other",updateBuild:"1",updateReady:true)]
        ipa=ManagerIPA(name:"Demo",bundleID:"test.demo",version:"2",size:1024,profile:false,resources:false,buildVersion:"2")
        syncControls()
        checks.append(("installer-update-detects-two-copies",managedUpdateMode && updateCandidates.count==2 && quickButton.title=="Sign & Update…" && updateHint.stringValue.contains("2 ready")))
        checks.append(("installer-update-protects-identity",!bundleField.isEnabled && !resetBundleButton.isEnabled && !displayNameField.isEnabled && !versionField.isEnabled && !buildField.isEnabled && !autoOption.isEnabled && rememberOption.state == .on && !rememberOption.isEnabled))
        copyOption.state = .on;syncControls()
        checks.append(("installer-explicit-separate-copy-keeps-install",!managedUpdateMode && quickButton.title=="Sign & Install" && !bundleField.isEnabled && versionField.isEnabled))
        copyOption.state = .off;apps[0].updatePending=true;apps[1].updateReady=false;syncControls()
        checks.append(("installer-update-blocked-never-falls-back",managedUpdateMode && updateHint.stringValue.contains("0 ready") && quickButton.title=="Sign & Update…"))
        apps=fixtureApps;ipa=ManagerIPA(name:"Demo",bundleID:"test.demo",version:"1",size:1024,profile:false,resources:false);syncControls()
        let fixtureDevice=device;device=nil;syncControls()
        checks.append(("installer-offline-rename-and-edit",renameIPAButton.isEnabled && bundleField.isEnabled && versionField.isEnabled && !quickButton.isEnabled))
        device=fixtureDevice;syncControls()
        let previousURL=ipaURL;ipaURL=libraryURL.appendingPathComponent("fixture.ipa");syncControls()
        checks.append(("installer-managed-rename-disabled",!renameIPAButton.isEnabled));ipaURL=previousURL;syncControls()
        busy=true;syncControls()
        checks.append(("installer-busy-rename-lock",!renameIPAButton.isEnabled && !extensionsButton.isEnabled))
        checks.append(("installer-busy-metadata-lock",!bundleField.isEnabled && !versionField.isEnabled && !buildField.isEnabled && !accountButton.isEnabled))
        checks.append(("manager-busy-mutation-lock",!smartRenewButton.isEnabled && !removeButton.isEnabled && !quickButton.isEnabled && !accountButton.isEnabled && !setupButton.isEnabled && !advancedButton.isEnabled && !search.isEnabled && !drop.allowed))
        busy=false;invalidateDevice()
        let detail="ApplicationVerificationFailed: No valid provisioning profile."
        recordFailure("install",detail,present:false)
        checks.append(("manager-error-details-visible",!errorButton.isHidden && errorButton.isEnabled && status.toolTip==detail && lastFailure?.message==detail))
        checks.append(("manager-error-does-not-enable-install",!quickButton.isEnabled && !removeButton.isEnabled))
        return checks
    }
    #endif
}
#endif

