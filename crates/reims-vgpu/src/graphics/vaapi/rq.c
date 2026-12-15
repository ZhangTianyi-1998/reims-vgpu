#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#include <windows.h>
#include <initguid.h>
#include <dxgi.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <vpl/mfxvideo.h>
#include <vpl/mfxdispatcher.h>

#define VPL_FUNCTIONS(X)             \
    X(MFXLoad)                       \
    X(MFXUnload)                     \
    X(MFXCreateConfig)               \
    X(MFXSetConfigFilterProperty)     \
    X(MFXCreateSession)              \
    X(MFXClose)                      \
    X(MFXVideoENCODE_Init)           \
    X(MFXVideoENCODE_GetVideoParam)  \
    X(MFXVideoENCODE_EncodeFrameAsync) \
    X(MFXVideoCORE_SyncOperation)    \
    X(MFXVideoENCODE_Close)

typedef struct {
    HMODULE library;
#define FIELD(name) __typeof__(&name) name;
    VPL_FUNCTIONS(FIELD)
#undef FIELD
    mfxLoader loader;
    mfxSession session;
    mfxFrameSurface1 surface;
    mfxBitstream packet;
} Encoder;

void rq_close(void *context) {
    Encoder *e = context;
    if (e->session) {
        e->MFXVideoENCODE_Close(e->session);
        e->MFXClose(e->session);
    }
    if (e->loader) e->MFXUnload(e->loader);
    if (e->library) FreeLibrary(e->library);
    free(e->surface.Data.Y);
    free(e->packet.Data);
    free(e);
}

