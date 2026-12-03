import Foundation
import AppKit
import AVFoundation
import CoreMedia
import CoreFoundation
import QuartzCore

struct APIError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
final class NativeAPI {
    let port: Int, token: String
    private let session: URLSession
    init(port: Int, token: String) {
        self.port=port; self.token=token
        let config=URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost=4
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest=15
        session=URLSession(configuration:config)
    }
    func request(_ path:String, method:String="GET", body:Data?=nil, timeout:TimeInterval=15) -> URLRequest {
        var r=URLRequest(url:URL(string:"http://127.0.0.1:\(port)\(path)")!,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:timeout)
        r.httpMethod=method; r.httpBody=body
        r.setValue(token,forHTTPHeaderField:"X-Mirror-Token")
        if body != nil { r.setValue("application/json",forHTTPHeaderField:"Content-Type") }
        return r
    }
    @discardableResult func send(_ path:String, method:String="GET", body:Data?=nil, timeout:TimeInterval=15,
                                 completion:@escaping (Result<Data,Error>)->Void) -> URLSessionDataTask {
        let task=session.dataTask(with:request(path,method:method,body:body,timeout:timeout)) { data,response,error in
            if let error=error { completion(.failure(error)); return }
            guard let r=response as? HTTPURLResponse, (200...299).contains(r.statusCode) else {
                completion(.failure(APIError(message:"HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)"))); return
            }
            completion(.success(data ?? Data()))
        }; task.resume(); return task
    }
    func stop() { session.invalidateAndCancel() }
}
struct VideoGeometry: Equatable {
    let fullW: Double, fullH: Double, contentW: Double, contentH: Double, rotation: Int
}
struct StreamStats {
    let rx: Double, enqueued: Double, mbps: Double, skipped: Int, wait: Int, width: Int, height: Int
}

// Separate authenticated PCM HTTP reader and native player. Bound queued
// audio to ~200 ms; drop backlog rather than increasing delay indefinitely.
final class NativeAudio:NSObject,URLSessionDataDelegate {
    private let api:NativeAPI,queue=DispatchQueue(label:"mirror.audio",qos:.userInitiated)
    private let engine=AVAudioEngine(),player=AVAudioPlayerNode()
    private let format=AVAudioFormat(commonFormat:.pcmFormatFloat32,sampleRate:48000,channels:2,interleaved:false)!
    private var session:URLSession?,task:URLSessionDataTask?,parser=PCMRecordParser()
    private var running=false,queued=0,epoch=0
    private let onStop:(String)->Void
    init(api:NativeAPI,onStop:@escaping (String)->Void){self.api=api;self.onStop=onStop;super.init()}
    func start(){queue.async{[self] in
        guard !running else{return}
        do {
            engine.attach(player);engine.connect(player,to:engine.mainMixerNode,format:format);try engine.start();player.play()
            let config=URLSessionConfiguration.ephemeral;config.connectionProxyDictionary=[:];config.timeoutIntervalForRequest=90;config.timeoutIntervalForResource=7*24*3600
            let op=OperationQueue();op.maxConcurrentOperationCount=1;op.underlyingQueue=queue
            let session=URLSession(configuration:config,delegate:self,delegateQueue:op);self.session=session
            running=true;let t=session.dataTask(with:api.request("/audio.bin",timeout:90));task=t;t.resume()
        }catch{shutdown("Audio unavailable: "+error.localizedDescription)}
    }}
    func stop(){queue.async{[self] in shutdown(nil)}}
    private func shutdown(_ error:String?){
        running=false;epoch+=1;queued=0;task?.cancel();task=nil;session?.invalidateAndCancel();session=nil
        player.stop();engine.stop();parser.reset()
        if let error=error{DispatchQueue.main.async{[onStop] in onStop(error)}}
    }
    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive response:URLResponse,completionHandler:@escaping(URLSession.ResponseDisposition)->Void){
        guard running,dataTask===task,let http=response as? HTTPURLResponse,http.statusCode==200 else{completionHandler(.cancel);shutdown("iPhone audio service unavailable");return}
        completionHandler(.allow)
    }
    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive data:Data){
        guard running,dataTask===task else{return}
        do {for packet in try parser.append(data){play(packet)}}
        catch{shutdown("Invalid audio data")}
    }
    func urlSession(_ session:URLSession,task completed:URLSessionTask,didCompleteWithError error:Error?){
        guard running,completed===task else{return};shutdown("iPhone audio stream ended")
    }
    private func play(_ data:Data){
        let frames=data.count/4
        guard frames>0,frames<=4096,let buffer=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:AVAudioFrameCount(frames)),let channels=buffer.floatChannelData else{return}
        if queued+frames>9600{epoch+=1;queued=0;player.stop();player.play()}
        buffer.frameLength=AVAudioFrameCount(frames)
        data.withUnsafeBytes{(raw:UnsafeRawBufferPointer) in
            for i in 0..<frames {
                let p=i*4
                channels[0][i]=Float(Int16(bitPattern:UInt16(raw[p])|UInt16(raw[p+1])<<8))/32768
                channels[1][i]=Float(Int16(bitPattern:UInt16(raw[p+2])|UInt16(raw[p+3])<<8))/32768
            }
        }
        let generation=epoch;queued+=frames
        player.scheduleBuffer(buffer,completionCallbackType:.dataPlayedBack){[weak self] _ in
            guard let self=self else{return};self.queue.async{
                if self.epoch==generation{self.queued=max(0,self.queued-frames)}
            }
        }
    }
}

