import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// Each case is independently counted, with its own failure context.
// No device, decoder or AppKit is required for these protocol tests.
struct TestFailure: Error, CustomStringConvertible { let description: String }
var passed = 0
var failed = 0
func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw TestFailure(description: message) }
}
func test(_ name: String, _ body: () throws -> Void) {
    do { try body(); passed += 1; print("PASS \(name)") }
    catch { failed += 1; print("FAIL \(name): \(error)") }
}
func record(_ t: UInt8, _ payload: [UInt8]) -> Data {
    let n = payload.count + 1
    return Data([UInt8((n >> 24) & 255), UInt8((n >> 16) & 255), UInt8((n >> 8) & 255), UInt8(n & 255), t] + payload)
}
func verifyRecords(_ records: [StreamRecord], _ types: [UInt8], _ payloads: [Data]) throws {
    try expect(records.map(\.type) == types, "record types/order")
    try expect(records.map(\.data) == payloads, "payload corruption")
}
func rejectsLength(_ data: Data) throws {
    var p = RecordParser()
    do { _ = try p.append(data); throw TestFailure(description: "accepted invalid length") }
    catch WireError.invalidLength { }
}
func rejectsConfig(_ data: Data) throws {
    do { _ = try HEVCConfig(data); throw TestFailure(description: "accepted malformed hvcC") }
    catch WireError.malformedConfig { }
}

// Exercise the same filter used by the native App Manager, without AppKit.
let managerApps=[
    ManagerApp(bundleID:"com.google.authenticator",name:"Authenticator",version:"5.2.1"),
    ManagerApp(bundleID:"com.microsoft.authenticator",name:"Authenticator",version:"6.8.58"),
    ManagerApp(bundleID:"com.example.grocery",name:"Bách Hóa Xanh",version:"3.0.9"),
    ManagerApp(bundleID:"com.example.notes",name:"Notes",version:"1.0")
]
test("ipa-extensions/explicit-selection-versus-saved-policy") {
    let rows=[IPAExtension(bundleID:"com.example.share",name:"Share",point:"com.apple.share-services"),
              IPAExtension(bundleID:"com.example.widget",name:"Widget",point:"com.apple.widgetkit-extension")]
    var selection=IPAExtensionSelection()
    try expect(selection.keptCount(rows)==2 && selection.arguments.isEmpty,"default keeps all and preserves saved update policies")
    selection.removed=["com.example.share"]
    try expect(selection.keptCount(rows)==1 && selection.arguments==["--extension-selection=[\"com.example.share\"]"],"only explicit ID removed")
    selection.removed=[]
    try expect(selection.keptCount(rows)==2 && selection.arguments==["--extension-selection=[]"],"explicit keep-all overrides saved policy")
}
test("managed-update/exact-origin-and-distinct-copies") {
    let original="com.example.demo"
    let first=ManagerApp(bundleID:"test.copy.a",name:"Demo",version:"6.34.0",updateOriginal:original,updateBuild:"1282.0.215",updateReady:true)
    let second=ManagerApp(bundleID:"test.copy.b",name:"Demo",version:"6.34.0",updateOriginal:original,updateBuild:"1282.0.215",updateReady:true)
    let other=ManagerApp(bundleID:"test.copy.c",name:"Demo",version:"6.34.0",updateOriginal:"com.example.other",updateBuild:"1282.0.215",updateReady:true)
    let unmatched=ManagerApp(bundleID:"test.copy.d",name:"Demo",version:"6.34.0")
    let matches=ManagerApp.managedUpdateMatches([other,second,unmatched,first],original:original)
    try expect(matches.map(\.bundleID)==["test.copy.a","test.copy.b"],"only proven origin matches")
    let targets=matches.compactMap{ManagedIPAUpdate.target($0,original:original,version:"6.34.1",build:"1283")}
    try expect(targets.count==2 && targets[1].bundle==second.bundleID && targets[1].build=="1282.0.215","each copy retains exact identity")
    let encoded=try JSONEncoder().encode(targets[1])
    let decoded=try JSONDecoder().decode(ManagedIPAUpdate.Target.self,from:encoded)
    try expect(decoded==targets[1],"exact target JSON")
}
test("managed-update/numeric-version-and-build-policy") {
    try expect(ManagedIPAUpdate.newer(version:"6.10",build:"1",than:"6.9",oldBuild:"99"),"numeric comparison")
    try expect(ManagedIPAUpdate.newer(version:"6.34.0",build:"1282.0.216",than:"6.34",oldBuild:"1282.0.215"),"same version newer build")
    for (v,b) in [("6.33","9999"),("6.34","1282.0.215"),("6.34.0","1282.0.214"),("Unknown","9999"),("6.34.0","invalid")] {
        try expect(!ManagedIPAUpdate.newer(version:v,build:b,than:"6.34.0",oldBuild:"1282.0.215"),"reject old/equal/invalid \(v) \(b)")
    }
}
test("managed-update/blocked-copies-never-targeted") {
    var app=ManagerApp(bundleID:"test.copy",name:"Demo",version:"1",updateOriginal:"test.demo",updateBuild:"1",updateReady:true)
    app.updatePending=true
    try expect(ManagedIPAUpdate.target(app,original:"test.demo",version:"2",build:"2")==nil,"pending update fenced")
    app.updatePending=false;app.updateReady=false
    try expect(ManagedIPAUpdate.target(app,original:"test.demo",version:"2",build:"2")==nil,"unverified record fenced")
    app.updateReady=true;app.updateBuild=nil
    try expect(ManagedIPAUpdate.target(app,original:"test.demo",version:"2",build:"2")==nil,"unknown build fenced")
}
for (name,query,expected) in [
    ("blank","",managerApps.map(\.bundleID)),
    ("spaces","  \t  ",managerApps.map(\.bundleID)),
    ("case","AUTHENTICATOR",["com.google.authenticator","com.microsoft.authenticator"]),
    ("duplicate-name-identity","microsoft authenticator",["com.microsoft.authenticator"]),
    ("bundle-id","com.google.authenticator",["com.google.authenticator"]),
    ("diacritics","bach hoa xanh",["com.example.grocery"]),
    ("version","6.8.58",["com.microsoft.authenticator"]),
    ("multi-field","notes 1.0",["com.example.notes"]),
    ("no-match","missing",[]),
    ("all-terms-required","authenticator notes",[])
] {
    test("manager-filter/\(name)") {
        try expect(ManagerApp.filtered(managerApps,query:query).map(\.bundleID)==expected,"incorrect filtered identity or order")
    }
}
test("manager-error/bundle-identifier-diagnosis") {
    let diagnostic="error: Failed Registering Bundle Identifier: The app identifier com.example.app cannot be registered to your development team because it is not available.\nerror: No profiles for com.example.app were found"
    let install=ManagerFailureHelp.resolve(action:"quick-install",message:diagnostic,code:"bundle_id_unavailable")
    try expect(install?.title=="Bundle ID unavailable" && install?.editBundle==true,"missing ID editing guidance")
    try expect(install?.guidance.contains("exact installed Bundle ID")==true,"must protect existing app identity")
    let renew=ManagerFailureHelp.resolve(action:"renew",message:diagnostic,code:"bundle_id_unavailable")
    try expect(renew?.editBundle==false && renew?.guidance.contains("Do not change the ID")==true,"renew must never change the ID")
    try expect(ManagerFailureHelp.resolve(action:"quick-install",message:"No profiles for com.example.app were found",code:nil)?.title=="Development profile unavailable","missing profile is not necessarily an ID conflict")
}
test("manager-error/explicit-recovery-guidance") {
    for (message,code,expected) in [
        ("No profiles found", "app_id_limit_reached", "Apple App ID limit reached"),
        ("No profiles found", "xcode_account_required", "Sign in to Xcode"),
        ("Use a reverse-DNS Bundle ID, such as com.example.app.", "", "Invalid Bundle ID"),
        ("Profile does not authorize these existing capabilities: aps-environment", "", "Unsupported app capabilities"),
        ("Custom Bundle ID belongs to a different or ambiguous signing identity.", "", "Signing identity mismatch"),
        ("The original Apple Development private key is unavailable in Keychain.", "", "Signing key unavailable"),
        ("The provisioning profile does not authorize the connected iPhone.", "", "iPhone not authorized by profile"),
        ("Provisioning profile expired.", "", "Provisioning profile expired"),
        ("Enable Developer Mode on this iPhone.", "", "Developer Mode required"),
        ("The USB connection was interrupted.", "", "iPhone connection problem"),
        ("Free storage on the iPhone before installing again.", "", "Not enough iPhone storage"),
        ("Could not read a valid IPA archive.", "", "IPA cannot be signed")
    ] {
        let help=ManagerFailureHelp.resolve(action:"quick-install",message:message,code:code.isEmpty ? nil:code)
        try expect(help?.title==expected && help?.guidance.isEmpty==false,"incorrect diagnosis: "+message)
    }
    try expect(ManagerFailureHelp.resolve(action:"install",message:"Unknown native error 22",code:nil)==nil,"do not guess unknown errors")
}
test("manager-metrics/live-profile-states") {
    let now=Date(timeIntervalSince1970:1_800_000_000)
    let active=ManagerApp(bundleID:"test.a",name:"A",version:"1",profileExpiry:now.timeIntervalSince1970+86401,librarySaved:true,renewable:true)
    let due=ManagerApp(bundleID:"test.b",name:"B",version:"1",profileExpiry:now.timeIntervalSince1970+86400,renewable:true,profileRenewable:true)
    let expired=ManagerApp(bundleID:"test.c",name:"C",version:"1",profileExpiry:now.timeIntervalSince1970-1)
    let unknown=ManagerApp(bundleID:"test.d",name:"D",version:"1")
    let all=ManagerMetricSummary.make(apps:[active,due,expired,unknown],connected:true,now:now)
    try expect(all.map(\.value)==["3","2","2"] && all.map(\.status)==["Needs renew","Overdue","Ready"],"metric definitions changed")
    let clean=ManagerMetricSummary.make(apps:[active],connected:true,now:now)
    try expect(clean.map(\.value)==["1","0","1"] && clean.map(\.status)==["Active","All clear","Ready"],"healthy state")
    let soon=ManagerMetricSummary.make(apps:[due],connected:true,now:now)
    try expect(soon[1].value=="1" && soon[1].status=="Due soon","24h boundary")
    let old=ManagerMetricSummary.make(apps:[expired],connected:true,now:now)
    try expect(old.map(\.status)==["Expired","Overdue","Not ready"],"expired state")
    let empty=ManagerMetricSummary.make(apps:[],connected:true,now:now)
    try expect(empty.map(\.value)==["0","0","0"] && empty.map(\.status)==["No apps","All clear","Not ready"],"empty connected state")
    let offline=ManagerMetricSummary.make(apps:[active],connected:false,now:now)
    try expect(offline.allSatisfy{$0.value=="—" && $0.status=="Offline"},"offline must not show stale counts")
}
test("manager-metrics/adaptive-height") {
    try expect(ManagerMetricLayout.preferredHeight(availableHeight:900)==750,"larger screens should show a taller list")
    try expect(ManagerMetricLayout.preferredHeight(availableHeight:760)==704,"fit the usable display height")
    try expect(ManagerMetricLayout.preferredHeight(availableHeight:620)==650,"retain original minimum layout")
}
test("manager-metrics/fixed-grid") {
    let list=CGRect(x:260,y:64,width:680,height:510)
    let cards=(0..<3).map(ManagerMetricLayout.cardFrame)
    try expect(cards.allSatisfy{list.contains($0) && $0.width==208 && $0.height==112 && $0.minY==446},"card fit")
    try expect(cards.first?.minX==ManagerMetricLayout.searchFrame.minX && cards.last?.maxX==ManagerMetricLayout.searchFrame.maxX,"same list margins")
    try expect(zip(cards,cards.dropFirst()).allSatisfy{$0.1.minX-$0.0.maxX==10},"even card spacing")
    let rows=[ManagerMetricLayout.listTitleFrame,ManagerMetricLayout.filterFrame,ManagerMetricLayout.listCountFrame,ManagerMetricLayout.searchFrame,ManagerMetricLayout.tableFrame]
    try expect(rows.allSatisfy{list.contains($0)} && cards.allSatisfy{card in rows.allSatisfy{!card.intersects($0)}},"cards overlap list controls")
    try expect(ManagerMetricLayout.tableFrame.contains(ManagerMetricLayout.emptyFrame),"empty message outside table")
    try expect(ManagerMetricLayout.tableFrame.maxY<ManagerMetricLayout.searchFrame.minY,"search overlaps table")
    let bounds=CGRect(x:0,y:0,width:208,height:112),f=ManagerMetricLayout.contentFrames(in:bounds)
    let pieces=[f.icon,f.badge,f.title,f.value]
    try expect(pieces.allSatisfy{bounds.contains($0)} && pieces.enumerated().allSatisfy{n,rect in pieces.dropFirst(n+1).allSatisfy{!rect.intersects($0)}},"metric internal alignment")
    try expect(f.icon.midY==f.badge.midY && f.icon.minX==f.title.minX && f.title.minX==f.value.minX,"shared visual baselines")
}
test("manager-filter/empty-source") {
    try expect(ManagerApp.filtered([],query:"notes").isEmpty,"empty source unexpectedly matched")
}

