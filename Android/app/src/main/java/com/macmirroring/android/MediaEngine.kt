package com.macmirroring.android

import android.media.*
import android.os.SystemClock
import android.view.Surface
import java.io.*
import java.nio.*
import java.util.concurrent.ArrayBlockingQueue
import kotlin.math.abs

class MediaEngine(private val surface:Surface,private val requestKey:()->Unit,private val size:(Int,Int)->Unit,private val error:(String)->Unit):AutoCloseable {
    private data class Item(val type:Int,val bytes:ByteArray)
    private val video = ArrayBlockingQueue<Item>(48)
    private val audio = ArrayBlockingQueue<Item>(16)
    @Volatile private var running=true
    @Volatile var width=2208; @Volatile var height=1840
    @Volatile private var needKey=true
    /** Set from Settings › Audio › Play Mac audio. Muted audio is dropped before decoding. */
    @Volatile var muted=false
    // Counters read by Connection Details and the audio status report sent to the Mac.
    @Volatile var videoFramesRendered=0L
    @Volatile var audioPackets=0
    @Volatile var audioFrames=0L
    @Volatile var audioPeak=0f
    @Volatile var audioUnderruns=0
    private var lastKeyRequest=0L
    private val videoThread=Thread({ videoLoop() },"MacMirroring-video").apply { start() }
    private val audioThread=Thread({ audioLoop() },"MacMirroring-audio").apply { start() }
    fun packet(type:Int,bytes:ByteArray) {
        if(!running)return
        when(type) {
            1 -> { video.clear();needKey=true;video.offer(Item(type,bytes)) }
            2 -> { if(!video.offer(Item(type,bytes))) { video.removeIf{it.type==2};needKey=true;askKey() } }
            7,70,71 -> { if(muted)return;if(!audio.offer(Item(type,bytes))) { audio.clear();audio.offer(Item(type,bytes)) } }
        }
    }
    @Synchronized private fun askKey() { val now=SystemClock.elapsedRealtime();if(now-lastKeyRequest>500) { lastKeyRequest=now;requestKey() } }
    private fun videoLoop() {
        var codec:MediaCodec?=null
        try {
            val info=MediaCodec.BufferInfo()
            var queued=false
            while(running) {
                val item=video.poll(4,java.util.concurrent.TimeUnit.MILLISECONDS)
                if(item?.type==1) {
                    codec?.stop();codec?.release();codec=null
                    val input=DataInputStream(ByteArrayInputStream(item.bytes))
                    fun parameter():ByteArray { val n=input.readInt();require(n in 1..65536 && n<=input.available());val data=ByteArray(n+4);data[3]=1;input.readFully(data,4,n);return data }
                    val sps=parameter();val pps=parameter();require(input.available()==0)
                    val format=MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC,width,height)
                    format.setByteBuffer("csd-0",ByteBuffer.wrap(sps));format.setByteBuffer("csd-1",ByteBuffer.wrap(pps))
                    format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE,4*1024*1024)
                    val made=MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
                    try { if(made.codecInfo.getCapabilitiesForType(MediaFormat.MIMETYPE_VIDEO_AVC).isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency))format.setInteger(MediaFormat.KEY_LOW_LATENCY,1)
                        made.configure(format,surface,null,0);made.start();codec=made;needKey=true
                    } catch(e:Exception) { made.release();throw e }
                } else if(item?.type==2) {
                    queued=true
                    val pair=Wire.avcc(item.bytes)
                    val active=codec
                    if(active==null || (needKey&&!pair.second)) { askKey();continue }
                    val index=active.dequeueInputBuffer(30000)
                    if(index>=0) {
                        val buffer=active.getInputBuffer(index)!!
                        if(pair.first.size>buffer.capacity())throw IOException("Video frame exceeds decoder capacity")
                        buffer.clear();buffer.put(pair.first)
                        active.queueInputBuffer(index,0,pair.first.size,System.nanoTime()/1000,0);needKey=false
                    } else { needKey=true;askKey() }
                }
                val active=codec ?: continue
                var wait=if(queued)8000L else 0L;queued=false
                while(running) {
                    val index=active.dequeueOutputBuffer(info,wait);wait=0L
                    if(index==MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) { val f=active.outputFormat;size(f.getInteger(MediaFormat.KEY_WIDTH),f.getInteger(MediaFormat.KEY_HEIGHT)) }
                    else if(index>=0){active.releaseOutputBuffer(index,true);videoFramesRendered++}
                    else break
                }
            }
        } catch(_:InterruptedException) {} catch(e:Exception) { if(running)error("Video decoder: ${e.message}") }
        finally { runCatching{codec?.stop()};runCatching{codec?.release()} }
    }
    private fun audioLoop() {
        var codec:MediaCodec?=null;var track:AudioTrack?=null
        try {
            val min=AudioTrack.getMinBufferSize(48000,AudioFormat.CHANNEL_OUT_STEREO,AudioFormat.ENCODING_PCM_16BIT)
            track=AudioTrack.Builder().setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
                .setAudioFormat(AudioFormat.Builder().setSampleRate(48000).setChannelMask(AudioFormat.CHANNEL_OUT_STEREO).setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
                .setTransferMode(AudioTrack.MODE_STREAM).setBufferSizeInBytes(maxOf(min,19200)).setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY).build()
            track.play();val info=MediaCodec.BufferInfo()
            while(running) {
                val item=audio.take()
                if(item.type==71) {
                    val bytes=item.bytes;require(bytes.size in 7..20486 && String(bytes,0,4,Charsets.US_ASCII)=="AAC1")
                    val offset=6+((bytes[4].toInt() and 255)*256+(bytes[5].toInt() and 255));require(offset<bytes.size && offset<=4102)
                    audioPackets++;if(codec==null) { val f=MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC,48000,2);f.setInteger(MediaFormat.KEY_AAC_PROFILE,2);f.setByteBuffer("csd-0",ByteBuffer.wrap(byteArrayOf(0x11,0x90.toByte())))
                        codec=MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_AUDIO_AAC);codec.configure(f,null,null,0);codec.start() }
                    val index=codec.dequeueInputBuffer(10000)
                    if(index>=0) { val b=codec.getInputBuffer(index)!!;b.clear();b.put(bytes,offset,bytes.size-offset);codec.queueInputBuffer(index,0,bytes.size-offset,System.nanoTime()/1000,0) }
                    while(running) { val out=codec.dequeueOutputBuffer(info,1000);if(out<0)break;val data=codec.getOutputBuffer(out)!!;data.position(info.offset);data.limit(info.offset+info.size);track.write(data,info.size,AudioTrack.WRITE_BLOCKING);codec.releaseOutputBuffer(out,false) }
                } else {
                    val data=ByteBuffer.wrap(item.bytes).order(ByteOrder.BIG_ENDIAN);require(data.remaining()>=12)
                    val rate=data.int;val frames=data.int;val channels=data.int;val sampleBytes=if(item.type==70)2 else 4
                    require(rate==48000&&channels==2&&frames in 1..8192&&data.remaining()==frames*2*sampleBytes)
                    val pcm=ShortArray(frames*2);data.order(ByteOrder.LITTLE_ENDIAN)
                    if(item.type==70){val left=ShortArray(frames){data.short};for(i in 0 until frames){pcm[i*2]=left[i];pcm[i*2+1]=data.short}}
                    else { val left=FloatArray(frames){data.float};for(i in 0 until frames) { val r=data.float;pcm[i*2]=(left[i].coerceIn(-1f,1f)*32767).toInt().toShort();pcm[i*2+1]=(r.coerceIn(-1f,1f)*32767).toInt().toShort() } }
                    audioPackets++;audioFrames+=frames;var peak=0;for(v in pcm){val a=abs(v.toInt());if(a>peak)peak=a};audioPeak=peak/32767f
                    track.write(pcm,0,pcm.size,AudioTrack.WRITE_BLOCKING);audioUnderruns=track.underrunCount
                }
            }
        } catch(_:InterruptedException) {} catch(e:Exception) { if(running)error("Audio: ${e.message}") }
        finally { runCatching{codec?.stop()};runCatching{codec?.release()};runCatching{track?.pause();track?.flush();track?.release()} }
    }
    override fun close() { running=false;videoThread.interrupt();audioThread.interrupt();video.clear();audio.clear() }
}
