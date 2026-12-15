//! Intel oneVPL encoder for x86 AppleGVA. VA-on-D3D12 remains the decoder.
//! The guest chooses a QP per frame, including for VideoToolbox rate-controlled sessions.

use std::ffi::c_void;
use std::ptr::NonNull;
use std::sync::Arc;

use reims_vgpu_graphics::ops::video::{
    RGFX_VIDEO_PICTURE_I, RGFX_VIDEO_PICTURE_P, RGFX_VIDEO_RATE_CQP, RgfxVideoEncodeSettings,
};
use reims_vgpu_graphics::wire::{
    RGFX_VIDEO_CODEC_H264, RGFX_VIDEO_ENCODE, RGFX_VIDEO_FORMAT_NV12, RGFX_VIDEO_H264_BASELINE,
    RGFX_VIDEO_H264_HIGH, RGFX_VIDEO_H264_MAIN, RgfxVideoCodecCaps, RgfxVideoEncodeCaps,
};
use reims_vgpu_vulkan::core::platform::Platform;
use reims_vgpu_vulkan::core::sync::Mutex;

use super::super::video_host::{
    BackendError, EncodeFrame, EncodeSource, Encoded, FrameSource, HostEncodedFrame, HostEncoder,
    SourcePlane,
};

unsafe extern "C" {
    fn rq_open(
        luid: *const u8,
        width: u32,
        height: u32,
        profile: u32,
        level: u32,
        fps_n: u32,
        fps_d: u32,
        full_range: u32,
        status: *mut i32,
    ) -> *mut c_void;
    fn rq_frame(
        context: *mut c_void,
        y: *const u8,
        y_stride: u32,
        uv: *const u8,
        uv_stride: u32,
        force_key: u32,
        qp: u32,
        out: *mut *const u8,
        length: *mut u32,
        key: *mut u32,
    ) -> i32;
    fn rq_close(context: *mut c_void);
}

const PROFILES: [(u32, u32); 3] = [
    (RGFX_VIDEO_H264_BASELINE, 66),
    (RGFX_VIDEO_H264_MAIN, 77),
    (RGFX_VIDEO_H264_HIGH, 100),
];
const MIN: [u32; 2] = [128, 96];
// VideoToolbox also opens a 3840x2160 context when requesting low latency at 720p.
const MAX: [u32; 2] = [4096, 2304];
// The SPS at this extent and 30 fps signals level_idc 52 on all three profiles.
const MAX_LEVEL: u32 = 52;

#[derive(Clone, Copy, PartialEq, Eq)]
struct Config {
    luid: [u8; 8],
    level: u32,
    width: u32,
    height: u32,
    profile: u32,
    fps: (u32, u32),
    full: bool,
}

struct Encoder {
    context: NonNull<c_void>,
    config: Config,
}

// SAFETY: Each session exclusively owns its oneVPL context. The session lock
// serializes all use, including copying the access unit before the next call.
unsafe impl Send for Encoder {}

impl Drop for Encoder {
    fn drop(&mut self) {
        // SAFETY: sole owner of a successfully opened context.
        unsafe { rq_close(self.context.as_ptr()) }
    }
}

impl Encoder {
    fn open(config: Config) -> Result<Self, BackendError> {
        let mut status = 0;
        // SAFETY: the eight-byte LUID and the writable status live through rq_open.
        let raw = unsafe {
            rq_open(
                config.luid.as_ptr(),
                config.width,
                config.height,
                config.profile,
                config.level,
                config.fps.0,
                config.fps.1,
                u32::from(config.full),
                &mut status,
            )
        };
        let context = NonNull::new(raw).ok_or_else(|| format!("oneVPL AVC init: {status}"))?;
        Ok(Self { context, config })
    }