test("performance/sustained-congestion-and-recovery") {
    var policy=SmartPerformancePolicy()
    for _ in 0..<2 {policy.observe(eligible:true,congested:true)}
    try expect(!policy.constrained,"adapted too early")
    policy.observe(eligible:true,congested:true)
    try expect(policy.mode(enabled:true,manual:false,recording:false) == .adaptive,"did not adapt")
    for _ in 0..<7 {policy.observe(eligible:true,congested:false)}
    try expect(policy.constrained,"restored too early")
    policy.observe(eligible:true,congested:false)
    try expect(!policy.constrained,"did not restore")
}
test("performance/idle-and-intermittent-congestion") {
    var policy=SmartPerformancePolicy()
    for _ in 0..<30 {policy.observe(eligible:true,congested:true);policy.observe(eligible:true,congested:false)}
    try expect(!policy.constrained,"intermittent load caused mode change")
    for _ in 0..<30 {policy.observe(eligible:true,congested:false)}
    try expect(!policy.constrained,"idle incorrectly treated as congestion")
}
test("performance/manual-recording-and-disconnect") {
    var policy=SmartPerformancePolicy()
    for _ in 0..<3 {policy.observe(eligible:true,congested:true)}
    try expect(policy.mode(enabled:false,manual:false,recording:false) == .balanced,"off did not override")
    try expect(policy.mode(enabled:true,manual:false,recording:true) == .balanced,"adaptive changed recording policy")
    try expect(policy.mode(enabled:true,manual:true,recording:true) == .manual,"manual override lost")
    policy.observe(eligible:false,congested:true)
    try expect(!policy.constrained,"stale adaptation after unavailable session")
}
test("performance/queue-bounds") {
    try expect(VideoQueueMode.balanced.maximumPending==8 && VideoQueueMode.adaptive.maximumPending==6 && VideoQueueMode.manual.maximumPending==3,"queue limits")
    try expect(VideoQueueMode.balanced.maximumAge==0.14 && VideoQueueMode.adaptive.maximumAge==0.10 && VideoQueueMode.manual.maximumAge==0.06,"queue ages")
}
test("performance/recover-only-complete-recent-gop") {
    let mode=VideoQueueMode.balanced
    try expect(mode.recoveryStart(types:[1,1,0,1,1],times:[0,0.1,0.2,0.21,0.22],now:0.25)==2,"keep fresh key and dependent suffix")
    try expect(mode.recoveryStart(types:[0,1,2,1],times:[0,0.02,0.2,0.21],now:0.25)==2,"prefer latest reset key")
    try expect(mode.recoveryStart(types:[1,1],times:[0.2,0.21],now:0.25)==nil,"never enqueue orphan deltas")
    try expect(mode.recoveryStart(types:[0,1],times:[0,0.2],now:0.25)==nil,"discard stale key")
    try expect(VideoQueueMode.manual.recoveryStart(types:[0,1,1,1],times:[0.2,0.21,0.22,0.23],now:0.25)==nil,"respect bounded suffix")
}
test("wire/complete-large-record-bypasses-staging-buffer") {
    var parser=RecordParser()
    let large=record(0,Array(repeating:7,count:600_000))
    let result=try parser.append(large)
    try expect(result.count==1 && result[0].data.count==600_000,"large record lost")
    try expect(!parser.trimIdleStorage(),"complete record entered the staging buffer")
    try verifyRecords(try parser.append(record(1,[1,2,3])),[1],[Data([1,2,3])])
}
test("wire/complete-records-with-partial-tail-and-nonzero-start-index") {
    var parser=RecordParser()
    let first=record(0,[1,2,3]),second=record(1,[4,5,6]),third=record(4,[7,8,9])
    let incoming=Data([255,255])+first+second+third.prefix(6)
    let slice=incoming.dropFirst(2)
    try verifyRecords(try parser.append(slice),[0,1],[Data([1,2,3]),Data([4,5,6])])
    try verifyRecords(try parser.append(third.dropFirst(6)),[4],[Data([7,8,9])])
    try verifyRecords(try parser.append(first),[0],[Data([1,2,3])])
}
test("wire/trim-preserves-partial-record") {
    var parser=RecordParser();let large=record(0,Array(repeating:5,count:700_000))
    let first=try parser.append(large.prefix(600_000))
    try expect(first.isEmpty && !parser.trimIdleStorage(),"partial record trimmed")
    try verifyRecords(try parser.append(large.dropFirst(600_000)),[0],[Data(repeating:5,count:700_000)])
    try expect(parser.trimIdleStorage(),"completed buffer not trimmed")
}

let payloads = [Data([0,1,2,3]), Data([4,5,6]), Data("{\"rotation\":90}".utf8), Data(), Data([255,0,128])]
let types: [UInt8] = [0,1,4,6,2]
let wire = zip(types,payloads).reduce(into:Data()) { $0.append(record($1.0,Array($1.1))) }
for size in 1...wire.count {
    test("wire/fragment-size-\(size)") {
        var p = RecordParser(), out = [StreamRecord]()
        for i in stride(from:0,to:wire.count,by:size) {
            out += try p.append(wire.subdata(in:i..<min(i+size,wire.count)))
        }
        try verifyRecords(out, types, payloads)
    }
}
for (name, bytes): (String, [UInt8]) in [("zero",[0,0,0,0]),("over-max",[2,0,0,1]),("uint32-max",[255,255,255,255])] {
    test("wire/reject-\(name)") { try rejectsLength(Data(bytes)) }
}
test("wire/empty-input") {
    var p = RecordParser(); let out = try p.append(Data()); try expect(out.isEmpty,"unexpected record")
}
test("wire/reset-incomplete") {
    var p = RecordParser(); let partial = try p.append(wire.prefix(6)); try expect(partial.isEmpty,"premature output")
    p.reset(); let output = try p.append(wire); try verifyRecords(output,types,payloads)
}
test("wire/reset-after-invalid") {
    var p = RecordParser()
    do { _ = try p.append(Data([0,0,0,0])); throw TestFailure(description:"invalid accepted") } catch WireError.invalidLength {}
    p.reset(); let output = try p.append(wire); try verifyRecords(output,types,payloads)
}
test("wire/large-compaction") {
    let large = record(0,Array(repeating:7,count:100_000)) + record(1,Array(repeating:9,count:90_000))
    var p = RecordParser(); let a = try p.append(large.prefix(100_020)); let b = try p.append(large.dropFirst(100_020))
    try verifyRecords(a+b,[0,1],[Data(repeating:7,count:100_000),Data(repeating:9,count:90_000)])
}
test("wire/exact-size-cap-header") {
    // The max allowed length is 32 MiB, including the type byte. Header alone is incomplete.
    var p = RecordParser(); let out = try p.append(Data([2,0,0,0])); try expect(out.isEmpty,"incomplete record accepted")
}
for seed in 1...8 {
    test("wire/stress-1000-records-seed-\(seed)") {
        var rng = UInt64(seed)
        func random(_ n: Int) -> Int { rng = rng &* 6364136223846793005 &+ 1; return Int((rng >> 32) % UInt64(n)) }
        var w = Data(), expectedTypes = [UInt8](), expectedPayloads = [Data]()
        for i in 0..<1000 {
            let type = UInt8(i%7), payload = Data((0..<random(768)).map{_ in UInt8(random(256))})
            expectedTypes.append(type); expectedPayloads.append(payload); w.append(record(type,Array(payload)))
        }
        var p = RecordParser(), result = [StreamRecord](), i = 0
        while i < w.count { let j = min(w.count,i+1+random(4096)); result += try p.append(w.subdata(in:i..<j)); i = j }
        try verifyRecords(result,expectedTypes,expectedPayloads)
    }
}

