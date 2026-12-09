import Foundation
import AppKit
import AVFoundation
import CoreMedia
import CoreFoundation
import QuartzCore
import AudioToolbox
import Darwin

struct APIError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
final class NativeAPI {
    let port: Int, token: String
    private let session: URLSession
    private let inputSession: URLSession
    private let mediaControlSession: URLSession
    init(port: Int, token: String) {
        self.port=port; self.token=token
        let config=URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost=4
        config.urlCache=nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest=15
        session=URLSession(configuration:config)
        // Isolate HID ACKs from long-running clipboard/diagnostic requests.
        config.httpMaximumConnectionsPerHost=2
        inputSession=URLSession(configuration:config)
        // Recovery/codec calls must not queue behind clipboard or diagnostics.
        mediaControlSession=URLSession(configuration:config)
    }
    func request(_ path:String, method:String="GET", body:Data?=nil, timeout:TimeInterval=15) -> URLRequest {
        var r=URLRequest(url:URL(string:"http://127.0.0.1:\(port)\(path)")!,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:timeout)
        r.httpMethod=method; r.httpBody=body
        r.setValue(token,forHTTPHeaderField:"X-Mirror-Token")
        if body != nil { r.setValue("application/json",forHTTPHeaderField:"Content-Type") }
        return r
    }
    @discardableResult func send(_ path:String, method:String="GET", body:Data?=nil, timeout:TimeInterval=15,
                                 backgroundInput:Bool=false, completion:@escaping (Result<Data,Error>)->Void) -> URLSessionDataTask {
        let client=(path=="/codec" || path=="/pli") ? mediaControlSession:(path=="/native-input" && !backgroundInput ? inputSession:session)
        let task=client.dataTask(with:request(path,method:method,body:body,timeout:timeout)) { data,response,error in
            if let error=error { completion(.failure(error)); return }
            guard let r=response as? HTTPURLResponse, (200...299).contains(r.statusCode) else {
                completion(.failure(APIError(message:"HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)"))); return
            }
            completion(.success(data ?? Data()))
        }; task.resume(); return task
    }
    func stop() { mediaControlSession.invalidateAndCancel();inputSession.invalidateAndCancel();session.invalidateAndCancel() }
}
struct VideoGeometry: Equatable {
    let fullW: Double, fullH: Double, contentW: Double, contentH: Double, rotation: Int
    // Separate the wire orientation used for stale-gesture fencing from the
    // render transform used by the visible touchscreen coordinate mapping.
    var deviceRotation:Int? = nil
}
struct StreamStats {
    let rx: Double, enqueued: Double, mbps: Double, skipped: Int, wait: Int, width: Int, height: Int
    let queueMode:VideoQueueMode, bufferTrims:Int
}