    fn picture(
        &mut self,
        source: &EncodeSource,
        force: bool,
        qp: u32,
        index: u64,
        out: &mut [u8],
    ) -> Result<Encoded, BackendError> {
        let (mut data, mut len, mut key) = (std::ptr::null(), 0, 0);
        let y = source.luma;
        let uv = source.chroma;
        // SAFETY: FrameSource::host holds the checked NV12 rows through this synchronous
        // call. rq_frame copies them into session-owned storage before GPU submission.
        let status = unsafe {
            rq_frame(
                self.context.as_ptr(),
                y.at,
                y.bytes_per_row.try_into()?,
                uv.at,
                uv.bytes_per_row.try_into()?,
                u32::from(force),
                qp.max(1),
                &mut data,
                &mut len,
                &mut key,
            )
        };
        if status != 0 || len == 0 {
            return Err(format!("oneVPL AVC frame {index}: status {status}, {len} bytes").into());
        }
        let overflow = len as usize > out.len();
        if !overflow {
            // SAFETY: after a successful sync the bitstream stays valid until the next
            // mutable call or close. The destination is separate guest-owned memory.
            let bytes = unsafe { std::slice::from_raw_parts(data, len as usize) };
            out[..bytes.len()].copy_from_slice(bytes);
        }
        Ok(Encoded {
            size: u64::from(len),
            overflow,
            keyframe: key != 0,
            parameter_sets: key != 0,
            frame_index: index,
            picture_type: if key != 0 {
                RGFX_VIDEO_PICTURE_I
            } else {
                RGFX_VIDEO_PICTURE_P
            },
        })
    }
}

/// Only offer profiles that produced an IDR on this host at the advertised maximum.
pub(super) fn probe(luid: [u8; 8]) -> Option<RgfxVideoCodecCaps> {
    let [width, height] = MAX;
    let pixels = width as usize * height as usize;
    let input = vec![128; pixels];
    let mut out = vec![0; pixels];
    let luma = SourcePlane {
        at: input.as_ptr(),
        bytes_per_row: width as usize,
        row_bytes: width as usize,
        rows: height as usize,
    };
    let source = EncodeSource {
        luma,
        chroma: SourcePlane {
            rows: luma.rows / 2,
            ..luma
        },
        width,
        height,
    };
    let mut profiles = 0;
    for (bit, profile) in PROFILES {
        let cfg = Config {
            luid,
            level: MAX_LEVEL,
            width,
            height,
            profile,
            fps: (30, 1),
            full: true,
        };
        match Encoder::open(cfg).and_then(|mut e| e.picture(&source, true, 26, 0, &mut out)) {
            Ok(frame) if frame.keyframe && !frame.overflow => profiles |= bit,
            Ok(_) => log::info!("oneVPL AVC {profile}: no complete IDR"),
            Err(e) => log::info!("oneVPL AVC {profile}: {e}"),
        }
    }
    log::info!(
        "hardware video: oneVPL QSV H.264 CQP profiles={profiles:#x}, NV12 up to {width}x{height}"
    );
    (profiles != 0).then_some(RgfxVideoCodecCaps {
        codec: RGFX_VIDEO_CODEC_H264,
        direction: RGFX_VIDEO_ENCODE,
        profiles,
        formats: RGFX_VIDEO_FORMAT_NV12,
        max_level: MAX_LEVEL,
        min_size: MIN,
        max_size: MAX,
        max_dpb_pictures: 2,
        max_references: 1,
        ..RgfxVideoCodecCaps::default()
    })
}

pub(super) fn encode_caps() -> RgfxVideoEncodeCaps {
    RgfxVideoEncodeCaps {
        rate_controls: 1 << RGFX_VIDEO_RATE_CQP,
        ..Default::default()
    }
}

pub(super) struct Qsv {
    luid: [u8; 8],
    profiles: u32,
    settings: Option<RgfxVideoEncodeSettings>,
    encoder: Arc<Mutex<Option<Encoder>>>,
}

impl Qsv {
    pub(super) fn new(luid: [u8; 8], profiles: u32) -> Self {
        Self {
            luid,
            profiles,
            settings: None,
            encoder: Arc::new(Mutex::new(None)),
        }
    }
}

struct Frame {
    luid: [u8; 8],
    encoder: Arc<Mutex<Option<Encoder>>>,
    settings: RgfxVideoEncodeSettings,
    frame: EncodeFrame,
}

impl<P: Platform> HostEncoder<P> for Qsv {
    fn check(&self, s: &RgfxVideoEncodeSettings) -> Result<(), BackendError> {
        if s.profile & self.profiles == 0
            || s.rate_control != RGFX_VIDEO_RATE_CQP
            || s.level > MAX_LEVEL
            || s.b_frames != 0
            || s.qp_i > 51
            || s.qp_p > 51
            || !(MIN[0]..=MAX[0]).contains(&s.width)
            || !(MIN[1]..=MAX[1]).contains(&s.height)
        {
            return Err("oneVPL AVC: unsupported profile, rate, QP, frame order or size".into());
        }
        Ok(())
    }

