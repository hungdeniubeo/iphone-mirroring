import Foundation
func check(_ ok: @autoclosure ()->Bool,_ message:String) {if !ok(){fatalError(message)}}
func record(_ t:UInt8,_ payload:[UInt8])->Data {
    let n=payload.count+1;return Data([UInt8((n>>24)&255),UInt8((n>>16)&255),UInt8((n>>8)&255),UInt8(n&255),t]+payload)
}
let wire=record(0,[0,1,2,3])+record(1,[4,5,6])+record(4,Array("{\"rotation\":90}".utf8))
for size in 1...wire.count {
    var parser=RecordParser(),out=[StreamRecord]()
    for offset in stride(from:0,to:wire.count,by:size){out += try parser.append(wire.subdata(in:offset..<min(offset+size,wire.count)))}
    check(out.map{$0.type} == [0,1,4],"record types")
    check(out[0].data == Data([0,1,2,3]),"payload")
}
var parser=RecordParser();do{_ = try parser.append(Data([0,0,0,0]));fatalError("accepted zero length")}catch WireError.invalidLength{}
// Large split frame after a complete record tests cursor compaction.
let large=record(0,Array(repeating:7,count:100_000))+record(1,Array(repeating:9,count:90_000))
parser.reset();let a=try parser.append(large.prefix(100_020));let b=try parser.append(large.dropFirst(100_020));check(a.count==1 && b.count==1 && b[0].data.count==90000,"large fragmented frame")
var hvcc=Array(repeating:UInt8(0),count:23);hvcc[0]=1;hvcc[21]=3;hvcc[22]=3
for kind:UInt8 in [32,33,34]{hvcc += [kind,0,1,0,3,kind<<1,1,7]}
let conf=try HEVCConfig(Data(hvcc));check(conf.sets.count==3,"parameter sets")
for n in 0..<hvcc.count {do{_ = try HEVCConfig(Data(hvcc.prefix(n)));fatalError("accepted truncated hvcc")}catch WireError.malformedConfig{}}
check(inverseTouch(0,0,rotation:0)==(0,0),"portrait")
check(inverseTouch(0,0,rotation:90)==(0,65535),"rotation 90")
check(inverseTouch(0,0,rotation:180)==(65535,65535),"rotation 180")
check(inverseTouch(0,0,rotation:270)==(65535,0),"rotation 270")
check(inverseTouch(2,-1,rotation:0)==(65535,0),"clamp")
print("PASS: fragmentation, compaction, malformed length, hvcC truncation, rotation")

check(swipeDirectionSign("up") == -1 && swipeDirectionSign("left") == -1,"up/left finger motion")
check(swipeDirectionSign("down") == 1 && swipeDirectionSign("right") == 1,"down/right finger motion")
print("PASS: explicit swipe directions")

precondition(stableVersion("v1.10.0") == [1,10,0])
precondition(stableVersion("1.2.0")!.lexicographicallyPrecedes(stableVersion("v1.10.0")!))
for bad in ["1.0", "v1.0.0-beta", "1.0.00", "1..0", "../1.0.0", "1.2.3/", "-1.0.0"] { precondition(stableVersion(bad) == nil) }
print("Release version tests passed")
