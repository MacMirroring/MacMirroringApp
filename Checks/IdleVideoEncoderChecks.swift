import Foundation
import VideoToolbox
import CoreVideo
import CoreMedia

final class Samples { var frames = [CMSampleBuffer]() }
let samples = Samples()
let w = 1280, h = 800
var session: VTCompressionSession?
let result = VTCompressionSessionCreate(allocator:nil,width:Int32(w),height:Int32(h),codecType:kCMVideoCodecType_H264,
 encoderSpecification:[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder:true] as CFDictionary,
 imageBufferAttributes:nil,compressedDataAllocator:nil,outputCallback:{ context,_,status,_,sample in
 if status == 0,let sample,let context { Unmanaged<Samples>.fromOpaque(context).takeUnretainedValue().frames.append(sample) }
 },refcon:Unmanaged.passUnretained(samples).toOpaque(),compressionSessionOut:&session)
guard result == 0,let session else {fatalError("encoder \(result)")}
func property(_ key:CFString,_ value:CFTypeRef) { let r=VTSessionSetProperty(session,key:key,value:value); print("\(key): \(r)") }
property(kVTCompressionPropertyKey_RealTime,kCFBooleanTrue)
property(kVTCompressionPropertyKey_AllowFrameReordering,kCFBooleanFalse)
property(kVTCompressionPropertyKey_ProfileLevel,kVTProfileLevel_H264_Main_AutoLevel)
property(kVTCompressionPropertyKey_AverageBitRate,NSNumber(value:600_000))
property(kVTCompressionPropertyKey_DataRateLimits,[112500,1] as CFArray)
property(kVTCompressionPropertyKey_ExpectedFrameRate,NSNumber(value:60))
property(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,kCFBooleanTrue)
var source:CVPixelBuffer?
precondition(CVPixelBufferCreate(nil,w,h,kCVPixelFormatType_32BGRA,[kCVPixelBufferIOSurfacePropertiesKey:[:] ] as CFDictionary,&source)==0)
let buffer=source!
CVPixelBufferLockBaseAddress(buffer,[])
let ptr=CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to:UInt8.self),stride=CVPixelBufferGetBytesPerRow(buffer)
for y in 0..<h { for x in 0..<w {
 let v:UInt8 = (x % 11 < 2 && y % 19 < 13) || (y % 41 == 0) ? 30 : 235
 let i=y*stride+x*4;ptr[i]=v;ptr[i+1]=v;ptr[i+2]=v;ptr[i+3]=255
} }
CVPixelBufferUnlockBaseAddress(buffer,[])
VTCompressionSessionPrepareToEncodeFrames(session)
for i in 0..<60 { precondition(VTCompressionSessionEncodeFrame(session,imageBuffer:buffer,presentationTimeStamp:CMTime(value:Int64(i),timescale:60),duration:.invalid,frameProperties:nil,sourceFrameRefcon:nil,infoFlagsOut:nil)==0) }
VTCompressionSessionCompleteFrames(session,untilPresentationTimeStamp:.invalid)
let motionCount=samples.frames.count
property(kVTCompressionPropertyKey_ExpectedFrameRate,NSNumber(value:4))
property(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,kCFBooleanFalse)
for i in 0..<16 { precondition(VTCompressionSessionEncodeFrame(session,imageBuffer:buffer,presentationTimeStamp:CMTime(seconds:1.5+Double(i)/4,preferredTimescale:600),duration:.invalid,frameProperties:nil,sourceFrameRefcon:nil,infoFlagsOut:nil)==0) }
VTCompressionSessionCompleteFrames(session,untilPresentationTimeStamp:.invalid)
var decoder:VTDecompressionSession?
precondition(VTDecompressionSessionCreate(allocator:nil,formatDescription:samples.frames.first!.formatDescription!,decoderSpecification:nil,imageBufferAttributes:[kCVPixelBufferPixelFormatTypeKey:kCVPixelFormatType_32BGRA] as CFDictionary,outputCallback:nil,decompressionSessionOut:&decoder)==0)
var errors=[Double]()
for sample in samples.frames {
 precondition(VTDecompressionSessionDecodeFrame(decoder!,sampleBuffer:sample,flags:[],infoFlagsOut:nil,outputHandler:{status,_,decoded,_,_ in
 guard status==0,let decoded else {return}
 CVPixelBufferLockBaseAddress(decoded,.readOnly);CVPixelBufferLockBaseAddress(buffer,.readOnly)
 let d=CVPixelBufferGetBaseAddress(decoded)!.assumingMemoryBound(to:UInt8.self),ds=CVPixelBufferGetBytesPerRow(decoded)
 var mse=0.0
 for y in 0..<h {for x in 0..<w {let diff=Double(d[y*ds+x*4])-Double(ptr[y*stride+x*4]);mse += diff*diff} }
 errors.append(mse/Double(w*h))
 CVPixelBufferUnlockBaseAddress(buffer,.readOnly);CVPixelBufferUnlockBaseAddress(decoded,.readOnly)
 })==0)
}
VTDecompressionSessionWaitForAsynchronousFrames(decoder!)
print("motion frames \(motionCount), total \(samples.frames.count), errors \(errors.count)")
print("first MSE \(errors.first!), settled motion MSE \(errors[min(motionCount-1,errors.count-1)]), refined MSE \(errors.last!)")
precondition(errors.last! < errors[min(motionCount-1,errors.count-1)] * 0.95,"No measurable refinement")