func hvcc(_ kinds: [UInt8] = [32,33,34]) -> [UInt8] {
    var bytes = Array(repeating:UInt8(0),count:23); bytes[0]=1; bytes[21]=3; bytes[22]=UInt8(kinds.count)
    for kind in kinds { bytes += [kind,0,1,0,3,kind<<1,1,7] }
    return bytes
}
let valid = hvcc()
test("hvcc/parameter-sets-and-order") {
    let c = try HEVCConfig(Data(hvcc([34,33,32]))); try expect(c.sets.map{ $0.first! >> 1 } == [32,33,34],"incorrect parameter set order")
}
for n in 0..<valid.count {
    test("hvcc/reject-truncation-\(n)") { try rejectsConfig(Data(valid.prefix(n))) }
}
for kind: UInt8 in [32,33,34] {
    test("hvcc/reject-missing-\(kind)") { try rejectsConfig(Data(hvcc([32,33,34].filter{$0 != kind}))) }
}
for lengthSize: UInt8 in [0,1,2] {
    test("hvcc/reject-length-size-\(lengthSize)") { var b=valid; b[21]=lengthSize; try rejectsConfig(Data(b)) }
}
test("hvcc/reject-version") { var b=valid; b[0]=2; try rejectsConfig(Data(b)) }
test("hvcc/reject-empty-nal") { var b=valid; b[27]=0; try rejectsConfig(Data(b)) }
test("hvcc/reject-oversized-array") { var b=valid; b[22]=255; try rejectsConfig(Data(b)) }
test("hvcc/reject-oversized-nal") { var b=valid; b[26]=255; try rejectsConfig(Data(b)) }
test("hvcc/ignore-non-parameter-array") {
    let c=try HEVCConfig(Data(hvcc([39,32,33,34]))); try expect(c.sets.count==3,"unexpected extra parameter set")
}