// AVFoundation receives original compressed HEVC access units. No WebGL,
// browser, CPU BGRA framebuffer, or software re-encode is involved.
// Write the original HEVC access units on a dedicated bounded queue. A
// discontinuity ends the clip instead of producing an undecodable GOP.
private final class HEVCRecorder {
    private let queue=DispatchQueue(label:"mirror.recording",qos:.utility)
    private let capacity=DispatchSemaphore(value:12)
    private let url:URL
    private let completion:(URL?,String)->Void
    private var writer:AVAssetWriter?, input:AVAssetWriterInput?
    private var start:TimeInterval?, lastTicks:Int64 = -1
    private var finished=false, frames=0
    init(url:URL,completion:@escaping (URL?,String)->Void){self.url=url;self.completion=completion}
    func offer(_ data:Data,format:CMVideoFormatDescription,key:Bool,rotation:Int,time:TimeInterval)->Bool {
        guard capacity.wait(timeout:.now()) == .success else{return false}
        queue.async { [self] in
            defer {capacity.signal()}
            guard !finished else{return}
            do {
                if writer==nil {
                    guard key else{return}
                    let w=try AVAssetWriter(outputURL:url,fileType:.mp4)
                    writer=w
                    let i=AVAssetWriterInput(mediaType:.video,outputSettings:nil,sourceFormatHint:format)
                    i.expectsMediaDataInRealTime=true
                    i.transform=CGAffineTransform(rotationAngle:CGFloat(rotation)*CGFloat.pi/180)
                    guard w.canAdd(i) else{throw APIError(message:"This HEVC format cannot be written to MP4")}
                    w.add(i);input=i
                    guard w.startWriting() else{throw w.error ?? APIError(message:"Could not start video recording")}
                    w.startSession(atSourceTime:.zero);start=time
                }
                guard let w=writer,let i=input,let start=start,w.status == .writing else{throw APIError(message:"Recording writer stopped")}
                guard i.isReadyForMoreMediaData else{finishLocked("Recording stopped: disk writer could not keep up");return}
                let ticks=max(lastTicks+1,Int64(max(0,time-start)*60000))
                let sample=try Self.sample(data,format:format,key:key,pts:CMTime(value:ticks,timescale:60000))
                guard i.append(sample) else{throw w.error ?? APIError(message:"Could not append HEVC frame")}
                frames+=1;lastTicks=ticks
                if frames>=216000 || time-start>=3600 {finishLocked("Recording reached the one-hour limit")}
            } catch {finishLocked("Recording stopped: \(error.localizedDescription)")}
        }
        return true
    }
    func finish(_ reason:String){queue.async {[self] in finishLocked(reason)}}
    private func finishLocked(_ reason:String){
        guard !finished else{return};finished=true
        guard let w=writer,let i=input,frames>0,w.status == .writing else{
            if let w=writer,w.status == .writing {w.cancelWriting()}
            if writer != nil {try? FileManager.default.removeItem(at:url)}
            completion(nil,reason+" · No completed recording");return
        }
        i.markAsFinished()
        w.endSession(atSourceTime:CMTime(value:lastTicks+2000,timescale:60000))
        w.finishWriting { [self] in
            if w.status == .completed {completion(url,reason)}
            else {try? FileManager.default.removeItem(at:url);completion(nil,w.error?.localizedDescription ?? "Recording could not be finalized")}
        }
    }
    private static func sample(_ data:Data,format:CMVideoFormatDescription,key:Bool,pts:CMTime)throws->CMSampleBuffer {
        guard !data.isEmpty else{throw WireError.malformedConfig}
        let count=data.count;var block:CMBlockBuffer?
        var code=CMBlockBufferCreateWithMemoryBlock(allocator:kCFAllocatorDefault,memoryBlock:nil,blockLength:count,blockAllocator:kCFAllocatorDefault,customBlockSource:nil,offsetToData:0,dataLength:count,flags:kCMBlockBufferAssureMemoryNowFlag,blockBufferOut:&block)
        guard code==0,let block=block else{throw APIError(message:"Recording buffer \(code)")}
        code=data.withUnsafeBytes {raw in CMBlockBufferReplaceDataBytes(with:raw.baseAddress!,blockBuffer:block,offsetToDestination:0,dataLength:count)}
        guard code==0 else{throw APIError(message:"Recording copy \(code)")}
        var timing=CMSampleTimingInfo(duration:.invalid,presentationTimeStamp:pts,decodeTimeStamp:.invalid)
        var size=count,sample:CMSampleBuffer?
        code=CMSampleBufferCreateReady(allocator:kCFAllocatorDefault,dataBuffer:block,formatDescription:format,sampleCount:1,sampleTimingEntryCount:1,sampleTimingArray:&timing,sampleSizeEntryCount:1,sampleSizeArray:&size,sampleBufferOut:&sample)
        guard code==0,let sample=sample else{throw APIError(message:"Recording sample \(code)")}
        if !key,let array=CMSampleBufferGetSampleAttachmentsArray(sample,createIfNecessary:true),CFArrayGetCount(array)>0 {
            let dict=unsafeBitCast(CFArrayGetValueAtIndex(array,0),to:CFMutableDictionary.self)
            CFDictionarySetValue(dict,Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}

final class NativeStream: NSObject, URLSessionDataDelegate {
    private let api: NativeAPI
    private let layer: AVSampleBufferDisplayLayer
    private let queue=DispatchQueue(label:"mirror.native.video",qos:.userInteractive)
    private var session: URLSession!
    private var task: URLSessionDataTask?
    private var configTask: URLSessionDataTask?
    private var parser=RecordParser(), format: CMVideoFormatDescription?
    private var display: DisplayInfo?, rotation=0
    private var waitingKey=true, running=false, hasSample=false
    private var generation=0, attempts=0
    private var sequence:Int64=0
    private struct Pending { let record:StreamRecord; let time:TimeInterval }
    private var pending=[Pending](), drainScheduled=false
    private var lastPLI:TimeInterval = -100, firstDeadline:DispatchWorkItem?
    private var recoverySince:TimeInterval?
    private var lastGeometry:VideoGeometry?
    private var rx=0, sent=0, bytes=0, skipped=0, lastStats=ProcessInfo.processInfo.systemUptime
    private var statsTimer:DispatchSourceTimer?
    private var recorder:HEVCRecorder?, recordingID:UUID?
    private var lowLatency=false
    var onGeometry:((VideoGeometry)->Void)?
    var onStatus:((String,Bool)->Void)?
    var onStats:((StreamStats)->Void)?
    init(api:NativeAPI, layer:AVSampleBufferDisplayLayer) {
        self.api=api;self.layer=layer
        super.init()
        let config=URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest=90
        config.timeoutIntervalForResource=7*24*3600
        let operation=OperationQueue(); operation.maxConcurrentOperationCount=1;operation.underlyingQueue=queue
        session=URLSession(configuration:config,delegate:self,delegateQueue:operation)
    }
    private func status(_ text:String,_ ready:Bool) {
        DispatchQueue.main.async { [weak self] in self?.onStatus?(text,ready) }
    }
    func start() { queue.async { [weak self] in
        guard let self=self,!self.running else {return};self.running=true;self.attempts=0;self.connect();self.startStats()
    } }
    func reconnect() { queue.async { [weak self] in
        guard let self=self,self.running else {return};self.attempts=0;self.connect()
    } }
    func setLowLatency(_ enabled:Bool){queue.async{[weak self] in self?.lowLatency=enabled}}
    func startRecording(url:URL,completion:@escaping (URL?,String)->Void){
        queue.async { [self] in
            guard running,hasSample,format != nil,recorder==nil else {
                DispatchQueue.main.async {completion(nil,"Connect a live iPhone before recording")};return
            }
            let id=UUID();recordingID=id
            recorder=HEVCRecorder(url:url){[weak self] file,message in
                guard let self=self else{DispatchQueue.main.async{completion(file,message)};return}
                self.queue.async {
                    if self.recordingID==id {self.recorder=nil;self.recordingID=nil}
                    DispatchQueue.main.async {completion(file,message)}
                }
            }
            api.send("/pli",method:"POST",timeout:3){_ in}
        }
    }
    func stopRecording(){queue.async{[weak self] in self?.finishRecording("Recording saved")}}
    private func finishRecording(_ reason:String){
        recorder?.finish(reason);recorder=nil
    }
    func stop() { queue.sync { [self] in
        finishRecording("USB stream closed")
        running=false;generation+=1;firstDeadline?.cancel();firstDeadline=nil;configTask?.cancel();task?.cancel();task=nil
        statsTimer?.cancel();statsTimer=nil;pending.removeAll();session.invalidateAndCancel();layer.flushAndRemoveImage()
    } }
    private func startStats() {
        let timer=DispatchSource.makeTimerSource(queue:queue)
        timer.schedule(deadline:.now()+1,repeating:1,leeway:.milliseconds(100))
        timer.setEventHandler { [weak self] in self?.report() };statsTimer=timer;timer.resume()
    }
    private func report() {
        let now=ProcessInfo.processInfo.systemUptime,dt=max(0.001,now-lastStats)
        if let since=recoverySince,running,task != nil {
            if now-since>12 {retry("Recovering video stream")}
            else {requestKey()}
        }
        let dims=format.map { CMVideoFormatDescriptionGetDimensions($0) }
        let stats=StreamStats(rx:Double(rx)/dt,enqueued:Double(sent)/dt,mbps:Double(bytes)*8/1_000_000/dt,skipped:skipped,wait:pending.count,width:Int(dims?.width ?? 0),height:Int(dims?.height ?? 0))
        rx=0;sent=0;bytes=0;skipped=0;lastStats=now
        DispatchQueue.main.async { [weak self] in self?.onStats?(stats) }
    }
    private func connect() {
        guard running else {return}
        finishRecording("Stream reconnected")
        generation+=1;let g=generation
        firstDeadline?.cancel();configTask?.cancel();task?.cancel();task=nil
        parser.reset();pending.removeAll();format=nil;display=nil;rotation=0;waitingKey=true;hasSample=false;recoverySince=nil;lastGeometry=nil
        layer.flush();status("Connecting to USB iPhone…",false)
        configTask=api.send("/codec",timeout:12) { [weak self] result in
            guard let self=self else {return};self.queue.async {
                guard self.running,self.generation==g else {return}
                do {
                    let data=try result.get();try self.configure(data)
                    let r=self.api.request("/stream.bin",timeout:90)
                    let task=self.session.dataTask(with:r);self.task=task;task.resume()
                    let deadline=DispatchWorkItem { [weak self] in
                        guard let self=self,self.running,self.generation==g,!self.hasSample else {return};self.retry("Waiting for a keyframe")
                    };self.firstDeadline=deadline;self.queue.asyncAfter(deadline:.now()+18,execute:deadline)
                } catch {self.retry("Waiting for USB stream: \(error.localizedDescription)")}
            }
        }
    }
    private func retry(_ reason:String) {
        guard running else {return}
        finishRecording("USB connection interrupted")
        generation+=1;let g=generation;firstDeadline?.cancel();configTask?.cancel();task?.cancel();task=nil
        pending.removeAll();waitingKey=true;hasSample=false;recoverySince=nil
        attempts=min(attempts+1,6);status(reason+" · retrying",false)
        let delay=min(8.0,0.6*pow(1.6,Double(attempts-1)))
        queue.asyncAfter(deadline:.now()+delay) { [weak self] in guard let self=self,self.running,self.generation==g else{return};self.connect() }
    }
    private func configure(_ data:Data) throws {
        let config=try JSONDecoder().decode(DecoderConfig.self,from:data)
        guard let hvcc=Data(base64Encoded:config.description) else {throw WireError.malformedConfig}
        let sets=try HEVCConfig(hvcc).sets.map{$0 as NSData}
        let pointers=sets.map{$0.bytes.assumingMemoryBound(to:UInt8.self)}, sizes=sets.map{$0.length}
        var desc:CMFormatDescription?
        let code=withExtendedLifetime(sets) {
            pointers.withUnsafeBufferPointer { ptr in sizes.withUnsafeBufferPointer { lens in
                CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator:kCFAllocatorDefault,parameterSetCount:sets.count,parameterSetPointers:ptr.baseAddress!,parameterSetSizes:lens.baseAddress!,nalUnitHeaderLength:4,extensions:nil,formatDescriptionOut:&desc)
            } }
        }
        guard code==0,let desc=desc else {throw APIError(message:"HEVC format error \(code)")}
        if let previous=format,(!CFEqual(previous,desc) || rotation != (config.display?.rotation ?? 0)){finishRecording("Video format changed")}
        format=desc;display=config.display;rotation=config.display?.rotation ?? 0
        pending.removeAll();waitingKey=true;layer.flush();publishGeometry()
    }
    private func publishGeometry() {
        guard let format=format else {return}
        let dims=CMVideoFormatDescriptionGetPresentationDimensions(format,usePixelAspectRatio:true,useCleanAperture:true)
        let w=Double(dims.width),h=Double(dims.height)
        guard w>0,h>0 else{return}
        var cw=w,ch=h,r=0
        if let d=display,d.width>0,d.height>0 {
            let same=(w>h)==(d.width>d.height)
            r=same ? normalizedRotation(rotation) : 0
            let dw=Double(same ? d.width : d.height),dh=Double(same ? d.height : d.width)
            let s=min(1,w/dw)
            // Crop only metadata-known padding; never guess the live gray crop.
            cw=min(w,dw*s);ch=min(h,dh*s)
        }
        let geometry=VideoGeometry(fullW:w,fullH:h,contentW:cw,contentH:ch,rotation:r)
        guard lastGeometry != geometry else{return};lastGeometry=geometry
        DispatchQueue.main.async { [weak self] in self?.onGeometry?(geometry) }
    }
    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive response:URLResponse,completionHandler:@escaping (URLSession.ResponseDisposition)->Void) {
        guard running,dataTask===task,let http=response as? HTTPURLResponse,http.statusCode==200 else {completionHandler(.cancel);return}
        completionHandler(.allow)
    }
    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive data:Data) {
        guard running,dataTask===task else{return}
        do { let g=generation; for rec in try parser.append(data) { guard generation==g else{break};try process(rec) } }
        catch {retry("Video format: \(error.localizedDescription)")}
    }
    func urlSession(_ session:URLSession,task ended:URLSessionTask,didCompleteWithError error:Error?) {
        guard running,ended===task else{return};retry("USB stream ended")
    }
    private func process(_ rec:StreamRecord) throws {
        switch rec.type {
        case 3: try configure(rec.data)
        case 4:
            if let j=try JSONSerialization.jsonObject(with:rec.data) as? [String:Any],let r=j["rotation"] as? Int {if r != rotation {finishRecording("iPhone rotated")};rotation=r;publishGeometry()}
        case 5:
            if let j=try JSONSerialization.jsonObject(with:rec.data) as? [String:Any] {
                if j["disconnected"] as? Bool == true {retry("iPhone disconnected")}
                else if j["online"] as? Bool == false {finishRecording("iPhone video paused");status("iPhone video paused",false)}
                else if hasSample {status("Connected · native HEVC",true)}
            }
        case 0,1,2:
            rx+=1;bytes+=rec.data.count
            if let recorder=recorder,let format=format {
                if !recorder.offer(rec.data,format:format,key:rec.type != 1,rotation:lastGeometry?.rotation ?? 0,time:ProcessInfo.processInfo.systemUptime) {
                    finishRecording("Recording stopped: writer backlog")
                }
            }
            if rec.type==2 {pending.removeAll();waitingKey=true;layer.flush()}
            if waitingKey && rec.type==1 && pending.isEmpty {skipped+=1;requestKey();return}
            if pending.count >= (lowLatency ? 2:5) {
                skipped+=pending.count;pending.removeAll();waitingKey=true
                if rec.type==1 {skipped+=1;requestKey();return}
            }
            pending.append(Pending(record:rec,time:ProcessInfo.processInfo.systemUptime));drain()
        default: break
        }
    }
    private func requestKey() {
        let now=ProcessInfo.processInfo.systemUptime
        if recoverySince == nil {recoverySince=now}
        guard now-lastPLI>=2.0 else{return};lastPLI=now
        api.send("/pli",method:"POST",timeout:3){_ in}
    }
    private func drain() {
        guard running,!pending.isEmpty else{return}
        let now=ProcessInfo.processInfo.systemUptime
        let maximumAge=lowLatency ? 0.05:0.12
        if now-pending[0].time>maximumAge || layer.status == .failed {
            if let key=pending.lastIndex(where:{$0.record.type != 1}),now-pending[key].time<maximumAge {
                skipped+=key;pending.removeFirst(key);waitingKey=true;layer.flush()
            } else {skipped+=pending.count;pending.removeAll();waitingKey=true;requestKey();return}
        }
        while !pending.isEmpty && layer.isReadyForMoreMediaData {
            let rec=pending.removeFirst().record
            if waitingKey {
                if rec.type==1 {skipped+=1;continue}
                layer.flush();waitingKey=false;recoverySince=nil
            }
            do {try enqueue(rec)} catch {waitingKey=true;skipped+=pending.count+1;pending.removeAll();requestKey();return}
            if !hasSample {hasSample=true;attempts=0;firstDeadline?.cancel();status("Connected · native HEVC",true)}
        }
        if !pending.isEmpty && !drainScheduled {
            drainScheduled=true;queue.asyncAfter(deadline:.now() + .milliseconds(4)) { [weak self] in
                guard let self=self else{return};self.drainScheduled=false;self.drain()
            }
        }
    }
    private func enqueue(_ rec:StreamRecord) throws {
        guard let format=format,!rec.data.isEmpty else{throw WireError.malformedConfig}
        var block:CMBlockBuffer?
        let count=rec.data.count
        var code=CMBlockBufferCreateWithMemoryBlock(allocator:kCFAllocatorDefault,memoryBlock:nil,blockLength:count,blockAllocator:kCFAllocatorDefault,customBlockSource:nil,offsetToData:0,dataLength:count,flags:kCMBlockBufferAssureMemoryNowFlag,blockBufferOut:&block)
        guard code==0,let block=block else{throw APIError(message:"Block buffer \(code)")}
        code=rec.data.withUnsafeBytes { raw in CMBlockBufferReplaceDataBytes(with:raw.baseAddress!,blockBuffer:block,offsetIntoDestination:0,dataLength:count) }
        guard code==0 else{throw APIError(message:"Sample copy \(code)")}
        sequence+=1
        var timing=CMSampleTimingInfo(duration:.invalid,presentationTimeStamp:CMTime(value:sequence,timescale:60),decodeTimeStamp:.invalid)
        var size=count,sample:CMSampleBuffer?
        code=CMSampleBufferCreateReady(allocator:kCFAllocatorDefault,dataBuffer:block,formatDescription:format,sampleCount:1,sampleTimingEntryCount:1,sampleTimingArray:&timing,sampleSizeEntryCount:1,sampleSizeArray:&size,sampleBufferOut:&sample)
        guard code==0,let sample=sample else{throw APIError(message:"Sample buffer \(code)")}
        if let array=CMSampleBufferGetSampleAttachmentsArray(sample,createIfNecessary:true),CFArrayGetCount(array)>0 {
            let dict=unsafeBitCast(CFArrayGetValueAtIndex(array,0),to:CFMutableDictionary.self)
            CFDictionarySetValue(dict,Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            if rec.type==1 {CFDictionarySetValue(dict,Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())}
        }
        layer.enqueue(sample);sent+=1
    }
}