// Separate authenticated PCM HTTP reader and native player. Bound queued
// audio to ~200 ms; drop backlog rather than increasing delay indefinitely.
final class NativeAudio:NSObject,URLSessionDataDelegate {
    private let api:NativeAPI,queue=DispatchQueue(label:"mirror.audio",qos:.userInitiated)
    private let engine=AVAudioEngine(),player=AVAudioPlayerNode()
    private let format=AVAudioFormat(commonFormat:.pcmFormatFloat32,sampleRate:48000,channels:2,interleaved:false)!
    private var session:URLSession?,task:URLSessionDataTask?,parser=PCMRecordParser()
    private var running=false,queued=0,epoch=0
    private let playback:Bool
    private let onPacket:((Data,TimeInterval)->Void)?
    private let onStop:(String)->Void
    init(api:NativeAPI,playback:Bool=true,onPacket:((Data,TimeInterval)->Void)?=nil,onStop:@escaping (String)->Void){
        self.api=api;self.playback=playback;self.onPacket=onPacket;self.onStop=onStop;super.init()
    }
    func start(){queue.async{[self] in
        guard !running else{return}
        do {
            if playback {engine.attach(player);engine.connect(player,to:engine.mainMixerNode,format:format);try engine.start();player.play()}
            let config=URLSessionConfiguration.ephemeral;config.connectionProxyDictionary=[:];config.timeoutIntervalForRequest=90;config.timeoutIntervalForResource=7*24*3600
            let op=OperationQueue();op.maxConcurrentOperationCount=1;op.underlyingQueue=queue
            let session=URLSession(configuration:config,delegate:self,delegateQueue:op);self.session=session
            running=true;let t=session.dataTask(with:api.request("/audio.bin",timeout:90));task=t;t.resume()
        }catch{shutdown("Audio unavailable: "+error.localizedDescription)}
    }}
    func stop(){queue.async{[self] in shutdown(nil)}}
    private func shutdown(_ error:String?){
        running=false;epoch+=1;queued=0;task?.cancel();task=nil;session?.invalidateAndCancel();session=nil
        if playback {player.stop();engine.stop()};parser.reset()
        if let error=error{DispatchQueue.main.async{[onStop] in onStop(error)}}
    }
    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive response:URLResponse,completionHandler:@escaping(URLSession.ResponseDisposition)->Void){
        guard running,dataTask===task else{completionHandler(.cancel);return}
        guard let http=response as? HTTPURLResponse,http.statusCode==200 else{completionHandler(.cancel);shutdown("iPhone audio service unavailable");return}
        completionHandler(.allow)
    }
    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive data:Data){
        guard running,dataTask===task else{return}
        do {
            let packets=try parser.append(data)
            // A URLSession callback can contain many PCM records. Estimate
            // their end times backwards from the common receive time.
            var end=ProcessInfo.processInfo.systemUptime-Double(packets.reduce(0){$0+$1.count})/192000
            for packet in packets {
                end+=Double(packet.count)/192000
                onPacket?(packet,end)
                if playback {play(packet)}
            }
        }catch{shutdown("Invalid audio data")}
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
// Encode iPhone PCM on its own bounded queue. Keeping the AAC writer
// independent from the video writer prevents absent or slow audio from
// stalling HEVC capture. Merge the two compressed tracks only after stop.
private final class RecordingAudioFile {
    struct Result {
        let url:URL?,offset:Int64,warning:String?
    }
    private let queue=DispatchQueue(label:"mirror.recording.audio",qos:.utility)
    private let slots=DispatchSemaphore(value:96),lossLock=NSLock()
    private var overflow=0
    private let url:URL
    private var origin:TimeInterval?,timeline=RecordingAudioTimeline()
    private var writer:AVAssetWriter?,input:AVAssetWriterInput?,format:CMAudioFormatDescription?
    private var firstFrame:Int64?,lastWritten:Int64=0
    private var accepted=0,dropped=0,finished=false
    private var warning:String?,fatal=false
    init(url:URL){self.url=url}
    func begin(at time:TimeInterval){queue.async{[self] in if !finished{origin=time}}}
    func note(_ message:String){queue.async{[self] in if !finished{warning=message}}}
    func offer(_ data:Data,endingAt time:TimeInterval){
        guard slots.wait(timeout:.now()) == .success else {
            lossLock.lock();overflow+=1;lossLock.unlock();return
        }
        queue.async{[self] in
            defer{slots.signal()}
            guard !finished,!fatal,let origin=origin,time>origin,data.count%4==0,
                  let placement=timeline.place(frames:data.count/4,endingAt:time-origin) else{return}
            do {
                if writer==nil {
                    guard let pcm=AVAudioFormat(commonFormat:.pcmFormatInt16,sampleRate:48000,channels:2,interleaved:true) else {
                        throw APIError(message:"Cannot configure iPhone PCM")
                    }
                    let desc=pcm.formatDescription
                    let settings:[String:Any]=[AVFormatIDKey:kAudioFormatMPEG4AAC,AVSampleRateKey:48000,AVNumberOfChannelsKey:2,AVEncoderBitRateKey:128000]
                    let w=try AVAssetWriter(outputURL:url,fileType:.m4a);writer=w
                    guard w.canApply(outputSettings:settings,forMediaType:.audio) else{throw APIError(message:"AAC recording is not supported")}
                    let i=AVAssetWriterInput(mediaType:.audio,outputSettings:settings,sourceFormatHint:desc)
                    i.expectsMediaDataInRealTime=true
                    guard w.canAdd(i) else{throw APIError(message:"Cannot add AAC recording track")}
                    w.add(i);input=i;format=desc
                    guard w.startWriting() else{throw w.error ?? APIError(message:"Cannot start AAC writer")}
                    w.startSession(atSourceTime:.zero)
                }
                guard let w=writer,let i=input,let format=format,w.status == .writing else{
                    throw APIError(message:"AAC writer stopped")
                }
                guard i.isReadyForMoreMediaData else{dropped+=1;return}
                let base=firstFrame ?? placement.startFrame
                let position=placement.startFrame-base
                let lower=placement.skipFrames*4,upper=lower+placement.frameCount*4
                let bytes=data.subdata(in:lower..<upper)
                let sample=try Self.sample(bytes,format:format,position:position)
                guard i.append(sample) else{throw w.error ?? APIError(message:"Cannot append iPhone audio")}
                firstFrame=base;lastWritten=position+Int64(placement.frameCount);accepted+=placement.frameCount
            }catch{
                warning="Audio encoder: "+error.localizedDescription;fatal=true
                if writer?.status == .writing {writer?.cancelWriting()}
                writer=nil;input=nil;format=nil
                try? FileManager.default.removeItem(at:url)
            }
        }
    }
    func finish(_ completion:@escaping (Result)->Void){
        queue.async{[self] in
            guard !finished else{return};finished=true
            lossLock.lock();let lost=overflow+dropped;lossLock.unlock()
            let notes=[warning,lost>0 ? "\(lost) audio packets dropped":nil].compactMap{$0}.joined(separator:" · ")
            guard !fatal,accepted>0,let first=firstFrame,let w=writer,let i=input,w.status == .writing else{
                if writer?.status == .writing {writer?.cancelWriting()}
                try? FileManager.default.removeItem(at:url)
                completion(Result(url:nil,offset:0,warning:notes.isEmpty ? "No iPhone audio was received (silent or unsupported source).":notes));return
            }
            i.markAsFinished();w.endSession(atSourceTime:CMTime(value:lastWritten,timescale:48000))
            w.finishWriting { [self] in
                if w.status == .completed {
                    completion(Result(url:url,offset:first,warning:notes.isEmpty ? nil:notes))
                }else{
                    try? FileManager.default.removeItem(at:url)
                    completion(Result(url:nil,offset:0,warning:w.error?.localizedDescription ?? "AAC recording failed"))
                }
            }
        }
    }
    static func sample(_ data:Data,format:CMAudioFormatDescription,position:Int64)throws->CMSampleBuffer {
        guard !data.isEmpty,data.count%4==0,position>=0 else{throw WireError.invalidLength}
        let size=data.count
        var block:CMBlockBuffer?
        var status=CMBlockBufferCreateWithMemoryBlock(allocator:kCFAllocatorDefault,memoryBlock:nil,blockLength:size,blockAllocator:kCFAllocatorDefault,customBlockSource:nil,offsetToData:0,dataLength:size,flags:kCMBlockBufferAssureMemoryNowFlag,blockBufferOut:&block)
        guard status==0,let block=block else{throw APIError(message:"Audio block \(status)")}
        status=data.withUnsafeBytes{raw in CMBlockBufferReplaceDataBytes(with:raw.baseAddress!,blockBuffer:block,offsetIntoDestination:0,dataLength:size)}
        guard status==0 else{throw APIError(message:"Audio buffer \(status)")}
        var timing=CMSampleTimingInfo(duration:CMTime(value:1,timescale:48000),presentationTimeStamp:CMTime(value:position,timescale:48000),decodeTimeStamp:.invalid)
        var sampleSize=4,sample:CMSampleBuffer?
        status=CMSampleBufferCreateReady(allocator:kCFAllocatorDefault,dataBuffer:block,formatDescription:format,sampleCount:size/4,sampleTimingEntryCount:1,sampleTimingArray:&timing,sampleSizeEntryCount:1,sampleSizeArray:&sampleSize,sampleBufferOut:&sample)
        guard status==0,let sample=sample else{throw APIError(message:"PCM sample \(status)")}
        return sample
    }
}

// Preserve the original video until a playable combined MP4 has finished.
// A failed audio encode/export leaves the video and, when possible, a
// separate AAC file rather than destroying a successfully recorded clip.
private enum RecordingMux {
    static func combine(video:URL,audio:RecordingAudioFile.Result,completion:@escaping (String)->Void){
        guard let audioURL=audio.url else{
            completion("Video only · "+(audio.warning ?? "No iPhone audio was available."));return
        }
        let merged=video.deletingLastPathComponent().appendingPathComponent("."+UUID().uuidString+"-mux.mp4")
        let fallback=video.deletingPathExtension().appendingPathExtension("audio.m4a")
        func failed(_ why:String){
            try? FileManager.default.removeItem(at:merged)
            var message="Video saved without audio · "+why
            do {
                try FileManager.default.moveItem(at:audioURL,to:fallback)
                message+="\nSeparate audio: "+fallback.path
            }catch{
                message+="\nSeparate audio retained at: "+audioURL.path
            }
            if let warning=audio.warning {message+=" · "+warning}
            completion(message)
        }
        do {
            let videoAsset=AVURLAsset(url:video),audioAsset=AVURLAsset(url:audioURL)
            guard let v=videoAsset.tracks(withMediaType:.video).first,let a=audioAsset.tracks(withMediaType:.audio).first else{
                throw APIError(message:"Missing media track")
            }
            let duration=v.timeRange.duration
            let offset=CMTime(value:audio.offset,timescale:48000)
            let remaining=CMTimeSubtract(duration,offset)
            let length=CMTimeMinimum(remaining,a.timeRange.duration)
            guard CMTimeCompare(length,.zero)>0 else{throw APIError(message:"Audio arrived after the last recorded video frame")}
            let composition=AVMutableComposition()
            guard let cv=composition.addMutableTrack(withMediaType:.video,preferredTrackID:kCMPersistentTrackID_Invalid),
                  let ca=composition.addMutableTrack(withMediaType:.audio,preferredTrackID:kCMPersistentTrackID_Invalid) else{
                throw APIError(message:"Cannot create media composition")
            }
            try cv.insertTimeRange(v.timeRange,of:v,at:.zero);cv.preferredTransform=v.preferredTransform
            try ca.insertTimeRange(CMTimeRange(start:a.timeRange.start,duration:length),of:a,at:offset)
            guard let export=AVAssetExportSession(asset:composition,presetName:AVAssetExportPresetPassthrough),export.supportedFileTypes.contains(.mp4) else {
                throw APIError(message:"HEVC/AAC MP4 passthrough is unavailable")
            }
            export.outputURL=merged;export.outputFileType = .mp4
            export.exportAsynchronously {
                guard export.status == .completed else{failed(export.error?.localizedDescription ?? "Could not combine video and audio");return}
                let asset=AVURLAsset(url:merged)
                guard !asset.tracks(withMediaType:.video).isEmpty,!asset.tracks(withMediaType:.audio).isEmpty else{
                    failed("Combined file has missing tracks");return
                }
                // POSIX rename on the same directory atomically replaces the
                // video-only file after validation, preserving it on failure.
                let code=merged.path.withCString{source in video.path.withCString{target in Darwin.rename(source,target)}}
                guard code==0 else{failed("Could not replace the video with the combined file");return}
                try? FileManager.default.removeItem(at:audioURL)
                completion("Saved with iPhone audio (AAC stereo)"+(audio.warning.map{" · "+$0} ?? ""))
            }
        }catch{failed(error.localizedDescription)}
    }
}

#if MIRROR_UI_TESTS
func recordingAudioSmokeChecks()->[(String,Bool)] {
    guard let pcm=AVAudioFormat(commonFormat:.pcmFormatInt16,sampleRate:48000,channels:2,interleaved:true),
          let sample=try? RecordingAudioFile.sample(Data(repeating:0,count:1920),format:pcm.formatDescription,position:4800) else{
        return [("recording-pcm-sample",false)]
    }
    return [
        ("recording-pcm-sample-count",CMSampleBufferGetNumSamples(sample)==480),
        ("recording-pcm-duration",abs(CMTimeGetSeconds(CMSampleBufferGetDuration(sample))-0.01)<0.000001),
        ("recording-pcm-pts",abs(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))-0.1)<0.000001)
    ]
}
#endif