let corners:[(Double,Double)] = [(0,0),(1,0),(1,1),(0,1)]
let expected:[[(Int,Int)]] = [[(0,0),(65535,0),(65535,65535),(0,65535)],[(0,65535),(0,0),(65535,0),(65535,65535)],[(65535,65535),(0,65535),(0,0),(65535,0)],[(65535,0),(65535,65535),(0,65535),(0,0)]]
for (j,r) in [0,90,180,270].enumerated() {
    for (i,c) in corners.enumerated() { test("touch/rotation-\(r)-corner-\(i)") { try expect(inverseTouch(c.0,c.1,rotation:r)==expected[j][i],"wrong corner") } }
    test("touch/rotation-\(r)-center") { try expect(inverseTouch(0.5,0.5,rotation:r)==(32768,32768),"wrong center") }
}
test("touch/clamp") { try expect(inverseTouch(2,-1,rotation:0)==(65535,0),"clamp failure") }
for (degrees,expected) in [(-90,270),(-360,0),(450,90),(720,0),(45,0),(-15,0),(270,270)] {
    test("rotation/normalize-\(degrees)") { try expect(normalizedRotation(degrees)==expected,"wrong normalized rotation") }
}
for (dir,sign) in [("up",-1.0),("down",1.0),("left",-1.0),("right",1.0)] {
    test("touch/swipe-\(dir)") { try expect(swipeDirectionSign(dir)==sign,"wrong swipe direction") }
}
for (tag,expected) in [("v1.10.0",[1,10,0]),("1.2.0",[1,2,0]),("0.0.0",[0,0,0]),("v99999999.5.12",[99999999,5,12])] {
    test("update/valid-\(tag)") { try expect(stableVersion(tag)==expected,"valid version rejected") }
}
for (i,tag) in ["1.0","v1.0.0-beta","1.0.00","1..0","../1.0.0","1.2.3/","-1.0.0","","v","vv1.2.3","1.2.3.4"," 1.2.3","1.2.3\n","1.2.+3","1.2.３","100000000.0.0","1.2.3;echo","1.2.3+build","V1.2.3","1.2.3%2F"].enumerated() {
    test("update/reject-version-\(i)") { try expect(stableVersion(tag)==nil,"unsafe/invalid version accepted") }
}
test("update/numeric-version-order") {
    try expect(stableVersion("1.2.0")!.lexicographicallyPrecedes(stableVersion("v1.10.0")!),"lexical comparison bug")
    try expect(!stableVersion("1.2.0")!.lexicographicallyPrecedes(stableVersion("v1.2.0")!),"same version considered newer")
    try expect(!stableVersion("2.0.0")!.lexicographicallyPrecedes(stableVersion("v1.99.99")!),"downgrade permitted")
}
// Screenshot transport validation and non-overwriting local file saves.
func screenshotHeader(_ w:UInt32,_ h:UInt32)->Data {
    var b:[UInt8]=[137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82]
    for n in [w,h] { b += [UInt8((n>>24)&255),UInt8((n>>16)&255),UInt8((n>>8)&255),UInt8(n&255)] }
    b += [UInt8](repeating:0,count:9);return Data(b)
}
test("screenshot/valid-dimensions") {
    let dims=ScreenshotPNG.dimensions(screenshotHeader(1170,2532));try expect(dims?.0==1170 && dims?.1==2532,"wrong dimensions")
}
for (w,h) : (UInt32,UInt32) in [(0,1),(1,0),(16385,1),(1,16385),(10000,10000),(UInt32.max,1)] {
    test("screenshot/reject-\(w)x\(h)") {try expect(ScreenshotPNG.dimensions(screenshotHeader(w,h))==nil,"invalid dimensions")}
}
test("screenshot/reject-truncated") {try expect(ScreenshotPNG.dimensions(screenshotHeader(1,1).prefix(32))==nil,"truncated accepted")}
test("screenshot/reject-header") {var data=screenshotHeader(1,1);data[0]=0;try expect(ScreenshotPNG.dimensions(data)==nil,"bad signature")}
test("screenshot/unique-byte-exact-saves") {
    let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
    defer {try? FileManager.default.removeItem(at:dir)}
    let data=screenshotHeader(1,1),now=Date(timeIntervalSince1970:0)
    let a=try ScreenshotPNG.save(data,in:dir,now:now),b=try ScreenshotPNG.save(data,in:dir,now:now)
    try expect(a != b && a.pathExtension=="png" && b.pathExtension=="png","filename collision")
    let savedA=try Data(contentsOf:a),savedB=try Data(contentsOf:b)
    try expect(savedA==data && savedB==data,"changed screenshot bytes")
}
test("screenshot/no-file-for-invalid-data") {
    let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
    defer {try? FileManager.default.removeItem(at:dir)}
    do {_ = try ScreenshotPNG.save(Data(),in:dir);throw TestFailure(description:"accepted invalid PNG")} catch is CocoaError {}
    try expect(!FileManager.default.fileExists(atPath:dir.path),"invalid file created")
}
// Phone stage, standby, live image and hit-testing share one viewport.
// Compare edges with subpixel tolerance rather than CGRect.contains, whose
// union/equality implementation can disagree on fractional edges on Linux.
func stageContains(_ outer:CGRect,_ inner:CGRect)->Bool {
    let e:CGFloat=0.000001
    return outer.minX<=inner.minX+e && outer.minY<=inner.minY+e && outer.maxX>=inner.maxX-e && outer.maxY>=inner.maxY-e
}
for bounds in [CGRect(x:0,y:0,width:336,height:290),CGRect(x:0,y:0,width:412,height:600),CGRect(x:0,y:0,width:792,height:460),CGRect(x:30,y:70,width:1200,height:700)] {
    for dimensions in [PhoneStageLayout.defaultSize,CGSize(width:1284,height:2778),CGSize(width:750,height:1334),CGSize(width:2048,height:1536)] {
        for rotation in [0,90,180,270] {
            test("phone-stage/\(bounds.width)x\(bounds.height)-\(dimensions.width)x\(dimensions.height)-\(rotation)") {
                let rect=PhoneStageLayout.screen(in:bounds,size:dimensions,rotation:rotation)
                let shell=PhoneStageLayout.shell(for:rect)
                let sideways=rotation==90 || rotation==270
                let ratio=sideways ? dimensions.height/dimensions.width:dimensions.width/dimensions.height
                try expect(!rect.isEmpty && abs(rect.width/rect.height-ratio)<0.000001,"wrong aspect")
                try expect(abs(rect.midX-bounds.midX)<0.000001 && abs(rect.midY-bounds.midY)<0.000001,"off-center screen")
                try expect(stageContains(bounds,shell) && stageContains(shell,rect),"shell overflow")
                try expect(abs(shell.width-rect.width-2*PhoneStageLayout.bezel)<0.000001,"wrong bezel")
                try expect(abs(rect.width-(bounds.width-2*PhoneStageLayout.inset))<0.000001 || abs(rect.height-(bounds.height-2*PhoneStageLayout.inset))<0.000001,"unused fit space")
            }
        }
    }
}
test("phone-stage/default-portrait") {
    let rect=PhoneStageLayout.screen(in:CGRect(x:0,y:0,width:400,height:600))
    try expect(abs(rect.width/rect.height-390.0/844.0)<0.000001,"wrong standby ratio")
}
for size in [CGSize.zero,CGSize(width:-1,height:10),CGSize(width:CGFloat.infinity,height:1),CGSize(width:1,height:CGFloat.nan)] {
    test("phone-stage/invalid-size-\(size)") {
        let rect=PhoneStageLayout.screen(in:CGRect(x:0,y:0,width:400,height:600),size:size)
        try expect(rect.isEmpty && PhoneStageLayout.shell(for:rect).isEmpty,"invalid viewport")
    }
}
test("phone-stage/tiny-bounds") {
    try expect(PhoneStageLayout.screen(in:CGRect(x:0,y:0,width:4,height:4)).isEmpty,"screen outside tiny stage")
}
// The compact default must not depend on the phone aspect or an old window frame.
for (name,visible,expected) in [
    ("large",CGSize(width:1920,height:1080),CGSize(width:350,height:700)),
    ("standard",CGSize(width:900,height:900),CGSize(width:350,height:700)),
    ("short",CGSize(width:1280,height:700),CGSize(width:316,height:626)),
    ("narrow",CGSize(width:300,height:900),CGSize(width:276,height:700)),
    ("minimum",CGSize(width:250,height:400),CGSize(width:265,height:440)),
    ("invalid",CGSize(width:CGFloat.nan,height:CGFloat.infinity),CGSize(width:350,height:700))
] {
    test("window-layout/\(name)") {
        try expect(MirrorWindowLayout.preferredSize(visible:visible)==expected,"incorrect compact window size")
    }
}
test("window-layout/wider-shorter-default-preserves-aspect") {
    let window=MirrorWindowLayout.defaultSize
    try expect(window.width==350 && window.height==700,"requested window dimensions")
    let stage=CGRect(x:0,y:0,width:window.width-2*MirrorWindowLayout.stageSidePadding,height:window.height-140)
    let image=PhoneStageLayout.screen(in:stage)
    try expect(stage.contains(image) && image.height>0 && abs(image.width/image.height-390.0/844.0)<0.000001,"portrait stretched or cropped")
}
// At the same stage height the narrower window must not shrink a portrait preview.
test("window-layout/narrower-portrait-preserves-preview") {
    for dimensions in [PhoneStageLayout.defaultSize,CGSize(width:1284,height:2778),CGSize(width:750,height:1334)] {
        let old=PhoneStageLayout.screen(in:CGRect(x:0,y:0,width:412,height:540),size:dimensions)
        let new=PhoneStageLayout.screen(in:CGRect(x:0,y:0,width:352,height:540),size:dimensions)
        try expect(abs(old.width-new.width)<0.000001 && abs(old.height-new.height)<0.000001,"portrait preview shrank")
    }
}
test("installer-metadata-validation") {
    let edits=InstallerEdits(name:"Demo",bundle:"com.example.copy",version:"6.33.1",build:"123")
    try expect(edits.error==nil && edits.signingArguments==["--display-name=Demo","--version-override=6.33.1","--build-override=123"],"valid metadata")
    try expect(InstallerEdits(name:"",bundle:"",version:"",build:"").signingArguments.isEmpty,"default overrides")
    for bundle in ["com.example.*","com..example","example","com.example;bad"] {
        try expect(InstallerEdits(name:"",bundle:bundle,version:"",build:"").error != nil,"invalid bundle")
    }
    for version in ["1.2.3.4","1..2","v1","1;bad"] {
        try expect(InstallerEdits(name:"",bundle:"",version:version,build:"").error != nil,"invalid version")
    }
}
test("phone-stage/slim-frame") {
    try expect(PhoneStageLayout.bezel==1 && PhoneStageLayout.inset==2,"hairline frame")
    let stage=CGRect(x:0,y:0,width:292,height:620)
    let screen=PhoneStageLayout.screen(in:stage)
    try expect(abs(screen.height-616)<0.000001 && screen.width>280,"preview should use available height")
    try expect(MirrorWindowLayout.dockPanelWidth(windowWidth:265)==249,"dock fits minimum width")
    try expect(MirrorWindowLayout.dockPanelWidth(windowWidth:350)==334,"dock expands across portrait window")
    try expect(MirrorWindowLayout.dockPanelWidth(windowWidth:800)==420,"dock capped in wide windows")
    try expect(MirrorWindowLayout.headerMinimumWidth<=MirrorWindowLayout.minimumSize.width,"header fits with screenshot and compact status")
    try expect(MirrorWindowLayout.headerMinimumWidth<=MirrorWindowLayout.landscapeMinimumSize.width,"header fits in landscape")
    try expect(MirrorWindowLayout.headerSpacing==4 && MirrorWindowLayout.headerGlyphSize<MirrorWindowLayout.headerButtonSize,"comfortable header gap and icon padding")
    try expect(MirrorWindowLayout.headerActionsWidth+MirrorWindowLayout.headerStatusPreferred+MirrorWindowLayout.headerStatusGap+2*MirrorWindowLayout.headerSidePadding<=MirrorWindowLayout.defaultSize.width,"full status fits default portrait")
    try expect(MirrorWindowLayout.headerStatusMinimum<MirrorWindowLayout.headerStatusTextThreshold && MirrorWindowLayout.headerStatusTextThreshold<=MirrorWindowLayout.headerStatusPreferred,"compact status threshold")
}
test("window-layout/dock-panel-cap-is-local-to-host") {
    for width in 265...900 {
        for height in 66...76 {
            let host=CGRect(x:7,y:11,width:CGFloat(width),height:CGFloat(height))
            guard let panel=MirrorWindowLayout.dockPanelFrame(in:host) else{throw TestFailure(description:"missing dock panel at \(width)x\(height)")}
            try expect(host.contains(panel) && panel.minY==host.minY && panel.height==host.height,"panel escaped host")
            try expect(panel.width==min(420,CGFloat(width)-16),"panel width independent of root")
            try expect(abs(panel.midX-host.midX)<0.0001 && panel.minX-host.minX>=8 && host.maxX-panel.maxX>=8,"center and margins")
        }
    }
    try expect(MirrorWindowLayout.dockPanelFrame(in:CGRect(x:0,y:0,width:800,height:70))==CGRect(x:190,y:0,width:420,height:70),"800pt host must keep 190pt margins")
    try expect(MirrorWindowLayout.dockPanelFrame(in:CGRect(x:0,y:0,width:264,height:70))==nil,"reject undersized host")
    try expect(MirrorWindowLayout.dockPanelFrame(in:CGRect(x:0,y:0,width:800,height:63))==nil,"reject undersized height")
}
test("window-layout/dock-balanced-at-every-width-and_height") {
    for width in 265...900 {
        for height in 66...76 {
            let panel=CGRect(x:0,y:0,width:MirrorWindowLayout.dockPanelWidth(windowWidth:CGFloat(width)),height:CGFloat(height))
            guard let f=MirrorWindowLayout.lowerChromeFrames(in:panel) else{throw TestFailure(description:"missing dock at \(width)x\(height)")}
            try expect(f.buttons.count==8 && f.quick.count==3,"all actions preserved")
            try expect((f.buttons+f.quick+[f.divider]).allSatisfy{panel.contains($0)},"dock escaped panel")
            try expect(f.buttons.allSatisfy{$0.width>=26 && $0.height>=26 && $0.width>=MirrorWindowLayout.dockGlyphSize+2},"glyph/hit target too small")
            let pitch=(panel.width-12)/8
            for (left,right) in zip(f.buttons,f.buttons.dropFirst()) {
                try expect(abs(right.midX-left.midX-pitch)<0.0001 && right.minX-left.maxX>=1.999,"unequal or overlapping dock cells")
            }
            try expect(abs(f.buttons.first!.midX+f.buttons.last!.midX-2*panel.midX)<0.0001,"asymmetric dock")
            try expect(f.buttons.allSatisfy{rect in rect.midY==f.buttons[0].midY && rect.maxY<=f.divider.minY && f.quick.allSatisfy{!rect.intersects($0)}},"vertical overlap")
            try expect(f.quick.allSatisfy{$0.minY>=f.divider.maxY} && abs(f.quick[1].midX-panel.midX)<0.0001,"quick row alignment")
            for (left,right) in zip(f.quick,f.quick.dropFirst()) {
                try expect(abs(right.minX-left.maxX-3)<0.0001,"quick row spacing")
            }
        }
    }
    let narrow=MirrorWindowLayout.lowerChromeFrames(in:CGRect(x:0,y:0,width:249,height:76))!
    let normal=MirrorWindowLayout.lowerChromeFrames(in:CGRect(x:0,y:0,width:334,height:76))!
    try expect(!narrow.fullNotificationTitle && normal.fullNotificationTitle,"responsive Notifications title")
    try expect(normal.buttons[0].width>narrow.buttons[0].width && normal.buttons[0].width>30,"larger normal dock targets")
    try expect(MirrorWindowLayout.lowerChromeFrames(in:CGRect(x:0,y:0,width:200,height:70))==nil,"reject undersized panel")
}
test("dock-feedback/hover-press-active-disabled") {
    for selected in [false,true] {for primary in [false,true] {
        let idle=DockFeedback.make(enabled:true,hovered:false,pressed:false,selected:selected,primary:primary)
        let hover=DockFeedback.make(enabled:true,hovered:true,pressed:false,selected:selected,primary:primary)
        let press=DockFeedback.make(enabled:true,hovered:true,pressed:true,selected:selected,primary:primary)
        let disabled=DockFeedback.make(enabled:false,hovered:true,pressed:true,selected:selected,primary:primary)
        try expect(hover.fill>idle.fill && press.fill>hover.fill && disabled.fill<hover.fill,"distinct visual states")
        try expect(disabled==DockFeedback.make(enabled:false,hovered:false,pressed:false,selected:selected,primary:primary),"no hover feedback when disabled")
    }}
}
test("window-layout/header-contained-at-every-width") {
    for width in 265...900 {
        let header=CGRect(x:MirrorWindowLayout.headerSidePadding,y:40,width:CGFloat(width)-2*MirrorWindowLayout.headerSidePadding,height:28)
        guard let frames=MirrorWindowLayout.headerFrames(in:header) else{throw TestFailure(description:"missing header at \(width)")}
        try expect(frames.actions.count==6 && header.contains(frames.status) && frames.actions.allSatisfy{header.contains($0)},"header escaped at \(width)")
        try expect(frames.actions[0].minX-frames.status.maxX>=MirrorWindowLayout.headerStatusGap,"status overlaps action")
        for (left,right) in zip(frames.actions,frames.actions.dropFirst()) {
            try expect(right.minX-left.maxX==MirrorWindowLayout.headerSpacing,"changed action gap")
        }
        try expect(frames.actions.allSatisfy{$0.midY==header.midY} && frames.actions.last!.maxX==header.maxX,"misaligned action row")
        let available=header.width-MirrorWindowLayout.headerActionsWidth-MirrorWindowLayout.headerStatusGap
        let expected=available<MirrorWindowLayout.headerStatusTextThreshold ? MirrorWindowLayout.headerStatusMinimum:min(available,MirrorWindowLayout.headerStatusPreferred)
        try expect(frames.status.width==expected,"incorrect responsive status")
    }
    try expect(MirrorWindowLayout.headerFrames(in:.zero)==nil,"zero rectangle accepted")
    try expect(MirrorWindowLayout.headerFrames(in:CGRect(x:0,y:0,width:100,height:28))==nil,"too narrow rectangle accepted")
}
test("window-layout/fit-actual-stage") {
    let size=CGSize(width:1248,height:2704),height:CGFloat=620
    guard let width=MirrorWindowLayout.fittedWidth(stageHeight:height,size:size,visibleWidth:1440) else{throw TestFailure(description:"fit unavailable")}
    let stage=CGRect(x:0,y:0,width:width-2*MirrorWindowLayout.stageSidePadding,height:height)
    let screen=PhoneStageLayout.screen(in:stage,size:size)
    try expect(abs(screen.height-616)<0.000001,"screen height lost")
    try expect(stage.width-screen.width<=2*PhoneStageLayout.inset+1,"unnecessary side gaps")
    try expect(abs(screen.width/screen.height-size.width/size.height)<0.000001,"wrong aspect")
}
test("window-layout/fit-limits") {
    try expect(MirrorWindowLayout.fittedWidth(stageHeight:400,visibleWidth:1440)==265,"minimum protects controls")
    try expect(MirrorWindowLayout.fittedWidth(stageHeight:620,rotation:90,visibleWidth:800)==780,"landscape screen bound")
    try expect(MirrorWindowLayout.fittedWidth(stageHeight:0,visibleWidth:1440)==nil,"invalid height")
    try expect(MirrorWindowLayout.fittedWidth(stageHeight:600,size:.zero,visibleWidth:1440)==nil,"invalid source")
    try expect(MirrorWindowLayout.fittedWidth(stageHeight:600,visibleWidth:.infinity)==nil,"invalid display")
}
test("window-layout/landscape-actual-rendered-aspect") {
    let portrait=CGSize(width:1248,height:2704),landscape=CGSize(width:2704,height:1248)
    try expect(MirrorWindowLayout.displayedAspect(size:portrait,rotation:0)!<1,"portrait")
    try expect(MirrorWindowLayout.displayedAspect(size:portrait,rotation:90)!>1,"transformed landscape")
    try expect(MirrorWindowLayout.displayedAspect(size:landscape,rotation:0)!>1,"pre-rotated landscape")
    try expect(MirrorWindowLayout.displayedAspect(size:.zero,rotation:0)==nil,"invalid geometry")
}
test("window-layout/landscape-fits-preview-and-display") {
    let device=CGSize(width:2704,height:1248),stage=CGSize(width:292,height:620),visible=CGSize(width:1000,height:760),chrome:CGFloat=116
    guard let result=MirrorWindowLayout.landscapeContentSize(stage:stage,size:device,rotation:0,chromeHeight:chrome,visible:visible) else{throw TestFailure(description:"landscape unavailable")}
    try expect(result.width>result.height && result.width>=620,"landscape not enlarged")
    let videoStage=CGRect(x:0,y:0,width:result.width-2*MirrorWindowLayout.stageSidePadding,height:result.height-chrome)
    let image=PhoneStageLayout.screen(in:videoStage,size:device)
    try expect(abs(image.width/image.height-device.width/device.height)<0.000001,"distorted aspect")
    try expect(videoStage.width-image.width<=5 && videoStage.height-image.height<=5,"unnecessary padding")
    let limited=MirrorWindowLayout.landscapeContentSize(stage:stage,size:device,rotation:0,chromeHeight:chrome,visible:CGSize(width:500,height:360))
    try expect(limited != nil && limited!.width<=500 && limited!.height<=360,"small display overflow")
    try expect(MirrorWindowLayout.landscapeContentSize(stage:stage,size:device,rotation:0,chromeHeight:chrome,visible:CGSize(width:200,height:200))==nil,"unsafe minimum")
    try expect(MirrorWindowLayout.landscapeContentSize(stage:stage,size:CGSize(width:1248,height:2704),rotation:0,chromeHeight:chrome,visible:visible)==nil,"portrait not landscape")
}
test("manager-expiry/countdown") {
    let now=Date(timeIntervalSince1970:2000000000)
    for (remaining,expected) in [(-1.0,"Expired"),(0.0,"Expired"),(60.0,"<1 day"),(86400.0,"1 day"),(172801.0,"2 days"),(518399.0,"5 days")] {
        let app=ManagerApp(bundleID:"test.app",name:"Test",version:"1",profileExpiry:now.timeIntervalSince1970+remaining)
        try expect(app.expiryLabel(now:now)==expected,"incorrect expiry countdown")
    }
    let unknown=ManagerApp(bundleID:"test.app",name:"Test",version:"1")
    try expect(unknown.expiryLabel(now:now)=="Unknown","missing profile must stay unknown")
}
test("manager-expiry/backward-compatible-json") {
    let data=Data(#"{"bundleID":"test.app","name":"Test","version":"1"}"#.utf8)
    let app=try JSONDecoder().decode(ManagerApp.self,from:data)
    try expect(app.profileExpiry==nil,"missing expiry should decode")
    let known=Data(#"{"bundleID":"test.app","name":"Test","version":"1","profileExpiry":2000000000}"#.utf8)
    let decoded=try JSONDecoder().decode(ManagerApp.self,from:known)
    try expect(decoded.profileExpiry==2000000000,"expiry should decode")
}
test("manager-expiry/filters-and-order") {
    let now=Date(timeIntervalSince1970:2000000000)
    let apps=[
        ManagerApp(bundleID:"a",name:"Later",version:"1",profileExpiry:now.timeIntervalSince1970+864000),
        ManagerApp(bundleID:"b",name:"Unknown",version:"1"),
        ManagerApp(bundleID:"c",name:"Soon",version:"1",profileExpiry:now.timeIntervalSince1970+3600,librarySaved:true,renewable:true),
        ManagerApp(bundleID:"d",name:"Expired",version:"1",profileExpiry:now.timeIntervalSince1970-3600)]
    try expect(ManagerApp.arranged(apps,query:"",filter:1,sortByExpiry:false,now:now).map(\.bundleID)==["a","c","d"],"signed filter")
    try expect(ManagerApp.arranged(apps,query:"",filter:2,sortByExpiry:false,now:now).map(\.bundleID)==["c"],"expiring filter")
    try expect(ManagerApp.arranged(apps,query:"",filter:3,sortByExpiry:false,now:now).map(\.bundleID)==["d"],"expired filter")
    try expect(ManagerApp.arranged(apps,query:"",filter:4,sortByExpiry:false,now:now).map(\.bundleID)==["c"],"library filter")
    try expect(ManagerApp.arranged(apps,query:"",filter:0,sortByExpiry:true,now:now).map(\.bundleID)==["d","c","a","b"],"expiry order")
}
test("audio-pcm/fragmented-and-keepalive") {
    let bytes=Data([0,0,0,4,1,2,3,4,0,0,0,0,0,0,0,4,5,6,7,8])
    for fragment in 1...bytes.count {
        var parser=PCMRecordParser(),out=[Data]()
        for index in stride(from:0,to:bytes.count,by:fragment){
            out += try parser.append(bytes.subdata(in:index..<min(index+fragment,bytes.count)))
        }
        try expect(out==[Data([1,2,3,4]),Data([5,6,7,8])],"PCM framing")
    }
}
test("audio-pcm/invalid-length") {
    var parser=PCMRecordParser()
    do{_ = try parser.append(Data([0,0,0,3]));throw TestFailure(description:"Accepted non-stereo record")}
    catch WireError.invalidLength{}
}
test("touch-macro/validation") {
    let start=TouchMacroStep(offset:0,release:false,x:100,y:200)
    let end=TouchMacroStep(offset:0.1,release:true,x:200,y:300)
    try expect(TouchMacro.valid([start,end]),"valid complete tap")
    try expect(!TouchMacro.valid([start]),"must release")
    try expect(!TouchMacro.valid([end,start,end]),"unexpected initial release")
    try expect(!TouchMacro.valid([start,end,end]),"duplicate release")
    try expect(!TouchMacro.valid([start,TouchMacroStep(offset:121,release:true,x:0,y:0)]),"duration bound")
    try expect(!TouchMacro.valid([start,TouchMacroStep(offset:0.1,release:true,x:65536,y:0)]),"coordinate bound")
}
test("shortcuts/validation") {
    try expect(ShortcutPolicy.normalized([" H ","","1"])==["h","","1"],"valid normalized keys")
    try expect(ShortcutPolicy.normalized(["A","a"])==nil,"duplicate")
    try expect(ShortcutPolicy.normalized(["!"])==nil,"unsupported character")
    try expect(ShortcutPolicy.normalized(["ab"])==nil,"multi-character")
}
test("recording-audio/first-packet-and-preroll") {
    var timeline=RecordingAudioTimeline()
    let p=timeline.place(frames:480,endingAt:0.005)
    try expect(p==RecordingAudioPlacement(startFrame:0,skipFrames:240,frameCount:240),"trim samples before video start")
    try expect(timeline.nextFrame==240,"trimmed timeline")
}
test("recording-audio/late-start-and-jitter") {
    var timeline=RecordingAudioTimeline()
    let first=timeline.place(frames:480,endingAt:1.01)
    try expect(first?.startFrame==48000,"first audio offset")
    let second=timeline.place(frames:480,endingAt:1.04)
    try expect(second?.startFrame==48480,"jitter does not create gaps")
    let third=timeline.place(frames:480,endingAt:2.01)
    try expect(third?.startFrame==96000,"preserve silence or interruption")
    try expect(timeline.place(frames:480,endingAt:1.0)==nil,"reject stale packets")
}
test("recording-audio/bounds") {
    var timeline=RecordingAudioTimeline()
    try expect(timeline.place(frames:0,endingAt:1)==nil,"empty packet")
    try expect(timeline.place(frames:16385,endingAt:1)==nil,"oversized packet")
    try expect(timeline.place(frames:480,endingAt:.infinity)==nil,"nonfinite arrival")
    try expect(timeline.place(frames:480,endingAt:0)==nil,"before recording")
    let end=timeline.place(frames:480,endingAt:3600.005)
    try expect(end?.frameCount==240 && timeline.nextFrame==RecordingAudioTimeline.limitFrames,"one-hour cap")
    try expect(timeline.place(frames:480,endingAt:3601)==nil,"no audio beyond cap")
}
test("manager-renew/identity-not-selection") {
    let expiry=Date().addingTimeInterval(3600).timeIntervalSince1970
    let a=ManagerApp(bundleID:"test.a",name:"Same name",version:"1",profileExpiry:expiry,librarySaved:true,renewable:true)
    let b=ManagerApp(bundleID:"test.b",name:"Same name",version:"1",profileExpiry:expiry,librarySaved:true,renewable:true)
    let target=ManagerRenewalTarget(deviceID:"phone-a",bundleID:"test.b",version:"1")
    try expect(target.resolve(in:[a,b],deviceID:"phone-a",busy:false)?.bundleID=="test.b","must not use first or selected row")
    try expect(target.resolve(in:[b,a],deviceID:"phone-a",busy:false)?.bundleID=="test.b","must survive reorder")
    try expect(target.resolve(in:[a],deviceID:"phone-a",busy:false)==nil,"filtered-out target")
    try expect(target.resolve(in:[a,b],deviceID:"phone-b",busy:false)==nil,"wrong phone")
    try expect(target.resolve(in:[a,b],deviceID:"phone-a",busy:true)==nil,"busy lock")
    try expect(target.resolve(in:[a,b],deviceID:nil,busy:false)==nil,"offline")
    let updated=ManagerApp(bundleID:"test.b",name:"Same name",version:"2",profileExpiry:expiry,librarySaved:true,renewable:true)
    try expect(target.resolve(in:[updated],deviceID:"phone-a",busy:false)==nil,"changed version")
}
test("manager-bundle/full-identifier-target") {
    let longID="com.iphonemirror.personal."+String(repeating:"a",count:210)
    let a=ManagerApp(bundleID:"test.a",name:"Same name",version:"1")
    let b=ManagerApp(bundleID:longID,name:"Same name",version:"1")
    let target=ManagerRenewalTarget(deviceID:"phone-a",bundleID:longID,version:"1")
    try expect(target.resolveInstalled(in:[a,b],deviceID:"phone-a",busy:false)?.bundleID==longID,"copy the complete installed ID, including nonrenewable apps")
    try expect(target.resolveInstalled(in:[b,a],deviceID:"phone-a",busy:false)?.bundleID==longID,"reordered duplicate names")
    try expect(target.resolveInstalled(in:[a],deviceID:"phone-a",busy:false)==nil,"removed app")
    try expect(target.resolveInstalled(in:[a,b],deviceID:"phone-b",busy:false)==nil,"wrong device")
    try expect(target.resolveInstalled(in:[a,b],deviceID:"phone-a",busy:true)==nil,"busy lock")
    try expect(target.resolveInstalled(in:[a,b],deviceID:nil,busy:false)==nil,"offline")
    let changed=ManagerApp(bundleID:longID,name:"Same name",version:"2")
    try expect(target.resolveInstalled(in:[changed],deviceID:"phone-a",busy:false)==nil,"stale version")
    try expect(target.resolve(in:[b],deviceID:"phone-a",busy:false)==nil,"copying does not enable renewal")
}
test("manager-renew/iphone-handoff-is-manual-only") {
    let now=Date().timeIntervalSince1970
    var app=ManagerApp(bundleID:"com.kdt.livecontainer.TESTTEAM01",name:"LiveContainer",version:"3.8.0",profileExpiry:now+3600,renewalMethod:"iphone")
    let target=ManagerRenewalTarget(deviceID:"phone",bundleID:app.bundleID,version:app.version)
    try expect(app.canManualRenew && app.manualButtonTitle=="Refresh…" && app.renewalLabel.contains("SideStore"),"manual phone refresh")
    try expect(!app.canRenew && !AutoRenewPolicy.due(app),"no batch or unattended shortcut")
    try expect(target.resolve(in:[app],deviceID:"phone",busy:false) != nil,"exact phone")
    try expect(target.resolve(in:[app],deviceID:"other",busy:false)==nil,"swapped device")
    try expect(target.resolve(in:[app],deviceID:"phone",busy:true)==nil,"busy")
    let history=RenewalHistoryStore.entries(apps:[app],readbacks:[:],automatic:false,completed:false,code:"phone_refresh_unverified")
    try expect(history.first?.outcome == .unverified && history.first?.newExpiry==nil && history.first?.nextStep=="Check SideStore","no expiry claim from a handoff")
    app.updatePending=true
    try expect(!app.canManualRenew,"interrupted update")
    app.updatePending=false
    app.profileExpiry=now-10
    try expect(!app.canManualRenew,"expired app cannot launch")
    app.profileExpiry=nil
    try expect(!app.canManualRenew,"no verified profile")
}
test("manager-renew/eligibility") {
    let now=Date().timeIntervalSince1970
    let expired=ManagerApp(bundleID:"test.a",name:"Test",version:"1",profileExpiry:now-3600,librarySaved:true,renewable:true)
    let missing=ManagerApp(bundleID:"test.b",name:"Test",version:"1",profileExpiry:now+3600)
    let unknown=ManagerApp(bundleID:"test.c",name:"Test",version:"1",librarySaved:true,renewable:true)
    let store=ManagerApp(bundleID:"test.d",name:"Store app",version:"1")
    try expect(expired.canRenew && expired.showsRenew,"expired matching app can renew")
    try expect(!missing.canRenew && missing.showsRenew,"no compatible profile or saved IPA")
    let direct=ManagerApp(bundleID:"test.d",name:"External",version:"1",profileExpiry:now+3600,renewable:true,profileRenewable:true,renewalMethod:"profile")
    try expect(direct.canRenew && direct.showsRenew && direct.renewalLabel.contains("no IPA"),"profile-only without original")
    try expect(AutoRenewPolicy.due(direct,now:Date(timeIntervalSince1970:now)),"direct renewal supports opt-in auto renewal")
    try expect(!unknown.canRenew && unknown.showsRenew && !unknown.canManualRenew,"unknown expiry without recovery evidence must not enable renewal")
    let recover=ManagerApp(bundleID:"test.recover",name:"Recover",version:"1",librarySaved:true,renewalMethod:"recover")
    try expect(recover.canManualRenew && recover.canRecoverRenewal && !recover.canRenew && !AutoRenewPolicy.due(recover),"unknown managed app may recover manually only")
    let pending=ManagerApp(bundleID:"test.pending",name:"Pending",version:"1",librarySaved:true,renewalMethod:"recover",updatePending:true)
    try expect(!pending.canManualRenew,"interrupted update must block recovery")
    try expect(!store.canRenew && !store.showsRenew,"no action on unrelated store app")
}
test("manager-renew/external-link-manual-only") {
    let now=Date().timeIntervalSince1970
    var app=ManagerApp(bundleID:"com.example.demo.TESTTEAM01",name:"External",version:"1.2",profileExpiry:now+3600,canLinkIPA:true)
    try expect(app.needsLink && app.canActOnRenew && !app.canManualRenew && app.manualButtonTitle=="Link IPA…","show link action, not renewal")
    app.externalLinked=true;app.linkedRenewal=true
    try expect(app.canRenewLinked && app.canManualRenew && !app.canRenew && !AutoRenewPolicy.due(app),"linked upgrade is never batch or auto")
    try expect(app.manualButtonTitle=="Renew…" && app.renewalLabel.contains("Linked IPA"),"manual check and confirm")
    app.updatePending=true
    try expect(!app.canActOnRenew,"pending app cannot relink or renew")
    app.updatePending=false;app.linkedRenewal=false
    try expect(app.needsLink && !app.canManualRenew,"relink stale version")
}
test("apple-accounts/automatic-consent-and-remember-email") {
    let suite="Unimirror-Login-Prefs-Test-"+UUID().uuidString
    guard let defaults=UserDefaults(suiteName:suite) else{throw TestFailure(description:"test defaults unavailable")}
    defer{defaults.removePersistentDomain(forName:suite)}
    let prefs=AccountSignInPreferences(defaults:defaults)
    try expect(!prefs.allowRemote && prefs.rememberedEmail.isEmpty,"default does not opt into third-party providers")
    try expect(AccountSignInPreferences.requestMode("automatic",allowRemote:false)=="auto-local","local-only default")
    prefs.setRemote(true)
    try expect(prefs.allowRemote && AccountSignInPreferences.requestMode("automatic",allowRemote:prefs.allowRemote)=="auto-remote","explicit permission enables automatic remote")
    try expect(AccountSignInPreferences.requestMode("local",allowRemote:true)=="local","manual override")
    try expect(AccountSignInPreferences.requestMode("remote-iloader",allowRemote:false)=="remote-iloader","explicit single-provider choice")
    prefs.rememberEmail("example@test.invalid")
    try expect(prefs.rememberedEmail=="example@test.invalid","optional email remembered")
    prefs.rememberEmail(nil);prefs.setRemote(false)
    try expect(prefs.rememberedEmail.isEmpty && !prefs.allowRemote,"consent and remembered email can be removed")
}
test("apple-accounts/exact-selection-and-sign-out") {
    let suite="Unimirror-Account-Test-"+UUID().uuidString
    guard let prefs=UserDefaults(suiteName:suite) else{throw TestFailure(description:"test defaults unavailable")}
    defer{prefs.removePersistentDomain(forName:suite)}
    let choice=SigningChoice(defaults:prefs)
    let a=ManagerTeam(id:"TESTTEAM01",name:"Apple Development: Example",identity:String(repeating:"A",count:40))
    let b=ManagerTeam(id:a.id,name:a.name,identity:String(repeating:"B",count:40))
    let c=ManagerTeam(id:"TESTTEAM02",name:a.name,identity:String(repeating:"C",count:40))
    try expect(choice.automatic([a,b])==nil && choice.automatic([a])==a,"ambiguous keys need selection")
    prefs.set(a.id,forKey:"iPhoneMirror.quickSigningTeam.v1")
    prefs.set(a.identity,forKey:"iPhoneMirror.signingTestIdentity.v1")
    try expect(choice.automatic([b,a])==a && !choice.needsTest(a),"preserve existing verified selection")
    choice.select(b,connected:true)
    try expect(choice.selected([a,b])==b && choice.needsTest(b),"switching a key is not authorization")
    try expect(choice.automatic([a])==nil && choice.automatic([c])==nil,"missing key cannot silently switch")
    choice.select(b,tested:true)
    try expect(!choice.needsTest(b) && choice.label([]).contains("Example"),"remember tested identity")
    choice.select(c,connected:true)
    choice.forget(b.id)
    try expect(choice.linked==[c.id] && choice.team==c.id,"other sessions stay selected")
    choice.forget(c.id)
    try expect(choice.linked.isEmpty && choice.identity==nil && choice.team==nil,"remove selected session")
}
test("smart-renew/discovery-cannot-enable-signing") {
    let json="""
    {"deviceID":"phone","app":{"bundleID":"com.example.demo","name":"Demo","version":"1.2"},"build":"23","route":"blocked","detail":"Missing signing key","keyStatus":"Keychain unavailable","search":{"backups":["/home/test/old.p12"],"ipas":["/home/test/app.ipa"],"partial":true,"lookedForBackups":true}}
    """
    let report=try JSONDecoder().decode(SmartRenewalReport.self,from:Data(json.utf8))
    try expect(report.search?.backups.count==1 && report.search?.ipas.count==1 && report.search?.partial==true,"show possible sources and incomplete scans")
    try expect(report.keyStatus != nil && report.actionTitle=="Close" && report.path==nil,"discovery cannot authorize signing")
    let home=FileManager.default.homeDirectoryForCurrentUser
    try expect(SmartRenewalSearch.canReveal(home.appendingPathComponent("Demo.P12").path,home:home),"trusted home path")
    try expect(!SmartRenewalSearch.canReveal(home.path+"-other/key.p12",home:home),"reject sibling directory")
    try expect(!SmartRenewalSearch.canReveal(home.appendingPathComponent("secret.txt").path,home:home),"reject unrelated files")
}
test("smart-renew/profile-without-source-ipa") {
    let json="""
    {"deviceID":"phone","app":{"bundleID":"com.example.demo","name":"Demo","version":"1.2","profileExpiry":1800000000,"profileRenewable":true,"renewable":true},"build":"23","route":"profile","detail":"Renew profile"}
    """
    let report=try JSONDecoder().decode(SmartRenewalReport.self,from:Data(json.utf8))
    let key=ManagerRenewalTarget(deviceID:"phone",bundleID:"com.example.demo",version:"1.2")
    try expect(report.valid(for:key) && report.path==nil && report.actionTitle=="Renew Profile","no IPA picker for a compatible profile")
    try expect(!report.valid(for:ManagerRenewalTarget(deviceID:"other",bundleID:key.bundleID,version:key.version)),"changed phone")
    try expect(!report.valid(for:ManagerRenewalTarget(deviceID:key.deviceID,bundleID:key.bundleID,version:"2.0")),"changed version")
    try expect(!report.valid(for:ManagerRenewalTarget(deviceID:key.deviceID,bundleID:"other",version:key.version)),"different bundle")
}
test("smart-renew/explicit-source-and-blockers") {
    let key=ManagerRenewalTarget(deviceID:"phone",bundleID:"com.example.demo",version:"1.2")
    let app=ManagerApp(bundleID:key.bundleID,name:"Demo",version:key.version,profileExpiry:1800000000,canLinkIPA:true)
    func report(_ route:SmartRenewalReport.Route,_ digest:String?=nil)->SmartRenewalReport {
        SmartRenewalReport(deviceID:key.deviceID,app:app,build:"23",route:route,detail:"Test",team:nil,path:"/tmp/demo.ipa",digest:digest,omissions:["com.example.demo.widget"])
    }
    try expect(report(.blocked).actionTitle=="Close","missing key requires no file")
    try expect(report(.choose).valid(for:key) && report(.choose).actionTitle=="Choose IPA…","only eligible external app can choose")
    try expect(!report(.found).valid(for:key),"reject unreviewed digest")
    let found=report(.found,String(repeating:"a",count:64))
    try expect(found.valid(for:key) && found.actionTitle=="Omit Extensions & Link","require explicit extension consent")
    try expect(!report(.profile).valid(for:key),"no silent profile route for an unverified target")
    try expect(!report(.linked,String(repeating:"b",count:64)).valid(for:key),"must link before renewal")
}
test("smart-sign/decoded-routes-and-exact-target") {
    let data=Data("""
    {"deviceID":"phone","bundleID":"com.example.demo","version":"1.2","build":"23","summary":"Ready","options":[
      {"kind":"profile","label":"Renew without IPA","detail":"Keep the installed version","bundleID":"com.example.demo.TESTTEAM01","version":"1.2","build":"23","team":"TESTTEAM01"},
      {"kind":"blocked","label":"Missing key","detail":"Use original Team"},
      {"kind":"new","label":"New copy","detail":"Fresh identifier"}
    ]}
    """.utf8)
    let report=try JSONDecoder().decode(SmartSignReport.self,from:data)
    try expect(report.matches(device:"phone",source:"com.example.demo",version:"1.2",build:"23"),"exact device and IPA")
    try expect(!report.matches(device:"other",source:"com.example.demo",version:"1.2",build:"23"),"reject changed device")
    try expect(!report.matches(device:"phone",source:"com.example.demo",version:"1.2",build:"24"),"reject changed source build")
    try expect(report.options.map(\.actionable)==[true,false,true],"block unsafe routes")
    let app=ManagerApp(bundleID:"com.example.demo.TESTTEAM01",name:"Demo",version:"1.2")
    let other=ManagerApp(bundleID:"com.other.demo",name:"Demo",version:"1.2")
    try expect(report.options[0].matches(app) && !report.options[0].matches(other),"not a display-name match")
}
test("manager-renew/success-notice") {
    let single=RenewalNotice.success(appNames:["YouTube"],automatic:false,completed:true)
    try expect(single?.title=="IPA renewal successful" && single?.body.contains("YouTube")==true,"single successful renewal identifies the app")
    let auto=RenewalNotice.success(appNames:["YouTube"],automatic:true,completed:true)
    try expect(auto?.title=="Auto Renew successful" && auto?.body==single?.body,"automatic renewal has its own success title")
    let batch=RenewalNotice.success(appNames:["A","B","C"],automatic:false,completed:true)
    try expect(batch?.body.contains("3 apps")==true,"batch success is summarized once")
    try expect(RenewalNotice.success(appNames:["YouTube"],automatic:false,completed:false)==nil,"failed or unverified renewal produces no success notice")
    try expect(RenewalNotice.success(appNames:[],automatic:true,completed:true)==nil,"empty selection produces no success notice")
}
test("manager-auto-renew/due-and-eligible") {
    let now=Date(timeIntervalSince1970:2000000000)
    let due=ManagerApp(bundleID:"a",name:"Due",version:"1",profileExpiry:now.timeIntervalSince1970+86400,librarySaved:true,renewable:true)
    let later=ManagerApp(bundleID:"b",name:"Later",version:"1",profileExpiry:now.timeIntervalSince1970+86401,librarySaved:true,renewable:true)
    let missing=ManagerApp(bundleID:"c",name:"Missing",version:"1",profileExpiry:now.timeIntervalSince1970+1)
    try expect(AutoRenewPolicy.due(due,now:now),"24h inclusive")
    try expect(!AutoRenewPolicy.due(later,now:now),"not early")
    try expect(!AutoRenewPolicy.due(missing,now:now),"no original")
    try expect(AutoRenewPolicy.key(device:"one",bundle:"a") != AutoRenewPolicy.key(device:"two",bundle:"a"),"device scoped")
}
test("manager-auto-renew/configurable-window") {
    let now=Date(timeIntervalSince1970:2000000000)
    let expiry=now.timeIntervalSince1970+48*3600
    let app=ManagerApp(bundleID:"a",name:"App",version:"1",profileExpiry:expiry,librarySaved:true,renewable:true)
    try expect(!AutoRenewPolicy.due(app,now:now),"default 24h preserved")
    try expect(AutoRenewPolicy.due(app,now:now,hours:48),"48h boundary inclusive")
    try expect(AutoRenewPolicy.due(app,now:now,hours:72),"72h window")
    try expect(!AutoRenewPolicy.due(app,now:now,hours:100),"invalid window fails closed")
    try expect(AutoRenewPolicy.validatedHours(0)==24 && AutoRenewPolicy.validatedHours(48)==48,"invalid preference safely falls back")
}
test("manager-renew/readback-and-partial-history") {
    let now=Date(timeIntervalSince1970:2000000000), old=2000003600.0, next=2000600000.0
    let apps=["a","b","c"].map{ManagerApp(bundleID:$0,name:"App "+$0,version:"1",profileExpiry:old,librarySaved:true,renewable:true)}
    guard let evidence=RenewalReadback(previousExpiry:old,renewedExpiry:next) else{throw TestFailure(description:"valid readback rejected")}
    try expect(RenewalReadback(previousExpiry:old,renewedExpiry:old)==nil,"unchanged is never verified")
    try expect(RenewalReadback(previousExpiry:old,renewedExpiry:.infinity)==nil,"invalid date rejected")
    try expect(RenewalReadback(previousExpiry:nil,renewedExpiry:next)?.previousExpiry==nil,"unknown expiry stays unknown")
    let partial=RenewalHistoryStore.entries(apps:apps,readbacks:["a":evidence],automatic:false,completed:false,code:"profile_not_extended",date:now)
    try expect(partial.count==2 && partial[0].outcome == .verified && partial[0].newExpiry==next && partial[1].outcome == .unchanged && partial[1].newExpiry==nil,"batch logs verified prefix and first stopped app only")
    let missing=RenewalHistoryStore.entries(apps:[apps[0]],readbacks:[:],automatic:true,completed:true,code:nil,date:now)
    try expect(missing.first?.outcome == .unverified && missing.first?.newExpiry==nil,"completion without readback never becomes verified")
    let prefsName="Unimirror-RenewalHistory-Test-"+UUID().uuidString
    guard let prefs=UserDefaults(suiteName:prefsName) else{throw TestFailure(description:"test defaults unavailable")}
    defer{prefs.removePersistentDomain(forName:prefsName)}
    RenewalHistoryStore.append(partial,defaults:prefs)
    try expect(RenewalHistoryStore.load(prefs)==partial,"history persists and round trips")
    RenewalHistoryStore.append(Array(repeating:partial[0],count:205),defaults:prefs)
    try expect(RenewalHistoryStore.load(prefs).count==200,"history capped")
    RenewalHistoryStore.clear(prefs)
    try expect(RenewalHistoryStore.load(prefs).isEmpty,"clear only history")
    try expect(RenewalNotice.failure(appNames:["App a"],automatic:true,code:"profile_not_extended")?.title.contains("unchanged")==true,"unchanged expiry has its own notice")
    try expect(RenewalNotice.failure(appNames:["App a"],automatic:false,code:"xcode_account_required")==nil,"manual error already presented in app")
}
test("manager-renew/history-links-and-legacy-records") {
    let old=Data(#"[{"date":0,"name":"Sample","version":"1.0","automatic":true,"outcome":"Stopped","detail":"Review"}]"#.utf8)
    let legacy=try JSONDecoder().decode([RenewalHistoryEntry].self,from:old)
    try expect(legacy.first?.id==nil && legacy.first?.outcome == .failed,"older records load without IDs")
    let app=ManagerApp(bundleID:"com.example.unsigned",name:"Sample",version:"2.0")
    let now=Date(timeIntervalSince1970:1_800_000_000)
    let entry=RenewalHistoryStore.entries(apps:[app],readbacks:[:],automatic:true,completed:false,code:"xcode_account_required",date:now)
    let duplicate=RenewalHistoryStore.entries(apps:[app],readbacks:[:],automatic:true,completed:false,code:nil,date:now)
    let combined=legacy+entry+duplicate
    let filtered=RenewalHistoryStore.visible(combined,query:" sample  ",filter:.needsReview)
    try expect(filtered.count==3 && entry.first?.id != duplicate.first?.id,"distinct records for identical app names")
    try expect(RenewalHistoryStore.selectedIndex(entry.first?.id,in:filtered)==1,"deep link finds exact record rather than latest matching display name")
    try expect(RenewalHistoryStore.selectedIndex(UUID(),in:filtered)==nil && RenewalHistoryStore.selectedIndex(nil,in:filtered)==nil,"unknown and legacy links fall back")
    try expect(RenewalHistoryStore.visible(combined,query:"2.0",filter:.all).count==2 && RenewalHistoryStore.visible(combined,query:"sample",filter:.verified).isEmpty,"search and verified filter respect recorded outcome")
    let notice=RenewalNotice.failure(appNames:["Sample"],automatic:true,code:nil,recordID:entry.first?.id)
    let batch=RenewalNotice.failure(appNames:["Sample","Other"],automatic:true,code:nil,recordID:entry.first?.id)
    try expect(notice?.recordID==entry.first?.id && batch?.recordID==nil,"only one-app notifications route to one exact result")
    try expect(RenewalHistoryStore.detailText(filtered[1]).contains("New verified expiry: Not verified"),"missing readback is never presented as a successful renewal")
}
test("ipa-rename/filename-validation") {
    try expect(IPARename.filename(" LobbyWorks QA ")=="LobbyWorks QA.ipa","append extension")
    try expect(IPARename.filename("Bản thử.IPA")=="Bản thử.ipa","unicode extension")
    for name in [""," ",".ipa","..","../test","folder/test","a\\b","a:b","a\nb",String(repeating:"x",count:256)] {
        try expect(IPARename.filename(name)==nil,"reject invalid filename")
    }
}
test("ipa-rename/preserves-bytes-and-library") {
    let fm=FileManager.default
    let folder=fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
    try fm.createDirectory(at:folder,withIntermediateDirectories:false)
    defer {try? fm.removeItem(at:folder)}
    let library=folder.appendingPathComponent("Library",isDirectory:true)
    try fm.createDirectory(at:library,withIntermediateDirectories:false)
    let source=folder.appendingPathComponent("old.ipa"),existing=folder.appendingPathComponent("existing.ipa")
    let data=Data([0,1,2,255]);try data.write(to:source);try Data([9]).write(to:existing)
    do { _=try IPARename.move(source,to:"existing",library:library);throw TestFailure(description:"overwrote existing") }
    catch IPARename.Failure.destinationExists {}
    let renamed=try IPARename.move(source,to:"Bản QA.ipa",library:library)
    try expect(renamed.lastPathComponent=="Bản QA.ipa" && !fm.fileExists(atPath:source.path),"move local IPA")
    try expect((try? Data(contentsOf:renamed))==data && (try? Data(contentsOf:existing))==Data([9]),"preserve bytes")
    let managed=library.appendingPathComponent("saved.ipa");try data.write(to:managed)
    do { _=try IPARename.move(managed,to:"new",library:library);throw TestFailure(description:"renamed managed archive") }
    catch IPARename.Failure.managedArchive {}
    let alias=folder.appendingPathComponent("alias.ipa");try fm.createSymbolicLink(at:alias,withDestinationURL:managed)
    do { _=try IPARename.move(alias,to:"new",library:library);throw TestFailure(description:"renamed managed link") }
    catch IPARename.Failure.managedArchive {}
    try expect((try? Data(contentsOf:managed))==data,"managed bytes unchanged")
}
test("connection-help/contextual-next-steps") {
    try expect(ConnectionHelpState(title:"Waiting for iPhone").steps.first?.contains("USB cable")==true,"offline first step is USB and unlock")
    try expect(ConnectionHelpState(title:"Unknown",heldPreview:true).steps.first?.contains("last image")==true,"a held image is not shown as a live phone")
    try expect(ConnectionHelpState(title:"Developer Mode required").steps.first?.contains("Privacy & Security")==true,"developer mode has its own instructions")
    try expect(ConnectionHelpState(title:"Connected").title.contains("ready"),"connected state is not framed as an error")
}
test("stream-diagnostics/staged-connection-and-privacy") {
    var timeline=StreamDiagnosticTimeline()
    timeline.record(.usbAbsent,at:100)
    timeline.record(.usbAbsent,at:101)
    timeline.record(.usbSeen,at:102)
    timeline.record(.videoReady,at:104)
    timeline.record(.controlsReady,at:105)
    timeline.record(.mediaRecovery,at:109)
    timeline.record(.controlsReady,at:110)
    try expect(timeline.entries.count==6,"coalesce adjacent duplicate polls")
    try expect(timeline.entries[1].sinceLoss==2 && timeline.entries[3].sinceLoss==5 && timeline.entries.last?.sinceLoss==1,"measure USB, controls and new recovery independently")
    try expect(StreamDiagnosticTimeline.Event(phase:"/Users/example/secret")==nil,"ignore unknown/private phase values")
    let report=timeline.report(version:"2.2.7",recoveries:2,restarts:1)
    try expect(report.contains("2.2.7") && report.contains("Fresh video received") && report.contains("5.0s into recovery"),"copy structured relative events")
    try expect(!timeline.report(version:"/Users/example/secret",recoveries:0,restarts:0).contains("secret"),"drop non-version data")
}
test("stream-diagnostics/empty-and-bounded") {
    var timeline=StreamDiagnosticTimeline()
    try expect(timeline.report(version:"",recoveries:0,restarts:0).contains("No stream activity"),"helpful empty report")
    for i in 0..<80 {timeline.record(i.isMultiple(of:2) ? .interrupted:.controlsReady,at:Double(i))}
    try expect(timeline.entries.count==StreamDiagnosticTimeline.capacity && timeline.entries.last?.elapsed==79,"bounded report retains recent events")
}

test("usb-recovery/stale-session-status-fence") {
    let old="old",new="new"
    try expect(WarmRecoveryGate.blocksStatus(lostSession:old,acknowledged:false,nextSession:old,nextState:"stream"),"never reattach during requested recovery")
    try expect(WarmRecoveryGate.blocksStatus(lostSession:old,acknowledged:true,nextSession:old,nextState:"stream"),"old endpoint remains fenced after ack")
    try expect(WarmRecoveryGate.blocksStatus(lostSession:old,acknowledged:false,nextSession:new,nextState:"stream"),"ack is required before new stream")
    try expect(!WarmRecoveryGate.blocksStatus(lostSession:old,acknowledged:true,nextSession:new,nextState:"stream"),"accept new session after ack")
    try expect(!WarmRecoveryGate.blocksStatus(lostSession:old,acknowledged:true,nextSession:nil,nextState:"waiting"),"accept completed cleanup while waiting")
    try expect(WarmRecoveryGate.blocksStatus(lostSession:old,acknowledged:true,nextSession:nil,nextState:"stream"),"reject unversioned stream")
    try expect(!WarmRecoveryGate.expired(since:nil,now:1000,limit:WarmRecoveryGate.requestTimeout),"no timeout before request")
    try expect(!WarmRecoveryGate.expired(since:10,now:13.99,limit:WarmRecoveryGate.requestTimeout),"allow ack")
    try expect(WarmRecoveryGate.expired(since:10,now:14,limit:WarmRecoveryGate.requestTimeout),"bounded no-ack fallback")
    try expect(WarmRecoveryGate.expired(since:10,now:20,limit:WarmRecoveryGate.cleanupTimeout),"bounded cleanup")
}
test("usb-recovery/previously-live-recovery-budget") {
    var r=USBRecoveryBudget()
    r.failed(at:0)
    try expect(!r.shouldRestartBridge(at:20,previouslyLive:true),"one local retry")
    r.failed(at:4)
    try expect(!r.shouldRestartBridge(at:4.99,previouslyLive:true),"allow brief transient failure")
    try expect(r.shouldRestartBridge(at:5,previouslyLive:true),"stale live session escalates earlier")
    try expect(!r.shouldRestartBridge(at:5),"cold start retains original grace")
    r.ready(at:6);r.failed(at:66)
    try expect(!r.shouldRestartBridge(at:70,previouslyLive:true),"healthy connection resets budget")
}
test("usb-recovery/idle-heartbeats") {
    try expect(!USBRecoveryBudget.transportExpired(lastRecord:nil,now:1000),"no active subscription")
    try expect(!USBRecoveryBudget.transportExpired(lastRecord:100,now:111.99),"allow idle heartbeats")
    try expect(USBRecoveryBudget.transportExpired(lastRecord:100,now:112),"missing heartbeat")
    try expect(!USBRecoveryBudget.devicePauseExpired(since:100,now:144.99),"allow transient iPhone pause")
    try expect(USBRecoveryBudget.devicePauseExpired(since:100,now:145),"bounded pause")
}
test("usb-recovery/startup-grace-and-backoff") {
    var r=USBRecoveryBudget()
    for i in 0..<10 {r.failed(at:Double(i));try expect(!r.shouldRestartBridge(at:Double(i)),"allow eager device startup")}
    try expect(r.shouldRestartBridge(at:18),"persistent outage escalates")
    try expect(r.streamDelay==3 && r.bridgeDelay==6,"bounded delay")
}
test("usb-recovery/short-lived-reconnect") {
    var r=USBRecoveryBudget()
    r.failed(at:0);r.ready(at:2);r.failed(at:4)
    r.ready(at:8);r.ready(at:9);r.failed(at:10)
    r.ready(at:20);r.failed(at:45)
    try expect(r.failures==4 && r.shouldRestartBridge(at:45),"rapid HID failures must not reset recovery budget")
    r.ready(at:50);r.ready(at:80);r.failed(at:110)
    try expect(r.failures==1 && !r.shouldRestartBridge(at:110),"reset after one minute of continuous health")
    try expect(r.streamDelay==0.25 && r.bridgeDelay==0.4,"fresh recovery")
}
test("usb-recovery/bridge-retry-is-quick-and-bounded") {
    var r=USBRecoveryBudget()
    r.failed(at:0)
    try expect(r.bridgeDelay==0.4,"first restart delay")
    for i in 1...20 {r.failed(at:Double(i));try expect(r.bridgeDelay<=6,"excessive restart delay")}
    r.ready(at:30);r.failed(at:90)
    try expect(r.bridgeDelay==0.4,"healthy session did not reset backoff")
}
test("branding/legacy-name-migration-never-overwrites") {
    let fm=FileManager.default
    let root=fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true).resolvingSymlinksInPath()
    try fm.createDirectory(at:root,withIntermediateDirectories:true)
    defer {try? fm.removeItem(at:root)}
    let old=root.appendingPathComponent("iPhoneMirror Unified.app",isDirectory:true)
    let target=root.appendingPathComponent("Unimirror.app",isDirectory:true)
    try fm.createDirectory(at:old,withIntermediateDirectories:false)
    try expect(UnimirrorNameMigration.target(for:old)?.path==target.path,"legacy path")
    try expect(UnimirrorNameMigration.target(for:target)==nil,"never rename canonical")
    try fm.createDirectory(at:target,withIntermediateDirectories:false)
    try expect(UnimirrorNameMigration.target(for:old)==nil,"do not overwrite existing app")
    try fm.removeItem(at:target)
    try fm.createSymbolicLink(at:target,withDestinationURL:root.appendingPathComponent("missing"))
    try expect(UnimirrorNameMigration.target(for:old)==nil,"do not overwrite dangling symlink")
}
print("Swift protocol: \(passed) passed, \(failed) failed")
if failed > 0 { exit(1) }