// DXGIAdapterIndex restricts oneVPL to the Vulkan adapter without disabling
// fast session creation. The full DeviceLUID filter enumerates every runtime.
static mfxStatus adapter_index(const uint8_t luid[8], mfxU32 *index) {
    HMODULE dxgi = LoadLibraryExW(L"dxgi.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!dxgi) return MFX_ERR_NOT_FOUND;
    __typeof__(&CreateDXGIFactory1) create =
        (__typeof__(&CreateDXGIFactory1))GetProcAddress(dxgi, "CreateDXGIFactory1");
    IDXGIFactory1 *factory = NULL;
    mfxStatus status = MFX_ERR_NOT_FOUND;
    if (create && SUCCEEDED(create(&IID_IDXGIFactory1, (void **)&factory))) {
        for (UINT i = 0;; ++i) {
            IDXGIAdapter1 *adapter;
            if (FAILED(IDXGIFactory1_EnumAdapters1(factory, i, &adapter))) break;
            DXGI_ADAPTER_DESC1 desc;
            HRESULT hr = IDXGIAdapter1_GetDesc1(adapter, &desc);
            IDXGIAdapter1_Release(adapter);
            if (SUCCEEDED(hr) && desc.VendorId == 0x8086 &&
                memcmp(&desc.AdapterLuid, luid, sizeof(desc.AdapterLuid)) == 0) {
                *index = i;
                status = MFX_ERR_NONE;
                break;
            }
        }
        IDXGIFactory1_Release(factory);
    }
    FreeLibrary(dxgi);
    return status;
}

static mfxStatus start_session(Encoder *e, const uint8_t luid[8]) {
    mfxU32 index;
    mfxStatus status = adapter_index(luid, &index);
    if (status != MFX_ERR_NONE) return status;
    e->library = LoadLibraryExW(L"libvpl.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!e->library) return MFX_ERR_NOT_FOUND;
#define LOAD(name) \
    e->name = (__typeof__(&name))GetProcAddress(e->library, #name); \
    if (!e->name) return MFX_ERR_NOT_IMPLEMENTED;
    VPL_FUNCTIONS(LOAD)
#undef LOAD
    e->loader = e->MFXLoad();
    if (!e->loader) return MFX_ERR_NOT_INITIALIZED;
    mfxConfig config = e->MFXCreateConfig(e->loader);
    if (!config) return MFX_ERR_MEMORY_ALLOC;
    mfxVariant v = {0};
    v.Version.Version = MFX_VARIANT_VERSION;
    v.Type = MFX_VARIANT_TYPE_PTR;
    v.Data.Ptr = (void *)"mfx-gen";
    mfxStatus rc = e->MFXSetConfigFilterProperty(config, (const mfxU8 *)"mfxImplDescription.ImplName", v);
    if (rc != MFX_ERR_NONE) return rc;
    const struct { const char *name; mfxU32 value; } filters[] = {
        {"mfxImplDescription.Impl", MFX_IMPL_TYPE_HARDWARE},
        {"mfxImplDescription.AccelerationMode", MFX_ACCEL_MODE_VIA_D3D11},
        {"mfxImplDescription.VendorID", 0x8086},
        {"DXGIAdapterIndex", index},
    };
    for (size_t i = 0; i < sizeof(filters) / sizeof(filters[0]); ++i) {
        v.Type = MFX_VARIANT_TYPE_U32;
        v.Data.U32 = filters[i].value;
        rc = e->MFXSetConfigFilterProperty(config, (const mfxU8 *)filters[i].name, v);
        if (rc != MFX_ERR_NONE) return rc;
    }
    return e->MFXCreateSession(e->loader, 0, &e->session);
}

void *rq_open(const uint8_t luid[8], uint32_t width, uint32_t height, uint32_t profile, uint32_t level,
              uint32_t fps_n, uint32_t fps_d, uint32_t full_range, int32_t *status) {
    *status = MFX_ERR_INVALID_VIDEO_PARAM;
    Encoder *e = calloc(1, sizeof(*e));
    if (!e) {
        *status = MFX_ERR_MEMORY_ALLOC;
        return NULL;
    }
    *status = start_session(e, luid);
    if (*status != MFX_ERR_NONE) goto fail;
    mfxVideoParam p = {0};
    p.AsyncDepth = 1;
    p.IOPattern = MFX_IOPATTERN_IN_SYSTEM_MEMORY;
    p.mfx.CodecId = MFX_CODEC_AVC;
    p.mfx.CodecProfile = profile == 66 ? MFX_PROFILE_AVC_CONSTRAINED_BASELINE : profile;
    p.mfx.CodecLevel = level;
    p.mfx.LowPower = MFX_CODINGOPTION_ON;
    p.mfx.TargetUsage = MFX_TARGETUSAGE_BALANCED;
    p.mfx.GopPicSize = UINT16_MAX;
    p.mfx.GopRefDist = 1;
    p.mfx.GopOptFlag = MFX_GOP_CLOSED;
    p.mfx.NumRefFrame = 1;
    p.mfx.FrameInfo = (mfxFrameInfo){
        .FourCC = MFX_FOURCC_NV12, .ChromaFormat = MFX_CHROMAFORMAT_YUV420,
        .PicStruct = MFX_PICSTRUCT_PROGRESSIVE,
        .Width = (width + 15) & ~15u, .Height = (height + 15) & ~15u,
        .CropW = width, .CropH = height,
        .FrameRateExtN = fps_n, .FrameRateExtD = fps_d
    };
    mfxExtVideoSignalInfo signal = {0};
    signal.Header.BufferId = MFX_EXTBUFF_VIDEO_SIGNAL_INFO;
    signal.Header.BufferSz = sizeof(signal);
    signal.VideoFormat = 5;
    signal.VideoFullRange = full_range;
    mfxExtCodingOption2 options2 = {0};
    options2.Header.BufferId = MFX_EXTBUFF_CODING_OPTION2;
    options2.Header.BufferSz = sizeof(options2);
    options2.AdaptiveI = MFX_CODINGOPTION_OFF;
    options2.RepeatPPS = MFX_CODINGOPTION_OFF;
    mfxExtBuffer *options[] = { &signal.Header, &options2.Header };
    p.ExtParam = options;
    p.NumExtParam = 2;
    // AppleGVA controls the rate and supplies the actual QP with each picture.
    p.mfx.RateControlMethod = MFX_RATECONTROL_CQP;
    p.mfx.QPI = p.mfx.QPP = p.mfx.QPB = 26;
    *status = e->MFXVideoENCODE_Init(e->session, &p);
    if (*status < 0 || *status == MFX_WRN_PARTIAL_ACCELERATION) goto fail;
    *status = e->MFXVideoENCODE_GetVideoParam(e->session, &p);
    if (*status != MFX_ERR_NONE) goto fail;
    if (p.mfx.GopRefDist != 1 || (p.mfx.CodecProfile & 255) != profile ||
        (level && p.mfx.CodecLevel != level) || p.mfx.CodecLevel > MFX_LEVEL_AVC_52 ||
        p.mfx.RateControlMethod != MFX_RATECONTROL_CQP ||
        p.mfx.FrameInfo.CropW != width || p.mfx.FrameInfo.CropH != height) {
        *status = MFX_ERR_INCOMPATIBLE_VIDEO_PARAM;
        goto fail;
    }
    e->surface.Info = p.mfx.FrameInfo;
    const uint32_t pitch = (p.mfx.FrameInfo.Width + 63u) & ~63u;
    const uint32_t area = pitch * p.mfx.FrameInfo.Height;
    e->surface.Data.Y = calloc(area * 3 / 2, 1);
    e->packet.MaxLength = area * 2 + 65536;
    e->packet.Data = malloc(e->packet.MaxLength);
    if (!e->surface.Data.Y || !e->packet.Data) {
        *status = MFX_ERR_MEMORY_ALLOC;
        goto fail;
    }
    e->surface.Data.UV = e->surface.Data.Y + area;
    memset(e->surface.Data.UV, 128, area / 2);
    e->surface.Data.Pitch = pitch;
    return e;
fail:
    rq_close(e);
    return NULL;
}

int32_t rq_frame(void *context, const uint8_t *y, uint32_t y_stride,
                 const uint8_t *uv, uint32_t uv_stride, uint32_t force_key, uint32_t qp,
                 const uint8_t **out, uint32_t *length, uint32_t *key) {
    Encoder *e = context;
    mfxFrameSurface1 *s = &e->surface;
    if (s->Data.Locked) return MFX_ERR_LOCK_MEMORY;
    if (y_stride < s->Info.CropW || uv_stride < s->Info.CropW) return MFX_ERR_INVALID_VIDEO_PARAM;
    for (size_t row = 0; row < s->Info.CropH; ++row)
        memcpy(s->Data.Y + s->Data.Pitch * row, y + y_stride * row, s->Info.CropW);
    for (size_t row = 0; row < s->Info.CropH / 2; ++row)
        memcpy(s->Data.UV + s->Data.Pitch * row, uv + uv_stride * row, s->Info.CropW);
    mfxEncodeCtrl control = {0};
    if (force_key) control.FrameType = MFX_FRAMETYPE_I | MFX_FRAMETYPE_IDR | MFX_FRAMETYPE_REF;
    control.QP = qp;
    e->packet.DataLength = e->packet.DataOffset = 0;
    mfxSyncPoint sync = NULL;
    mfxStatus result = e->MFXVideoENCODE_EncodeFrameAsync(e->session, &control, s, &e->packet, &sync);
    if (result < 0) return result;
    if (!sync) return result ? result : MFX_ERR_MORE_DATA;
    result = e->MFXVideoCORE_SyncOperation(e->session, sync, 3000);
    if (result != MFX_ERR_NONE) return result;
    *out = e->packet.Data + e->packet.DataOffset;
    *length = e->packet.DataLength;
    *key = (e->packet.FrameType & MFX_FRAMETYPE_IDR) != 0;
    return MFX_ERR_NONE;
}
