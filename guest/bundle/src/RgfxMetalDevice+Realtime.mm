// Opt-in H.264 adapter for x86 guests. Interface layout follows WebKit's
// CMBaseObjectSPI and mickys/nvenc's VideoToolbox adapter (see LICENSE.nvenc).
// VideoToolbox selection can request LLRC even when AppleGVA refuses that
// usage. Use the ordinary hardware encoder with no reordering and drain each
// picture so a static desktop need not change again to release a frame.
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include <algorithm>
#include <os/log.h>
#include "CMBaseObjectSPI.h"
#include "reims_graphics_wire.h"

extern "C" {
CMBaseClassID VTVideoEncoderGetClassID(void);
OSStatus VTRegisterVideoEncoderWithInfo(FourCharCode, CFDictionaryRef, void *);
OSStatus VTEncoderSessionSetPixelBufferAttributes(void *, CFDictionaryRef);
OSStatus VTEncoderSessionEmitEncodedFrame(void *, void *, OSStatus, VTEncodeInfoFlags,
                                          CMSampleBufferRef);
}

namespace
{
using Instance = CMBaseObjectRef;
#pragma pack(push, 4)
struct AVCClass {
	uint32_t version;
	OSStatus (*start)(Instance, void *, CMVideoDimensions);
	OSStatus (*submit)(Instance, void *, CVImageBufferRef, CMTime, CMTime, CFDictionaryRef,
	                   VTEncodeInfoFlags *);
	OSStatus (*complete)(Instance, CMTime);
	OSStatus (*supported)(Instance, CFDictionaryRef *);
	void *reserved[8];
};
#pragma pack(pop)
struct AVCVTable {
	CMBaseVTable base;
	const AVCClass *encoder;
};
struct Session {
	void *output;
	VTCompressionSessionRef hardware;
};
Session *session(Instance obj)
{
	return static_cast<Session *>(CMBaseObjectGetDerivedStorage(obj));
}
void deliver(void *ref, void *frame, OSStatus code, VTEncodeInfoFlags flags,
             CMSampleBufferRef sample)
{
	auto *s = static_cast<Session *>(ref);
	const OSStatus result = VTEncoderSessionEmitEncodedFrame(s->output, frame, code, flags, sample);
	if (code || result)
		os_log_error(OS_LOG_DEFAULT, "ReimsAVC callback %d, emit %d", (int)code, (int)result);
}
OSStatus start(Instance obj, void *output, CMVideoDimensions size)
{
	Session *s = session(obj);
	s->output = output;
	NSDictionary *attrs = @{
		(__bridge id)kCVPixelBufferWidthKey : @(size.width),
		(__bridge id)kCVPixelBufferHeightKey : @(size.height),
		(__bridge id)kCVPixelBufferPixelFormatTypeKey : @[
			@(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
			@(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
		],
		(__bridge id)kCVPixelBufferIOSurfacePropertiesKey : @{}
	};
	OSStatus code =
	    VTEncoderSessionSetPixelBufferAttributes(output, (__bridge CFDictionaryRef)attrs);
	if (code)
		return code;
	// Pick the regular AppleGVA encoder by ID. Automatic selection here would
	// choose this encoder again.
	NSDictionary *spec = @{
		(__bridge id)
		kVTVideoEncoderSpecification_EncoderID : @"com.apple.videotoolbox.videoencoder.h264.gva",
		(__bridge id)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder : @YES
	};
	code = VTCompressionSessionCreate(NULL, size.width, size.height, kCMVideoCodecType_H264,
	                                  (__bridge CFDictionaryRef)spec, NULL, NULL, deliver, s,
	                                  &s->hardware);
	if (code)
		return code;
	code = VTSessionSetProperty(s->hardware, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
	if (code)
		return code;
	return VTSessionSetProperty(s->hardware, kVTCompressionPropertyKey_AllowFrameReordering,
	                            kCFBooleanFalse);
}
OSStatus complete(Instance obj, CMTime time)
{
	auto inner = session(obj)->hardware;
	return inner ? VTCompressionSessionCompleteFrames(inner, time) : noErr;
}
OSStatus submit(Instance obj, void *frame, CVImageBufferRef image, CMTime pts, CMTime duration,
                CFDictionaryRef props, VTEncodeInfoFlags *flags)
{
	VTCompressionSessionRef inner = session(obj)->hardware;
	OSStatus code =
	    VTCompressionSessionEncodeFrame(inner, image, pts, duration, props, frame, flags);
	if (code)
		return code;
	// A submitted frame's context belongs to its callback, including when
	// draining fails. Do not ask the caller to submit it a second time.
	code = VTCompressionSessionCompleteFrames(inner, CMTIME_IS_NUMERIC(pts) ? pts : kCMTimeInvalid);
	if (code)
		os_log_error(OS_LOG_DEFAULT, "ReimsAVC drain %d", (int)code);
	return noErr;
}
OSStatus supported(Instance obj, CFDictionaryRef *out)
{
	auto inner = session(obj)->hardware;
	if (inner)
		return VTSessionCopySupportedPropertyDictionary(inner, out);
	*out = (__bridge_retained CFDictionaryRef) @{};
	return noErr;
}
OSStatus get(Instance obj, CFStringRef key, CFAllocatorRef alloc, void *out)
{
	auto *result = static_cast<CFTypeRef *>(out);
	if (CFEqual(key, kVTCompressionPropertyKey_RealTime)) {
		*result = CFRetain(kCFBooleanTrue);
		return noErr;
	}
	if (CFEqual(key, kVTCompressionPropertyKey_AllowFrameReordering)) {
		*result = CFRetain(kCFBooleanFalse);
		return noErr;
	}
	if (CFEqual(key, kVTCompressionPropertyKey_EncoderID)) {
		*result = CFRetain(CFSTR("org.reims.h264.realtime"));
		return noErr;
	}
	auto inner = session(obj)->hardware;
	return inner ? VTSessionCopyProperty(inner, key, alloc, result) : kVTPropertyNotSupportedErr;
}
OSStatus set(Instance obj, CFStringRef key, CFTypeRef value)
{
	if (CFEqual(key, kVTCompressionPropertyKey_AllowFrameReordering))
		return value && CFEqual(value, kCFBooleanFalse) ? noErr : kVTParameterErr;
	if (CFEqual(key, kVTCompressionPropertyKey_RealTime))
		return value && CFEqual(value, kCFBooleanTrue) ? noErr : kVTParameterErr;
	auto inner = session(obj)->hardware;
	return inner ? VTSessionSetProperty(inner, key, value) : kVTPropertyNotSupportedErr;
}
OSStatus stop(Instance obj)
{
	Session *s = session(obj);
	if (!s->hardware)
		return noErr;
	VTCompressionSessionInvalidate(s->hardware);
	CFRelease(s->hardware);
	s->hardware = NULL;
	return noErr;
}
void finalize(Instance obj)
{
	stop(obj);
}
CFStringRef description(Instance)
{
	return CFSTR("Reims real-time AVC");
}

// The two CoreMedia tables use four-byte packing. Align their function pointers.
static const struct alignas(8) {
	uint32_t pad;
	CMBaseClass cls;
} base = {0,
          {1, sizeof(Session), nullptr, stop, finalize, description, get, set, nullptr, nullptr}};
static const struct alignas(8) {
	uint32_t pad;
	AVCClass cls;
} avc = {0, {1, start, submit, complete, supported, {}}};
static const AVCVTable table = {{nullptr, &base.cls}, &avc.cls};
OSStatus create(FourCharCode codec, CFAllocatorRef alloc, Instance *out)
{
	if (codec != kCMVideoCodecType_H264)
		return kVTCouldNotFindVideoEncoderErr;
	OSStatus code = CMDerivedObjectCreate(alloc, &table.base, VTVideoEncoderGetClassID(), out);
	if (!code)
		*session(*out) = {};
	return code;
}
} // namespace

void RgfxRegisterRealtimeAVC(const RgfxVideoCaps &caps)
{
	// RgfxMetalDevice clamps codec_count when it reads the device region.
	if (std::none_of(caps.codecs, caps.codecs + caps.codec_count, [](const auto &c) {
		    return c.codec == RGFX_VIDEO_CODEC_H264 && c.direction == RGFX_VIDEO_ENCODE;
	    }))
		return;

	static dispatch_once_t once;
	dispatch_once(&once, ^{
	  if (!CFPreferencesGetAppBooleanValue(CFSTR("RgfxRealtimeAVC"),
		                                   kCFPreferencesCurrentApplication, nullptr))
		  return;
	  // LLRC belongs to encoder selection. Do not advertise it as a writable
	  // property or claim that the inner encoder implements Apple's mode.
	  NSDictionary *selection = @{
		  (__bridge id)kVTVideoEncoderSpecification_EnableLowLatencyRateControl : @[ @YES ],
		  (__bridge id)kVTCompressionPropertyKey_ProfileLevel : @[
			  @"H264_Baseline_AutoLevel", @"H264_Main_AutoLevel", @"H264_High_AutoLevel",
			  @"H264_ConstrainedBaseline_AutoLevel", @"H264_ConstrainedHigh_AutoLevel",
			  @"H264_Baseline_3_1", @"H264_High_3_1"
		  ]
	  };
	  NSDictionary *info = @{
		  @"CMClassImplementationID" : @"org.reims.h264.realtime",
		  @"CMClassImplementationName" : @"Reims H.264 Realtime",
		  @"VTRating" : @1100,
		  @"VTIsHardwareAccelerated" : @YES,
		  (__bridge id)kVTVideoEncoderList_SupportedSelectionProperties : selection
	  };
	  OSStatus code = VTRegisterVideoEncoderWithInfo(
		  kCMVideoCodecType_H264, (__bridge CFDictionaryRef)info, reinterpret_cast<void *>(create));
	  if (code)
		  os_log_error(OS_LOG_DEFAULT, "ReimsAVC registration %d", (int)code);
	});
}