private final class HEVCRecorder {
    private let queue=DispatchQueue(label:"mirror.recording",qos:.utility)
    private let capacity=DispatchSemaphore(value:12)
    private let url:URL
    private let completion:(URL?,String)->Void
    private var writer:AVAssetWriter?, input:AVAssetWriterInput?
    private var start:TimeInterval?, lastTicks:Int64 = -1
    private var finished=false, frames=0
    let audio:RecordingAudioFile
    init(url:URL,completion:@escaping (URL?,String)->Void){
        self.url=url;self.completion=completion
        audio=RecordingAudioFile(url:url.deletingLastPathComponent().appendingPathComponent("."+UUID().uuidString+"-audio.m4a"))
    }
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
                    w.startSession(atSourceTime:.zero);start=time;audio.begin(at:time)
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
    func finish(_ reason:String){
        let end=ProcessInfo.processInfo.systemUptime
        queue.async {[self] in finishLocked(reason,endedAt:end)}
    }
    private func finishLocked(_ reason:String,endedAt:TimeInterval=ProcessInfo.processInfo.systemUptime){
        guard !finished else{return};finished=true
        guard let w=writer,let i=input,let start=start,frames>0,w.status == .writing else{
            if let w=writer,w.status == .writing {w.cancelWriting()}
            if writer != nil {try? FileManager.default.removeItem(at:url)}
            audio.finish{[self] result in
                if let file=result.url {try? FileManager.default.removeItem(at:file)}
                completion(nil,reason+" · No completed recording")
            };return
        }
        i.markAsFinished()
        let elapsed=Int64(min(3600,max(0,endedAt-start))*60000)
        // Keep the last visible frame through a static-screen interval.
        w.endSession(atSourceTime:CMTime(value:max(lastTicks+2000,elapsed),timescale:60000))
        let group=DispatchGroup()
        var audioResult=RecordingAudioFile.Result(url:nil,offset:0,warning:"Audio did not finalize")
        group.enter();audio.finish{[self] result in queue.async{audioResult=result;group.leave()}}
        group.enter();w.finishWriting{group.leave()}
        group.notify(queue:queue){[self] in
            guard w.status == .completed else{
                try? FileManager.default.removeItem(at:url)
                if let file=audioResult.url {try? FileManager.default.removeItem(at:file)}
                completion(nil,w.error?.localizedDescription ?? "Recording could not be finalized");return
            }
            RecordingMux.combine(video:url,audio:audioResult){[self] detail in completion(url,reason+"\n"+detail)}
        }
    }
    private static func sample(_ data:Data,format:CMVideoFormatDescription,key:Bool,pts:CMTime)throws->CMSampleBuffer {
        guard !data.isEmpty else{throw WireError.malformedConfig}
        let count=data.count;var block:CMBlockBuffer?
        var code=CMBlockBufferCreateWithMemoryBlock(allocator:kCFAllocatorDefault,memoryBlock:nil,blockLength:count,blockAllocator:kCFAllocatorDefault,customBlockSource:nil,offsetToData:0,dataLength:count,flags:kCMBlockBufferAssureMemoryNowFlag,blockBufferOut:&block)
        guard code==0,let block=block else{throw APIError(message:"Recording buffer \(code)")}
        code=data.withUnsafeBytes {raw in CMBlockBufferReplaceDataBytes(with:raw.baseAddress!,blockBuffer:block,offsetIntoDestination:0,dataLength:count)}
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
    private var waitingKey=true, running=false, hasSample=false, previouslyLive=false
    private var generation=0, recovery=USBRecoveryBudget()
    private var lastRecordAt:TimeInterval?,pausedSince:TimeInterval?
    private var keyRequests=0,escalated=false
    private var sequence:Int64=0
    private struct Pending { let record:StreamRecord; let time:TimeInterval }
    private var pending=[Pending](), drainScheduled=false
    private var flushedForKey=false
    private var lastPLI:TimeInterval = -100, firstDeadline:DispatchWorkItem?
    private var pliTask:URLSessionDataTask?
    private var recoverySince:TimeInterval?
    private var lastGeometry:VideoGeometry?
    private var rx=0, sent=0, bytes=0, skipped=0, lastStats=ProcessInfo.processInfo.systemUptime
    private var statsTimer:DispatchSourceTimer?
    private var recorder:HEVCRecorder?, recordingID:UUID?
    private var recordingAudio:NativeAudio?
    private var lowLatency=false,smartPerformance=true
    private var performance=SmartPerformancePolicy(),peakPending=0,expiredQueue=false
    private var nextBufferTrim:TimeInterval=0,bufferTrims=0
    private var queueMode:VideoQueueMode {performance.mode(enabled:smartPerformance,manual:lowLatency,recording:recordingID != nil)}
    private func resetPerformance(){performance.reset();peakPending=0;expiredQueue=false}
    var onGeometry:((VideoGeometry)->Void)?
    var onStatus:((String,Bool)->Void)?
    var onBridgeRecovery:((String)->Void)?
    var onRecovery:((String)->Void)?
    var onStats:((StreamStats)->Void)?
    init(api:NativeAPI, layer:AVSampleBufferDisplayLayer) {
        self.api=api;self.layer=layer
        super.init()
        let config=URLSessionConfiguration.ephemeral
        config.urlCache=nil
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
    func start(recovering:Bool=false) { queue.async { [weak self] in
        // A replacement NativeStream after a warm recovery is not a cold
        // initial startup. Keep the fast recovery budget across that boundary.
        guard let self=self,!self.running else {return};self.running=true;self.recovery=USBRecoveryBudget();self.escalated=false;self.previouslyLive=recovering;self.connect();self.startStats()
    } }
    func recoverInput(_ reason:String) { queue.async { [weak self] in
        guard let self=self,self.running,!self.escalated,self.hasSample else{return}
        self.retry(reason)
    } }
    func setLowLatency(_ enabled:Bool){queue.async{[weak self] in
        guard let self=self else{return};self.lowLatency=enabled;self.resetPerformance()
    }}
    func setSmartPerformance(_ enabled:Bool){queue.async{[weak self] in
        guard let self=self else{return};self.smartPerformance=enabled;self.resetPerformance()
    }}
    func startRecording(url:URL,completion:@escaping (URL?,String)->Void){
        queue.async { [self] in
            guard running,hasSample,format != nil,recordingID==nil else {
                DispatchQueue.main.async {completion(nil,"Connect a live iPhone and finish any previous recording first")};return
            }
            let id=UUID();recordingID=id;resetPerformance()
            let capture=HEVCRecorder(url:url){[weak self] file,message in
                guard let self=self else{DispatchQueue.main.async{completion(file,message)};return}
                self.queue.async {
                    if self.recordingID==id {
                        self.recordingAudio?.stop();self.recordingAudio=nil;self.recorder=nil;self.recordingID=nil
                    }
                    DispatchQueue.main.async {completion(file,message)}
                }
            }
            recorder=capture
            let audioFile=capture.audio
            let receiver=NativeAudio(api:api,playback:false,onPacket:{[weak audioFile] data,end in
                audioFile?.offer(data,endingAt:end)
            }){[weak audioFile] message in audioFile?.note(message)}
            recordingAudio=receiver;receiver.start()
            api.send("/pli",method:"POST",timeout:3){_ in}
        }
    }
    func stopRecording(){queue.async{[weak self] in self?.finishRecording("Recording saved")}}
    private func finishRecording(_ reason:String){
        recordingAudio?.stop();recordingAudio=nil
        recorder?.finish(reason);recorder=nil
    }
    func stop(preserveImage:Bool=false) { queue.sync { [self] in
        finishRecording("USB stream closed")
        running=false;generation+=1;firstDeadline?.cancel();firstDeadline=nil;configTask?.cancel();pliTask?.cancel();pliTask=nil;task?.cancel();task=nil
        lastRecordAt=nil;pausedSince=nil;recoverySince=nil;keyRequests=0
        statsTimer?.cancel();statsTimer=nil;pending.removeAll();parser.reset();resetPerformance();session.invalidateAndCancel()
        if preserveImage {layer.flush()} else {layer.flushAndRemoveImage()}
    } }
    private func startStats() {
        let timer=DispatchSource.makeTimerSource(queue:queue)
        timer.schedule(deadline:.now()+1,repeating:1,leeway:.milliseconds(100))
        timer.setEventHandler { [weak self] in self?.report() };statsTimer=timer;timer.resume()
    }
    private func report() {
        let now=ProcessInfo.processInfo.systemUptime,dt=max(0.001,now-lastStats)
        if running,!escalated,task != nil {
            if USBRecoveryBudget.transportExpired(lastRecord:lastRecordAt,now:now) {
                retry("USB stream heartbeat timed out")
            }else if USBRecoveryBudget.devicePauseExpired(since:pausedSince,now:now) {
                retry("iPhone media session did not resume")
            }else if pausedSince==nil {
                if let since=recoverySince {
                    if now-since>=9 {retry("Video keyframe recovery timed out")}
                    else {requestKey()}
                }else if hasSample,layer.status == .failed {
                    pending.removeAll();waitingKey=true;flushedForKey=false;hasSample=false
                    recovery.unavailable(at:now);status("Recovering video decoder…",false);requestKey()
                }
            }
        }
        // Reuse the existing stats timer. No phone telemetry, extra timer,
        // forced decoder flush, input command or restart is needed.
        let live=running && !escalated && task != nil && hasSample && pausedSince==nil && recoverySince==nil
        let eligible=smartPerformance && live && recordingID==nil
        performance.observe(eligible:eligible && !lowLatency,congested:peakPending>=3 || expiredQueue)
        peakPending=pending.count;expiredQueue=false
        if eligible,pending.isEmpty,now>=nextBufferTrim {
            nextBufferTrim=now+30
            if parser.trimIdleStorage(){bufferTrims+=1}
        }
        let dims=format.map { CMVideoFormatDescriptionGetDimensions($0) }
        let stats=StreamStats(rx:Double(rx)/dt,enqueued:Double(sent)/dt,mbps:Double(bytes)*8/1_000_000/dt,skipped:skipped,wait:pending.count,width:Int(dims?.width ?? 0),height:Int(dims?.height ?? 0),queueMode:queueMode,bufferTrims:bufferTrims)
        rx=0;sent=0;bytes=0;skipped=0;lastStats=now
        DispatchQueue.main.async { [weak self] in self?.onStats?(stats) }
    }
    private func connect() {
        guard running,!escalated else {return}
        finishRecording("Stream reconnected")
        generation+=1;let g=generation
        firstDeadline?.cancel();configTask?.cancel();pliTask?.cancel();pliTask=nil;task?.cancel();task=nil
        parser.reset();pending.removeAll();resetPerformance();format=nil;display=nil;rotation=0;waitingKey=true;flushedForKey=false;hasSample=false;recoverySince=nil;lastGeometry=nil
        lastRecordAt=nil;pausedSince=nil;keyRequests=0;lastPLI = -100
        layer.flush();status("Connecting to USB iPhone…",false)
        configTask=api.send("/codec",timeout:previouslyLive ? 8:12) { [weak self] result in
            guard let self=self else {return};self.queue.async {
                guard self.running,self.generation==g else {return}
                do {
                    let data=try result.get();try self.configure(data)
                    let r=self.api.request("/stream.bin",timeout:90)
                    let task=self.session.dataTask(with:r);self.task=task;self.lastRecordAt=ProcessInfo.processInfo.systemUptime;task.resume()
                    let deadline=DispatchWorkItem { [weak self] in
                        guard let self=self,self.running,self.generation==g,!self.hasSample else {return};self.retry("Waiting for a keyframe")
                    };self.firstDeadline=deadline;self.queue.asyncAfter(deadline:.now()+(self.previouslyLive ? 8:15),execute:deadline)
                } catch {self.retry("Waiting for USB stream: \(error.localizedDescription)")}
            }
        }
    }
    private func retry(_ reason:String,bridgeLost:Bool=false) {
        guard running,!escalated else{return}
        finishRecording("USB connection interrupted")
        generation+=1;let g=generation;firstDeadline?.cancel();firstDeadline=nil;configTask?.cancel();pliTask?.cancel();pliTask=nil;task?.cancel();task=nil
        pending.removeAll();parser.reset();resetPerformance();waitingKey=true;flushedForKey=false;hasSample=false;recoverySince=nil;pausedSince=nil;lastRecordAt=nil;keyRequests=0
        let now=ProcessInfo.processInfo.systemUptime
        recovery.failed(at:now)
        DispatchQueue.main.async{[weak self] in self?.onRecovery?(reason)}
        // A confirmed dead device/tunnel cannot recover by retrying /codec.
        if bridgeLost || recovery.shouldRestartBridge(at:now,previouslyLive:previouslyLive) {
            escalated=true;status("Reconnecting USB bridge…",false)
            DispatchQueue.main.async{[weak self] in self?.onBridgeRecovery?(reason)}
            return
        }
        status(reason+" · retrying",false)
        queue.asyncAfter(deadline:.now()+recovery.streamDelay) { [weak self] in
            guard let self=self,self.running,!self.escalated,self.generation==g else{return};self.connect()
        }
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
        pending.removeAll();waitingKey=true;flushedForKey=false;publishGeometry()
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
        let geometry=VideoGeometry(fullW:w,fullH:h,contentW:cw,contentH:ch,rotation:r,deviceRotation:normalizedRotation(rotation))
        guard lastGeometry != geometry else{return};lastGeometry=geometry
        DispatchQueue.main.async { [weak self] in self?.onGeometry?(geometry) }
    }
    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive response:URLResponse,completionHandler:@escaping (URLSession.ResponseDisposition)->Void) {
        guard running,dataTask===task,let http=response as? HTTPURLResponse,http.statusCode==200 else {completionHandler(.cancel);return}
        completionHandler(.allow)
    }
    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive data:Data) {
        guard running,dataTask===task else{return}
        do { let g=generation; for rec in try parser.append(data) { guard generation==g else{break};lastRecordAt=ProcessInfo.processInfo.systemUptime;try process(rec) } }
        catch {retry("Video format: \(error.localizedDescription)")}
    }
    func urlSession(_ session:URLSession,task ended:URLSessionTask,didCompleteWithError error:Error?) {
        guard running,ended===task else{return}
        let detail=(error as NSError?).map{" (\($0.domain) \($0.code))"} ?? " (EOF)"
        retry("USB stream ended"+detail)
    }
    private func process(_ rec:StreamRecord) throws {
        switch rec.type {
        case 3: try configure(rec.data)
        case 4:
            if let j=try JSONSerialization.jsonObject(with:rec.data) as? [String:Any],let r=j["rotation"] as? Int {if r != rotation {finishRecording("iPhone rotated")};rotation=r;publishGeometry()}
        case 5:
            if let j=try JSONSerialization.jsonObject(with:rec.data) as? [String:Any] {
                if j["disconnected"] as? Bool == true {retry("iPhone disconnected",bridgeLost:true)}
                else if j["online"] as? Bool == false {
                    if pausedSince==nil {
                        let now=ProcessInfo.processInfo.systemUptime
                        pausedSince=now;recovery.unavailable(at:now);firstDeadline?.cancel();firstDeadline=nil
                        recoverySince=nil;keyRequests=0;hasSample=false;waitingKey=true;flushedForKey=false;pending.removeAll()
                        finishRecording("iPhone video paused");status("iPhone video paused",false)
                    }
                }else if pausedSince != nil,j["online"] as? Bool == true {
                    // A resumed transport is not yet a usable picture. Do not
                    // enable touch on the previous session's last image.
                    pausedSince=nil;waitingKey=true;flushedForKey=false;hasSample=false;pending.removeAll()
                    recoverySince=nil;keyRequests=0;status("Recovering video keyframe…",false);requestKey()
                }
            }
        case 0,1,2:
            rx+=1;bytes+=rec.data.count
            guard pausedSince==nil else{skipped+=1;return}
            if let recorder=recorder,let format=format {
                if !recorder.offer(rec.data,format:format,key:rec.type != 1,rotation:lastGeometry?.rotation ?? 0,time:ProcessInfo.processInfo.systemUptime) {
                    finishRecording("Recording stopped: writer backlog")
                }
            }
            if rec.type==2 {skipped+=pending.count;pending.removeAll();waitingKey=true;flushedForKey=false}
            if waitingKey && rec.type==1 && pending.isEmpty {skipped+=1;requestKey();return}
            let now=ProcessInfo.processInfo.systemUptime
            pending.append(Pending(record:rec,time:now))
            peakPending=max(peakPending,pending.count)
            if pending.count>queueMode.maximumPending {
                expiredQueue=true;recoverPending(at:now)
            }
            drain()
        default: break
        }
    }
    private func requestKey() {
        let now=ProcessInfo.processInfo.systemUptime
        guard pausedSince==nil else{return}
        if recoverySince == nil {recoverySince=now;keyRequests=0}
        guard keyRequests<3,now-lastPLI>=2,pliTask==nil else{return}
        lastPLI=now;keyRequests+=1
        let g=generation
        pliTask=api.send("/pli",method:"POST",timeout:3){[weak self] _ in
            guard let self=self else{return};self.queue.async {
                if self.generation==g {self.pliTask=nil}
            }
        }
    }
    private func recoverPending(at now:TimeInterval) {
        waitingKey=true;flushedForKey=false
        if let key=queueMode.recoveryStart(types:pending.map{$0.record.type},times:pending.map(\.time),now:now) {
            skipped+=key;pending.removeFirst(key)
        } else {
            skipped+=pending.count;pending.removeAll();requestKey()
        }
    }
    private func drain() {
        guard running,!pending.isEmpty else{return}
        let now=ProcessInfo.processInfo.systemUptime
        let expired=now-pending[0].time>queueMode.maximumAge
        if expired || (layer.status == .failed && !waitingKey) {
            if expired {expiredQueue=true}
            recoverPending(at:now)
        }
        guard !pending.isEmpty else{return}
        // Flush once for the selected recovery key, before testing renderer
        // readiness. Repeated flushes can keep a decoder from catching up.
        if waitingKey && !flushedForKey {
            guard pending[0].record.type != 1 else {
                skipped+=pending.count;pending.removeAll();requestKey();return
            }
            layer.flush();flushedForKey=true
        }
        while !pending.isEmpty && layer.isReadyForMoreMediaData {
            let rec=pending.removeFirst().record
            if waitingKey && rec.type==1 {skipped+=1;requestKey();continue}
            do {try enqueue(rec)} catch {waitingKey=true;flushedForKey=false;skipped+=pending.count+1;pending.removeAll();requestKey();return}
            waitingKey=false;flushedForKey=false
            if rec.type != 1 {recoverySince=nil;keyRequests=0}
            if !hasSample {hasSample=true;previouslyLive=true;recovery.ready(at:ProcessInfo.processInfo.systemUptime);firstDeadline?.cancel();firstDeadline=nil;status("Connected · native HEVC",true)}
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