    fn encode(&mut self, frame: EncodeFrame) -> Result<Box<dyn HostEncodedFrame<P>>, BackendError> {
        if frame.in_place {
            return Err("oneVPL AVC cannot replace a reference picture".into());
        }
        self.settings = frame.settings.or(self.settings);
        Ok(Box::new(Frame {
            luid: self.luid,
            encoder: Arc::clone(&self.encoder),
            settings: self.settings.ok_or("oneVPL AVC: missing settings")?,
            frame,
        }))
    }
}

impl<P: Platform> HostEncodedFrame<P> for Frame {
    fn finish(
        self: Box<Self>,
        source: &mut FrameSource<'_, P>,
        out: &mut [u8],
    ) -> Result<Encoded, BackendError> {
        let host = source.host()?;
        let s = self.settings;
        let profile = PROFILES
            .iter()
            .find(|(bit, _)| *bit == s.profile)
            .ok_or("oneVPL AVC: unknown profile")?
            .1;
        let config = Config {
            luid: self.luid,
            level: s.level,
            width: host.width,
            height: host.height,
            profile,
            fps: match (s.frame_rate_num, s.frame_rate_den) {
                (0, _) | (_, 0) => (30, 1),
                fps => fps,
            },
            full: s.full_range != 0,
        };
        let mut session = self.encoder.lock();
        let restart = session.as_ref().is_none_or(|e| e.config != config);
        let force = self.frame.force_keyframe || restart;
        if restart {
            *session = Some(Encoder::open(config)?);
        }
        let qp = if force { s.qp_i } else { s.qp_p };
        let encoded = session.as_mut().ok_or("oneVPL AVC: no session")?.picture(
            &host,
            force,
            qp,
            self.frame.frame_index,
            out,
        );
        // A lost reference or an unfinished device operation requires a fresh IDR.
        if !matches!(&encoded, Ok(frame) if !frame.overflow) {
            *session = None;
        }
        encoded
    }
}

#[test]
#[ignore = "requires an Intel adapter with VA-on-D3D12 and oneVPL AVC"]
fn qsv_encodes_on_the_selected_adapter() {
    use reims_vgpu_vulkan::RtPlatform;

    let platform = Arc::new(RtPlatform::new());
    crate::entry::run(|_| {
        let device = platform.system_default_device().expect("an rt device");
        let runtime = crate::video::runtime::PlatformRuntime::of(&platform);
        let video = super::open_on_rt(&device, runtime).expect("VA-on-D3D12");
        let caps = video.caps();
        let avc = caps
            .iter()
            .find(|c| c.direction == RGFX_VIDEO_ENCODE && c.codec == RGFX_VIDEO_CODEC_H264)
            .expect("oneVPL must have encoded an IDR on the selected device");
        assert_eq!(avc.max_level, MAX_LEVEL);
        assert_eq!(avc.max_size, MAX);
        assert_eq!(
            video.encode_caps(avc).rate_controls,
            1 << RGFX_VIDEO_RATE_CQP
        );
        assert!(video.session(avc.codec, avc.direction).is_some());

        let input = vec![128; 1280 * 720];
        let mut out = vec![0; input.len()];
        let luma = SourcePlane {
            at: input.as_ptr(),
            bytes_per_row: 1280,
            row_bytes: 1280,
            rows: 720,
        };
        let source = EncodeSource {
            luma,
            chroma: SourcePlane { rows: 360, ..luma },
            width: 1280,
            height: 720,
        };
        let luid = device.host_gpu().luid.unwrap();
        for (bit, profile) in PROFILES {
            if avc.profiles & bit == 0 {
                continue;
            }
            let mut enc = Encoder::open(Config {
                luid,
                level: 31,
                width: 1280,
                height: 720,
                profile,
                fps: (30, 1),
                full: true,
            })
            .unwrap();
            for i in 0..12 {
                let idr = i == 0 || i == 7;
                let picture = enc.picture(&source, idr, 26, i, &mut out).unwrap();
                assert!(picture.size > 0 && !picture.overflow);
                assert_eq!(picture.keyframe, idr);
                assert_eq!(picture.frame_index, i);
            }
        }
    });
}
