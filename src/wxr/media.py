"""WeChat 媒体解码：.dat (V1/V2/经典 XOR) 解密 + MultiMediaDyn (WXGF/WxAM 图片、Opus 语音) 转换。

零第三方 Python 依赖：
  * AES-128-ECB (PKCS#7) 通过 macOS 系统库 libcommonCrypto.dylib (CCCrypt) 调用；
  * WXGF / WxAM 图片与 VoiceOpus 语音通过微信包内 Resources/MultiMediaDyn.framework 调用；
  * .dat V2 密钥（xor_key + aes_key）优先通过 live wxagent (`dat_keys`) 提取并缓存在 ~/.wxr/dat_keys.json，
    也支持环境变量 WXR_DAT_AES_KEY / WXR_DAT_XOR_KEY、命令行参数或离线缓存。

CLI 用法：
    wxr media keys [--refresh]
    wxr media inspect <文件>
    wxr media decode <文件> [-o <输出>] [--xor-key ed] [--aes-key <16字节/32字符>] [--raw] [--base64]
    wxr media voice <文件> [-o <输出.wav>]
"""
from __future__ import annotations

import argparse
import base64
import ctypes
import glob
import hashlib
import io
import json
import os
import pathlib
import struct
import sys
import tempfile
import wave
from typing import Any

from . import config as cfg

DAT_V1_MAGIC = b"\x07\x08V1\x08\x07"
DAT_V2_MAGIC = b"\x07\x08V2\x08\x07"
FALLBACK_AES_KEY = "cfcd208495d565ef66e7dff9f98764da"

_K_CC_DECRYPT = 1
_K_CC_ENCRYPT = 0
_K_CC_ALG_AES = 0
_K_CC_OPT_PKCS7_ECB = 0x0001 | 0x0002  # kCCOptionPKCS7Padding | kCCOptionECBMode

_COMMON_CRYPTO = None
_MULTIMEDIA_DYN = None
_SILK_FNS: dict[str, Any] | None = None


class _SilkDecControl(ctypes.Structure):
    _fields_ = [
        ("API_sampleRate", ctypes.c_int32),
        ("frameSize", ctypes.c_int32),
        ("framesPerPacket", ctypes.c_int32),
        ("moreInternalDecoderFrames", ctypes.c_int32),
        ("inBandFECOffset", ctypes.c_int32),
    ]


class _DlInfo(ctypes.Structure):
    _fields_ = [
        ("dli_fname", ctypes.c_char_p),
        ("dli_fbase", ctypes.c_void_p),
        ("dli_sname", ctypes.c_char_p),
        ("dli_saddr", ctypes.c_void_p),
    ]


class MediaError(RuntimeError):
    """媒体解析 / 解密 / 转码失败。"""


# ---------------------------------------------------------------- CommonCrypto AES-128-ECB


def _load_common_crypto():
    global _COMMON_CRYPTO
    if _COMMON_CRYPTO is not None:
        return _COMMON_CRYPTO
    lib = ctypes.CDLL("/usr/lib/system/libcommonCrypto.dylib")
    lib.CCCrypt.argtypes = [
        ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32,
        ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p,
        ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p,
        ctypes.c_size_t, ctypes.POINTER(ctypes.c_size_t),
    ]
    lib.CCCrypt.restype = ctypes.c_int32
    _COMMON_CRYPTO = lib
    return lib


def normalize_aes_key16(key: str | bytes) -> bytes:
    """将 dat_get_aes_key 返回的 key 规范为 AES-128 的 16 字节原始密钥。

    wechat.dylib (0x52548d0) 对传入的字符串直接取前 min(len, 16) 原始字节，不足补 0；
    若传入恰好 32 位纯 hex 且非标准 32 字符 MD5 串也仅当显式 raw_bytes 才按 bytes 处理，
    默认严格与 wechat.dylib 一致取 raw UTF-8/Latin-1 前 16 字节。
    """
    if isinstance(key, str):
        raw = key.encode("latin-1", errors="ignore")
    else:
        raw = bytes(key)
    if not raw:
        raise MediaError("aes_key 为空")
    return raw[:16].ljust(16, b"\x00")


def aes_128_ecb_decrypt(key: str | bytes, ciphertext: bytes) -> bytes:
    if not ciphertext:
        return b""
    key16 = normalize_aes_key16(key)
    cc = _load_common_crypto()
    out_buf = ctypes.create_string_buffer(len(ciphertext) + 32)
    moved = ctypes.c_size_t(0)
    rc = cc.CCCrypt(
        _K_CC_DECRYPT,
        _K_CC_ALG_AES,
        _K_CC_OPT_PKCS7_ECB,
        key16,
        16,
        None,
        ciphertext,
        len(ciphertext),
        out_buf,
        len(out_buf),
        ctypes.byref(moved),
    )
    if rc != 0:
        raise MediaError(f"AES-128-ECB 解密失败 (CCCrypt rc={rc}，通常是 aes_key 不匹配)")
    return out_buf.raw[: moved.value]


def aes_128_ecb_encrypt(key: str | bytes, plaintext: bytes) -> bytes:
    key16 = normalize_aes_key16(key)
    cc = _load_common_crypto()
    out_buf = ctypes.create_string_buffer(len(plaintext) + 32)
    moved = ctypes.c_size_t(0)
    rc = cc.CCCrypt(
        _K_CC_ENCRYPT,
        _K_CC_ALG_AES,
        _K_CC_OPT_PKCS7_ECB,
        key16,
        16,
        None,
        plaintext,
        len(plaintext),
        out_buf,
        len(out_buf),
        ctypes.byref(moved),
    )
    if rc != 0:
        raise MediaError(f"AES-128-ECB 加密失败 (CCCrypt rc={rc})")
    return out_buf.raw[: moved.value]


# ---------------------------------------------------------------- MultiMediaDyn 桥接


def _multimedia_candidates() -> list[pathlib.Path]:
    out: list[pathlib.Path] = []
    env = os.environ.get("WXR_MULTIMEDIA_DYLIB")
    if env:
        out.append(pathlib.Path(env))
    rel = pathlib.Path("Contents/Resources/MultiMediaDyn.framework/Versions/A/MultiMediaDyn")
    for app in (
        pathlib.Path("/Applications/WeChat.app"),
        pathlib.Path.home() / "Applications/WeChat-wxr.app",
    ):
        out.append(app / rel)
    return out


def multimedia_dylib_path() -> pathlib.Path | None:
    for p in _multimedia_candidates():
        if p.exists():
            return p
    return None


def _load_multimedia_dyn():
    global _MULTIMEDIA_DYN
    if _MULTIMEDIA_DYN is not None:
        return _MULTIMEDIA_DYN
    path = multimedia_dylib_path()
    if path is None:
        raise MediaError("未找到 WeChat MultiMediaDyn 编解码库（可设置 WXR_MULTIMEDIA_DYLIB）")
    lib = ctypes.CDLL(str(path))
    lib.wxam_dec_isWXGF_5.argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.wxam_dec_isWXGF_5.restype = ctypes.c_int

    lib.wxam_dec_getWXGFInfo_5.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p]
    lib.wxam_dec_getWXGFInfo_5.restype = ctypes.c_int

    lib.wxam_dec_wxam2pic_5.argtypes = [
        ctypes.c_void_p,
        ctypes.c_int,
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_int32),
        ctypes.c_void_p,
    ]
    lib.wxam_dec_wxam2pic_5.restype = ctypes.c_int

    lib.VoiceOpus_ParseHeader.argtypes = [
        ctypes.c_void_p,
        ctypes.c_int,
        ctypes.POINTER(ctypes.c_int),
        ctypes.POINTER(ctypes.c_int),
    ]
    lib.VoiceOpus_ParseHeader.restype = ctypes.c_int

    lib.VoiceOpus_Create.argtypes = []
    lib.VoiceOpus_Create.restype = ctypes.c_void_p

    lib.VoiceOpus_Init.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int]
    lib.VoiceOpus_Init.restype = ctypes.c_int

    lib.VoiceOpus_Decode.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_int,
        ctypes.c_void_p,
        ctypes.c_int,
        ctypes.POINTER(ctypes.c_int),
    ]
    lib.VoiceOpus_Decode.restype = ctypes.c_int

    lib.VoiceOpus_Destroy.argtypes = [ctypes.c_void_p]
    lib.VoiceOpus_Destroy.restype = None

    _MULTIMEDIA_DYN = lib
    return lib


def is_wxgf(data: bytes) -> bool:
    if len(data) < 16:
        return False
    if data[:4] == b"wxgf":
        return True
    try:
        lib = _load_multimedia_dyn()
        return lib.wxam_dec_isWXGF_5(data, len(data)) == 0
    except MediaError:
        return False


def get_wxgf_info(data: bytes) -> dict[str, int]:
    lib = _load_multimedia_dyn()
    info = (ctypes.c_uint32 * 16)()
    rc = lib.wxam_dec_getWXGFInfo_5(data, len(data), info)
    if rc != 0:
        raise MediaError(f"wxam_dec_getWXGFInfo_5 失败 (rc={rc})")
    return {
        "width": int(info[0]),
        "height": int(info[1]),
        "frames": int(info[2]),
        "extra": int(info[3]),
    }


def wxgf_to_pic(data: bytes, fmt_mode: int = 0) -> tuple[bytes, dict[str, Any]]:
    """将 WXGF/WxAM 字节转换为标准图片 (JPEG/PNG/GIF)。"""
    lib = _load_multimedia_dyn()
    info = get_wxgf_info(data)
    w, h, frames = info["width"], info["height"], max(1, info["frames"])
    cap = min(0x3200000, max(65536, w * h * frames * 3 + 4096))
    opt = struct.pack("<IIIIQQ", int(fmt_mode), 0, 0, 0xAAAAAAAA, 0, 0)
    out_buf = ctypes.create_string_buffer(cap)
    io_len = ctypes.c_int32(cap)
    rc = lib.wxam_dec_wxam2pic_5(data, len(data), out_buf, ctypes.byref(io_len), opt)
    if rc == -0xCE and io_len.value > cap and io_len.value <= 0x3200000:
        cap = int(io_len.value) + 4096
        out_buf = ctypes.create_string_buffer(cap)
        io_len = ctypes.c_int32(cap)
        rc = lib.wxam_dec_wxam2pic_5(data, len(data), out_buf, ctypes.byref(io_len), opt)
    if rc != 0 or io_len.value <= 0:
        raise MediaError(f"wxam_dec_wxam2pic_5 转码失败 (rc={rc}, out_len={io_len.value})")
    pic = out_buf.raw[: io_len.value]
    fmt = detect_format(pic)
    return pic, {**info, "format": fmt, "bytes": len(pic)}


def voice_opus_to_pcm(
    data: bytes, *, default_sample_rate: int = 24000, default_channels: int = 1
) -> tuple[bytes, dict[str, int]]:
    """解码 WeChat `#!OPUS_RAW_V1` 语音流为 16-bit LE PCM。"""
    if len(data) < 16:
        raise MediaError("语音数据过短 (< 16 bytes)")
    lib = _load_multimedia_dyn()
    sr = ctypes.c_int(0)
    ch = ctypes.c_int(0)
    if lib.VoiceOpus_ParseHeader(data, len(data), ctypes.byref(sr), ctypes.byref(ch)) != 0:
        sample_rate = sr.value or default_sample_rate
        channels = ch.value or default_channels
    elif data.startswith(b"#!OPUS_RAW_V1"):
        sample_rate = default_sample_rate
        channels = default_channels
    else:
        raise MediaError("不是有效的 WeChat Opus (#!OPUS_RAW_V1) 语音格式")

    ctx = lib.VoiceOpus_Create()
    if not ctx:
        raise MediaError("VoiceOpus_Create 失败")
    try:
        irc = lib.VoiceOpus_Init(ctx, sample_rate, channels, 0xFA00, 0)
        if irc != 0:
            raise MediaError(f"VoiceOpus_Init 失败 (rc={irc}, sr={sample_rate}, ch={channels})")
        cap = max(8192, len(data) * 40 + 4096)
        pcm_buf = ctypes.create_string_buffer(cap)
        out_bytes = ctypes.c_int(0)
        drc = lib.VoiceOpus_Decode(ctx, data, len(data), pcm_buf, cap, ctypes.byref(out_bytes))
        if drc < 0 or out_bytes.value <= 0:
            raise MediaError(f"VoiceOpus_Decode 失败 (rc={drc}, out_bytes={out_bytes.value})")
        pcm = pcm_buf.raw[: out_bytes.value]
        duration_ms = int(round(len(pcm) * 1000.0 / (sample_rate * channels * 2)))
        return pcm, {
            "sample_rate": int(sample_rate),
            "channels": int(channels),
            "pcm_bytes": len(pcm),
            "duration_ms": duration_ms,
        }
    finally:
        lib.VoiceOpus_Destroy(ctx)


def pcm_to_wav(pcm: bytes, *, sample_rate: int = 24000, channels: int = 1) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(channels)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(pcm)
    return buf.getvalue()


def voice_opus_to_wav(data: bytes) -> tuple[bytes, dict[str, Any]]:
    pcm, meta = voice_opus_to_pcm(data)
    wav = pcm_to_wav(pcm, sample_rate=meta["sample_rate"], channels=meta["channels"])
    return wav, {**meta, "format": "wav", "codec": "opus", "bytes": len(wav)}


# ---------------------------------------------------------------- MultiMediaDyn SILK_V3 自愈解码


def _find_arm64_slice_and_sections(raw: bytes) -> tuple[int, tuple[int, int, int], tuple[int, int, int]]:
    magic = struct.unpack_from(">I", raw, 0)[0]
    off, sz = 0, len(raw)
    if magic == 0xCAFEBABE:
        nfat = struct.unpack_from(">I", raw, 4)[0]
        for i in range(nfat):
            cpu, _, o, s, _ = struct.unpack_from(">IIIII", raw, 8 + i * 20)
            if cpu == 0x0100000C:
                off, sz = o, s
                break
    buf = memoryview(raw)[off : off + sz]
    ncmds = struct.unpack_from("<I", buf, 16)[0]
    pos = 32
    text_sec = None
    cstr_sec = None
    for _ in range(ncmds):
        cmd, cmdsz = struct.unpack_from("<II", buf, pos)
        if cmd == 0x19:
            seg = bytes(buf[pos + 8 : pos + 24]).split(b"\x00", 1)[0].decode("ascii", "ignore")
            nsects = struct.unpack_from("<I", buf, pos + 64)[0]
            sp = pos + 72
            for _ in range(nsects):
                sn = bytes(buf[sp : sp + 16]).split(b"\x00", 1)[0].decode("ascii", "ignore")
                sva, ssz, sfoff = struct.unpack_from("<QQI", buf, sp + 32)
                if seg == "__TEXT" and sn == "__text":
                    text_sec = (sva, ssz, sfoff)
                elif seg == "__TEXT" and sn == "__cstring":
                    cstr_sec = (sva, ssz, sfoff)
                sp += 80
        pos += cmdsz
    if not text_sec or not cstr_sec:
        raise MediaError("MultiMediaDyn 缺少 __text 或 __cstring 段")
    return off, text_sec, cstr_sec


def _decode_adrp_add(words, i: int, va: int) -> int | None:
    insn = words[i]
    if (insn & 0x9F000000) != 0x90000000 or i + 1 >= len(words):
        return None
    immlo, immhi = (insn >> 29) & 3, (insn >> 5) & 0x7FFFF
    imm = (immhi << 2) | immlo
    if imm & (1 << 20):
        imm -= 1 << 21
    page = (va & ~0xFFF) + (imm << 12)
    rd = insn & 0x1F
    nxt = words[i + 1]
    if (nxt & 0xFF800000) != 0x91000000 or ((nxt >> 5) & 0x1F) != rd:
        return None
    add_imm = (nxt >> 10) & 0xFFF
    if nxt & (1 << 22):
        add_imm <<= 12
    return page + add_imm


def _decode_bl(insn: int, va: int) -> int | None:
    if (insn & 0xFC000000) != 0x94000000:
        return None
    imm = insn & 0x03FFFFFF
    if imm & 0x02000000:
        imm -= 0x04000000
    return va + (imm << 2)


def resolve_silk_functions() -> dict[str, Any]:
    """从 MultiMediaDyn 自愈解析未导出符号 SKP_Silk_SDK_Get_Decoder_Size / InitDecoder / Decode。"""
    global _SILK_FNS
    if _SILK_FNS is not None:
        return _SILK_FNS
    lib = _load_multimedia_dyn()
    path = multimedia_dylib_path()
    assert path is not None
    raw = path.read_bytes()
    slice_off, (t_va, t_sz, t_foff), (c_va, c_sz, c_foff) = _find_arm64_slice_and_sections(raw)
    cs = raw[slice_off + c_foff : slice_off + c_foff + c_sz]

    init_s = b"Jbm3, SilkDecoder2_Init."
    dec_s = b"Jbm3, SilkDecoder2, ret:%d, nb_decode_samples:%d, frame_size:%d."
    p_init = cs.find(init_s)
    p_dec = cs.find(dec_s)
    if p_init < 0 or p_dec < 0:
        raise MediaError("在 MultiMediaDyn 中未找到 SilkDecoder2 特征串")
    va_init = c_va + p_init
    va_dec = c_va + p_dec

    words = struct.unpack_from(f"<{t_sz // 4}I", raw, slice_off + t_foff)
    off_get_sz = off_init = off_decode = 0
    for i in range(len(words)):
        va = t_va + i * 4
        tgt = _decode_adrp_add(words, i, va)
        if tgt == va_init and not off_init:
            # Init 前 20 条指令依次调用 Get_Decoder_Size -> malloc -> InitDecoder
            bls = []
            for j in range(max(0, i - 20), i):
                b = _decode_bl(words[j], t_va + j * 4)
                if b and t_va <= b < t_va + t_sz:
                    bls.append(b)
            if len(bls) >= 2:
                off_get_sz, off_init = bls[-2], bls[-1]
        elif tgt == va_dec and not off_decode:
            # 日志块 (e.g. 0xa22198) 前会有 cbnz/b.ne 跳入，紧贴该分支之前调用的 BL 即 SKP_Silk_SDK_Decode
            block_start = max(0, i - 16)
            found_cbnz_bl = 0
            # 查找区间 [i-60 .. i] 内以 cbnz/cbz/b.ne 跳向 [i-14 .. i] 的 BL
            for k in range(i - 1, max(0, i - 60), -1):
                ins = words[k]
                # CBNZ W0, rel19 -> (ins & 0xFF00001F) == 0x35000000
                if (ins & 0xFF00001F) == 0x35000000:
                    rel = (ins >> 5) & 0x7FFFF
                    if rel & 0x40000:
                        rel -= 0x80000
                    dest_idx = k + rel
                    if block_start <= dest_idx <= i:
                        for j in range(k - 1, max(0, k - 6), -1):
                            b = _decode_bl(words[j], t_va + j * 4)
                            if b and t_va <= b < t_va + t_sz:
                                found_cbnz_bl = b
                                break
                        if found_cbnz_bl:
                            break
            if found_cbnz_bl:
                off_decode = found_cbnz_bl
        if off_get_sz and off_init and off_decode:
            break

    if not (off_get_sz and off_init and off_decode):
        raise MediaError("未能完整解析 MultiMediaDyn SKP_Silk_SDK 解码函数")

    libc = ctypes.CDLL(None)
    libc.dladdr.argtypes = [ctypes.c_void_p, ctypes.POINTER(_DlInfo)]
    libc.dladdr.restype = ctypes.c_int
    dl = _DlInfo()
    sym_addr = ctypes.cast(lib.VoiceOpus_Create, ctypes.c_void_p).value
    if not libc.dladdr(sym_addr, ctypes.byref(dl)) or not dl.dli_fbase:
        raise MediaError("dladdr 解析 MultiMediaDyn 运行时基址失败")
    base = int(dl.dli_fbase)

    _SILK_FNS = {
        "base": base,
        "get_size_off": off_get_sz,
        "init_off": off_init,
        "decode_off": off_decode,
        "get_size": ctypes.CFUNCTYPE(ctypes.c_int, ctypes.POINTER(ctypes.c_int))(base + off_get_sz),
        "init": ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_void_p)(base + off_init),
        "decode": ctypes.CFUNCTYPE(
            ctypes.c_int,
            ctypes.c_void_p,
            ctypes.c_void_p,
            ctypes.c_int,
            ctypes.c_void_p,
            ctypes.c_int,
            ctypes.c_void_p,
            ctypes.POINTER(ctypes.c_int16),
        )(base + off_decode),
    }
    return _SILK_FNS


def voice_silk_to_pcm(data: bytes, *, sample_rate: int = 24000) -> tuple[bytes, dict[str, int]]:
    """解码 WeChat / 微信 `#!SILK_V3`（或 `\\x02#!SILK_V3`）语音流为 16-bit LE PCM。"""
    marker = b"#!SILK_V3"
    idx = data.find(marker)
    if idx < 0 or idx > 4:
        raise MediaError("不是有效的 #!SILK_V3 语音数据")
    fns = resolve_silk_functions()
    sz = ctypes.c_int(0)
    if fns["get_size"](ctypes.byref(sz)) != 0 or sz.value <= 0:
        raise MediaError("SKP_Silk_SDK_Get_Decoder_Size 失败")
    state = ctypes.create_string_buffer(sz.value)
    if fns["init"](state) != 0:
        raise MediaError("SKP_Silk_SDK_InitDecoder 失败")

    ctrl = _SilkDecControl(API_sampleRate=int(sample_rate))
    max_frame_samples = max(960, int(sample_rate) // 50)
    out_buf = (ctypes.c_int16 * (max_frame_samples * 5))()
    n_out = ctypes.c_int16(0)

    pos = idx + len(marker)
    chunks: list[bytes] = []
    frames = 0
    while pos + 2 <= len(data):
        nbytes = struct.unpack_from("<h", data, pos)[0]
        pos += 2
        if nbytes <= 0:  # -1 结束标记或静音终止
            break
        if pos + nbytes > len(data):
            break
        pkt = data[pos : pos + nbytes]
        pos += nbytes
        while True:
            rc = fns["decode"](state, ctypes.byref(ctrl), 0, pkt, nbytes, out_buf, ctypes.byref(n_out))
            if rc != 0:
                raise MediaError(f"SKP_Silk_SDK_Decode 失败 (rc={rc}, frame={frames})")
            if n_out.value > 0:
                chunks.append(ctypes.string_at(out_buf, int(n_out.value) * 2))
            frames += 1
            if ctrl.moreInternalDecoderFrames == 0:
                break

    pcm = b"".join(chunks)
    if not pcm:
        raise MediaError("SILK 语音解码结果为空")
    duration_ms = int(round(len(pcm) * 1000.0 / (sample_rate * 2)))
    return pcm, {
        "sample_rate": int(sample_rate),
        "channels": 1,
        "frames": frames,
        "pcm_bytes": len(pcm),
        "duration_ms": duration_ms,
    }


def voice_silk_to_wav(data: bytes, *, sample_rate: int = 24000) -> tuple[bytes, dict[str, Any]]:
    pcm, meta = voice_silk_to_pcm(data, sample_rate=sample_rate)
    wav = pcm_to_wav(pcm, sample_rate=meta["sample_rate"], channels=meta["channels"])
    return wav, {**meta, "format": "wav", "codec": "silk_v3", "bytes": len(wav)}


def voice_to_wav(data: bytes, *, sample_rate: int = 24000) -> tuple[bytes, dict[str, Any]]:
    """自动识别 `#!SILK_V3`（含 `\\x02#!SILK_V3`）或 `#!OPUS_RAW_V1` 并转为标准 WAV。"""
    fmt = detect_format(data)
    if fmt == "silk" or b"#!SILK_V3" in data[:8]:
        return voice_silk_to_wav(data, sample_rate=sample_rate)
    if fmt == "opus":
        return voice_opus_to_wav(data)
    raise MediaError("无法识别的语音封装格式（仅支持 SILK_V3 与 OPUS_RAW_V1）")


# ---------------------------------------------------------------- 格式识别 & XOR 推断


_MAGIC_SIGS: tuple[tuple[bytes, str], ...] = (
    (b"\xff\xd8\xff", "jpeg"),
    (b"\x89PNG\r\n\x1a\n", "png"),
    (b"GIF87a", "gif"),
    (b"GIF89a", "gif"),
    (b"wxgf", "wxgf"),
    (b"BM", "bmp"),
    (b"II*\x00", "tiff"),
    (b"MM\x00*", "tiff"),
    (b"#!OPUS_RAW_V1", "opus"),
    (b"#!SILK_V3", "silk"),
    (b"\x02#!SILK_V3", "silk"),
    (b"#!AMR", "amr"),
)

_EXT_MAP = {
    "jpeg": ".jpg",
    "jpg": ".jpg",
    "png": ".png",
    "gif": ".gif",
    "webp": ".webp",
    "bmp": ".bmp",
    "tiff": ".tif",
    "wxgf": ".wxgf",
    "wav": ".wav",
    "mp4": ".mp4",
    "heic": ".heic",
    "opus": ".opus",
    "silk": ".silk",
    "amr": ".amr",
    "bin": ".bin",
}


def detect_format(data: bytes) -> str:
    for sig, fmt in _MAGIC_SIGS:
        if data.startswith(sig):
            return fmt
    if len(data) >= 12 and data[:4] == b"RIFF":
        if data[8:12] == b"WEBP":
            return "webp"
        if data[8:12] == b"WAVE":
            return "wav"
    if len(data) >= 12 and data[4:8] == b"ftyp":
        brand = data[8:12]
        if brand in (b"heic", b"heix", b"mif1", b"msf1"):
            return "heic"
        return "mp4"
    return "bin"


def detect_xor_key_from_header(data: bytes) -> tuple[int, str] | None:
    """从经典单字节 XOR 的 .dat 头部推断 xor_key。"""
    if len(data) < 6:
        return None
    for magic, fmt in (
        (b"\xff\xd8\xff", "jpeg"),
        (b"\x89PNG\r\n\x1a\n", "png"),
        (b"GIF89a", "gif"),
        (b"GIF87a", "gif"),
        (b"RIFF", "webp"),
        (b"wxgf", "wxgf"),
    ):
        k = data[0] ^ magic[0]
        if all((data[i] ^ k) == magic[i] for i in range(len(magic))):
            if fmt == "webp" and len(data) >= 12:
                if bytes(b ^ k for b in data[8:12]) != b"WAVE" and bytes(b ^ k for b in data[8:12]) != b"WEBP":
                    continue
            return k, fmt
    if (data[0] ^ 0x42) == (data[1] ^ 0x4D):
        # BM bitmap check only if valid header
        pass
    return None


def detect_xor_key_from_tail(tail: bytes) -> tuple[int, str] | None:
    """从 .dat V1/V2 尾部特征字节（JPEG EOI / PNG IEND）推断 1 字节 xor_key。"""
    if len(tail) >= 2:
        k = tail[-2] ^ 0xFF
        if (tail[-1] ^ k) == 0xD9:
            return k, "jpeg"
    if len(tail) >= 12:
        iend = b"IEND\xaeB`\x82"
        k = tail[-8] ^ iend[0]
        if all((tail[-8 + i] ^ k) == iend[i] for i in range(len(iend))):
            return k, "png"
    return None


# ---------------------------------------------------------------- .dat V1/V2/XOR 编解码


def parse_dat_v2_header(data: bytes) -> dict[str, int] | None:
    if len(data) < 15:
        return None
    magic = data[:6]
    if magic == DAT_V1_MAGIC:
        ver = 1
    elif magic == DAT_V2_MAGIC:
        ver = 2
    else:
        return None
    aes_size, xor_size, flag = struct.unpack("<IIB", data[6:15])
    aes_cipher_len = (aes_size & ~0xF) + 16 if aes_size > 0 else 0
    if 15 + aes_cipher_len + xor_size > len(data):
        raise MediaError(
            f".dat V{ver} 头长度越界: aes_size={aes_size}, cipher={aes_cipher_len}, xor={xor_size}, file={len(data)}"
        )
    mid_size = len(data) - 15 - aes_cipher_len - xor_size
    return {
        "version": ver,
        "aes_size": aes_size,
        "aes_cipher_len": aes_cipher_len,
        "mid_size": mid_size,
        "xor_size": xor_size,
        "flag": flag,
        "file_size": len(data),
    }


def _parse_xor_key(val: int | str | None) -> int | None:
    if val is None or val == "":
        return None
    if isinstance(val, int):
        if not 0 <= val <= 255:
            raise MediaError(f"xor_key 超出 0..255: {val}")
        return val
    s = str(val).strip().lower()
    if s.startswith("0x"):
        v = int(s, 16)
    elif len(s) <= 2 and all(c in "0123456789abcdef" for c in s):
        # 支持纯两位数 hex 如 "ed" / "1a"；若纯数字 >=100 则视为十进制
        if s.isdigit() and int(s) >= 100:
            v = int(s, 10)
        else:
            v = int(s, 16)
    else:
        v = int(s, 10)
    if not 0 <= v <= 255:
        raise MediaError(f"xor_key 超出 0..255: {val}")
    return v


def decode_dat_bytes(
    data: bytes,
    *,
    xor_key: int | str | None = None,
    aes_key: str | bytes | None = None,
    decode_wxgf: bool = True,
) -> tuple[bytes, dict[str, Any]]:
    """解密 WeChat .dat 文件，并在需要时自动将 WXGF 转成标准图片。"""
    if not data:
        raise MediaError("空文件")

    # 1) 已经是常见明文格式？
    plain_fmt = detect_format(data)
    if plain_fmt in ("jpeg", "png", "gif", "webp", "bmp", "tiff", "heic", "mp4"):
        return data, {
            "container": "plain",
            "raw_format": plain_fmt,
            "format": plain_fmt,
            "wxgf_converted": False,
        }
    if plain_fmt == "wxgf":
        if decode_wxgf:
            pic, wmeta = wxgf_to_pic(data)
            return pic, {
                "container": "plain",
                "raw_format": "wxgf",
                "format": wmeta["format"],
                "wxgf_converted": True,
                **{k: wmeta[k] for k in ("width", "height", "frames") if k in wmeta},
            }
        return data, {"container": "plain", "raw_format": "wxgf", "format": "wxgf", "wxgf_converted": False}

    # 2) V1 / V2 分段加密容器
    hdr = parse_dat_v2_header(data)
    if hdr is not None:
        xk = _parse_xor_key(xor_key)
        tail_raw = data[len(data) - hdr["xor_size"] :] if hdr["xor_size"] > 0 else b""
        mid_raw = data[15 + hdr["aes_cipher_len"] : len(data) - hdr["xor_size"]]
        head_ct = data[15 : 15 + hdr["aes_cipher_len"]]

        if head_ct:
            tried: list[str | bytes] = []
            if aes_key:
                tried.append(aes_key)
            if not tried or tried[0] != FALLBACK_AES_KEY:
                tried.append(FALLBACK_AES_KEY)
            head_pt = None
            last_err = None
            for cand in tried:
                try:
                    pt = aes_128_ecb_decrypt(cand, head_ct)
                    if detect_format(pt) != "bin" or is_wxgf(pt):
                        head_pt = pt
                        break
                    # 如果没匹配上常见魔数，且这是 caller 显式提供的唯一密钥，仍可尝试但继续看看 fallback
                    if head_pt is None:
                        head_pt = pt
                except MediaError as e:
                    last_err = e
            if head_pt is None:
                hint = (
                    "缺少有效 AES 密钥"
                    if not aes_key
                    else f"提供的 AES 密钥不匹配（{last_err}）"
                )
                raise MediaError(
                    f".dat V{hdr['version']} 解密失败：{hint}。请确保注入最新 build/wxagent.dylib 并登录微信，"
                    "或传入 --aes-key / WXR_DAT_AES_KEY"
                )
            head_pt = head_pt[: hdr["aes_size"]]
        else:
            head_pt = b""

        if xk is None and tail_raw:
            guess = detect_xor_key_from_tail(tail_raw)
            if guess:
                xk = guess[0]
        if tail_raw and xk is None:
            raise MediaError(
                f".dat V{hdr['version']} 缺少 xor_key 且无法从尾部自动推断；请提供 --xor-key 或运行 wxagent dat_keys"
            )
        tail_pt = bytes(b ^ xk for b in tail_raw) if (tail_raw and xk is not None) else b""
        raw_payload = head_pt + mid_raw + tail_pt
        raw_fmt = detect_format(raw_payload)
        if raw_fmt == "bin" and is_wxgf(raw_payload):
            raw_fmt = "wxgf"
        if raw_fmt == "bin":
            raise MediaError(
                f".dat V{hdr['version']} 解密后头部无法识别 (head={raw_payload[:8].hex()})，"
                "通常是 aes_key 或 xor_key 不匹配"
            )

        meta: dict[str, Any] = {
            "container": f"dat_v{hdr['version']}",
            "version": hdr["version"],
            "aes_size": hdr["aes_size"],
            "mid_size": hdr["mid_size"],
            "xor_size": hdr["xor_size"],
            "xor_key": xk,
            "xor_hex": f"{xk:02x}" if xk is not None else None,
            "raw_format": raw_fmt,
            "format": raw_fmt,
            "wxgf_converted": False,
        }
        if raw_fmt == "wxgf" and decode_wxgf:
            pic, wmeta = wxgf_to_pic(raw_payload)
            meta["format"] = wmeta["format"]
            meta["wxgf_converted"] = True
            for k in ("width", "height", "frames"):
                if k in wmeta:
                    meta[k] = wmeta[k]
            return pic, meta
        return raw_payload, meta

    # 3) 经典全文件单字节 XOR
    xk = _parse_xor_key(xor_key)
    guessed_fmt = None
    if xk is None:
        g = detect_xor_key_from_header(data)
        if g:
            xk, guessed_fmt = g
    if xk is None:
        raise MediaError("无法识别的 .dat 格式（既不是 V1/V2 也不是已知单字节 XOR 图片头）")
    raw_payload = bytes(b ^ xk for b in data)
    raw_fmt = guessed_fmt or detect_format(raw_payload)
    if raw_fmt == "bin" and is_wxgf(raw_payload):
        raw_fmt = "wxgf"
    if raw_fmt == "bin":
        raise MediaError(f"单字节 XOR (0x{xk:02x}) 解密结果无效")
    meta = {
        "container": "dat_xor",
        "xor_key": xk,
        "xor_hex": f"{xk:02x}",
        "raw_format": raw_fmt,
        "format": raw_fmt,
        "wxgf_converted": False,
    }
    if raw_fmt == "wxgf" and decode_wxgf:
        pic, wmeta = wxgf_to_pic(raw_payload)
        meta["format"] = wmeta["format"]
        meta["wxgf_converted"] = True
        for k in ("width", "height", "frames"):
            if k in wmeta:
                meta[k] = wmeta[k]
        return pic, meta
    return raw_payload, meta


def encrypt_dat_v2_bytes(
    plaintext: bytes,
    *,
    xor_key: int = 0xED,
    aes_key: str | bytes = FALLBACK_AES_KEY,
    aes_size: int = 1024,
    xor_size: int | None = None,
    flag: int = 1,
    version: int = 2,
) -> bytes:
    """按 .dat V1/V2 规范封装明文媒体字节（用于单元测试 / 往返验证）。"""
    magic = DAT_V1_MAGIC if version == 1 else DAT_V2_MAGIC
    actual_aes = min(len(plaintext), aes_size) if aes_size > 0 else 0
    if xor_size is None:
        actual_xor = len(plaintext) - actual_aes
    else:
        actual_xor = min(len(plaintext) - actual_aes, xor_size)
    mid_len = len(plaintext) - actual_aes - actual_xor
    head_ct = aes_128_ecb_encrypt(aes_key, plaintext[:actual_aes]) if actual_aes > 0 else b""
    mid_pt = plaintext[actual_aes : actual_aes + mid_len]
    tail_ct = bytes(b ^ (xor_key & 0xFF) for b in plaintext[actual_aes + mid_len :])
    hdr = magic + struct.pack("<IIB", actual_aes, actual_xor, flag & 0xFF)
    return hdr + head_ct + mid_pt + tail_ct


# ---------------------------------------------------------------- 密钥缓存 & 提取


def dat_keys_path() -> pathlib.Path:
    return cfg.config_path().parent / "dat_keys.json"


def _wechat_files_dir() -> pathlib.Path:
    env = os.environ.get("WXR_WECHAT_FILES")
    if env:
        return pathlib.Path(env).expanduser()
    return cfg.WECHAT_FILES


def _resolve_account() -> str | None:
    try:
        return cfg.get("account") or os.environ.get("WXR_ACCOUNT")
    except Exception:
        return None


def load_cached_dat_keys(account: str | None = None) -> dict[str, Any]:
    p = dat_keys_path()
    if not p.exists():
        return {}
    try:
        raw = json.loads(p.read_text(encoding="utf-8"))
    except Exception:
        return {}
    if not isinstance(raw, dict):
        return {}
    if account and isinstance(raw.get("accounts"), dict) and account in raw["accounts"]:
        return dict(raw["accounts"][account])
    return {k: v for k, v in raw.items() if k != "accounts"}


def save_cached_dat_keys(keys: dict[str, Any], account: str | None = None) -> pathlib.Path:
    p = dat_keys_path()
    p.parent.mkdir(parents=True, exist_ok=True)
    cur: dict[str, Any] = {}
    if p.exists():
        try:
            cur = json.loads(p.read_text(encoding="utf-8"))
            if not isinstance(cur, dict):
                cur = {}
        except Exception:
            cur = {}
    clean = {k: keys[k] for k in ("xor_key", "xor_hex", "aes_key", "aes_key16", "source") if k in keys and keys[k] is not None}
    cur.update(clean)
    if account:
        accs = cur.setdefault("accounts", {})
        if isinstance(accs, dict):
            accs[account] = clean
    p.write_text(json.dumps(cur, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    try:
        os.chmod(p, 0o600)
    except OSError:
        pass
    return p


def infer_xor_key_from_disk(account_dir: pathlib.Path | None = None) -> int | None:
    """从 *_t.dat 缩略图末尾 FF D9 推断账号当前的 xor_key。"""
    wb = _wechat_files_dir()
    if account_dir is None:
        acc = _resolve_account()
        if acc and (wb / acc).exists():
            account_dir = wb / acc
        else:
            bases = sorted(wb.glob("*/msg")) if wb.exists() else []
            account_dir = bases[0].parent if bases else None
    if not account_dir or not (account_dir / "msg").exists():
        return None
    for p in sorted((account_dir / "msg").glob("attach/**/Img/*_t.dat"))[:16]:
        try:
            b = p.read_bytes()
            if len(b) >= 32 and b[:6] in (DAT_V1_MAGIC, DAT_V2_MAGIC):
                hdr = parse_dat_v2_header(b)
                if hdr and hdr["xor_size"] >= 2:
                    g = detect_xor_key_from_tail(b[-hdr["xor_size"] :])
                    if g:
                        return g[0]
        except Exception:
            continue
    return None


def get_dat_keys(
    *,
    account: str | None = None,
    refresh: bool = False,
    allow_agent: bool = True,
) -> dict[str, Any]:
    """解析并返回 `.dat` 加解密所需密钥（env -> live wxagent -> cache -> 磁盘推断 xor）。"""
    env_aes = os.environ.get("WXR_DAT_AES_KEY", "").strip()
    env_xor = _parse_xor_key(os.environ.get("WXR_DAT_XOR_KEY"))

    cached = load_cached_dat_keys(account)
    result: dict[str, Any] = dict(cached)
    agent_err: str | None = None

    if allow_agent and (refresh or not result.get("aes_key")):
        try:
            from . import agent as ag
            if ag.available():
                d = ag.dat_keys(timeout=6.0)
                if d.get("aes_key"):
                    result.update({
                        "xor_key": d.get("xor_key"),
                        "xor_hex": d.get("xor_hex"),
                        "aes_key": d.get("aes_key"),
                        "aes_key16": d.get("aes_key16") or normalize_aes_key16(d["aes_key"]).decode("latin-1"),
                        "source": "wxagent",
                    })
                    save_cached_dat_keys(result, account=account)
        except Exception as e:
            agent_err = str(e)

    if env_aes:
        result["aes_key"] = env_aes
        result["aes_key16"] = normalize_aes_key16(env_aes).decode("latin-1")
        result["source"] = "env"
    if env_xor is not None:
        result["xor_key"] = env_xor
        result["xor_hex"] = f"{env_xor:02x}"
    if result.get("xor_key") is None:
        inferred = infer_xor_key_from_disk()
        if inferred is not None:
            result["xor_key"] = inferred
            result["xor_hex"] = f"{inferred:02x}"
            result.setdefault("source", "disk_thumb")

    result["has_aes_key"] = bool(result.get("aes_key"))
    result["has_xor_key"] = result.get("xor_key") is not None
    result["multimedia_dyn"] = str(multimedia_dylib_path() or "")
    if agent_err:
        result["agent_note"] = agent_err
    return result


# ---------------------------------------------------------------- 文件路径解析与高级解码


def cache_dir() -> pathlib.Path:
    d = cfg.state_dir() / "media_cache"
    d.mkdir(parents=True, exist_ok=True)
    return d


def resolve_input_path(path_or_rel: str) -> pathlib.Path:
    p = pathlib.Path(os.path.expanduser(path_or_rel))
    if p.exists():
        return p
    if not p.is_absolute():
        wb = _wechat_files_dir()
        if wb.exists():
            c1 = wb / p
            if c1.exists():
                return c1
            acc = _resolve_account()
            if acc:
                c2 = wb / acc / p
                if c2.exists():
                    return c2
    raise MediaError(f"找不到媒体文件: {path_or_rel}")


def inspect_file(path_or_rel: str) -> dict[str, Any]:
    p = resolve_input_path(path_or_rel)
    data = p.read_bytes()
    out: dict[str, Any] = {
        "file": str(p),
        "size": len(data),
        "sha256": hashlib.sha256(data).hexdigest(),
        "head_hex": data[:16].hex(),
        "tail_hex": data[-8:].hex() if len(data) >= 8 else data.hex(),
    }
    hdr = parse_dat_v2_header(data)
    if hdr:
        out["container"] = f"dat_v{hdr['version']}"
        out.update(hdr)
        if hdr["xor_size"] >= 2:
            g = detect_xor_key_from_tail(data[-hdr["xor_size"] :])
            if g:
                out["inferred_xor_key"] = g[0]
                out["inferred_xor_hex"] = f"{g[0]:02x}"
                out["inferred_tail_hint"] = g[1]
    else:
        fmt = detect_format(data)
        out["container"] = "plain"
        out["format"] = fmt
        if fmt == "wxgf" or is_wxgf(data):
            out["format"] = "wxgf"
            try:
                out["wxgf"] = get_wxgf_info(data)
            except MediaError:
                pass
        else:
            g = detect_xor_key_from_header(data)
            if g:
                out["container"] = "dat_xor"
                out["inferred_xor_key"] = g[0]
                out["inferred_xor_hex"] = f"{g[0]:02x}"
                out["inferred_format"] = g[1]
    return out


def decode_media_bytes(
    data: bytes,
    *,
    xor_key: int | str | None = None,
    aes_key: str | bytes | None = None,
    decode_wxgf: bool = True,
    auto_keys: bool = True,
) -> tuple[bytes, dict[str, Any]]:
    """统一解码入口：支持 SILK_V3 / Opus 语音 -> WAV、WXGF -> PNG/JPEG/GIF、.dat V1/V2/XOR -> 图片。"""
    fmt = detect_format(data)
    if fmt in ("opus", "silk") or b"#!SILK_V3" in data[:8]:
        return voice_to_wav(data)

    xk = _parse_xor_key(xor_key)
    ak = aes_key
    if auto_keys and (ak is None or xk is None):
        if parse_dat_v2_header(data) is not None or fmt == "bin":
            keys = get_dat_keys(allow_agent=True)
            if ak is None:
                ak = keys.get("aes_key")
            if xk is None:
                xk = keys.get("xor_key")

    return decode_dat_bytes(data, xor_key=xk, aes_key=ak, decode_wxgf=decode_wxgf)


# ---------------------------------------------------------------- DB 媒体定位（hardlink / media_0.db）


def lookup_media_by_md5(md5: str, *, kind: str | None = None, account: str | None = None) -> dict[str, Any]:
    """根据媒体 MD5（图片 / 视频 / 文件）查 hardlink.db 定位本地文件与缩略图路径（需 wxr init）。"""
    m = md5.strip().lower()
    if not m:
        raise MediaError("md5 不能为空")
    from . import wx as _wx

    key = _wx.my_key(account)
    dd = _wx.dbdir(account)
    acc_dir = _wx.account_dir(account)
    hdb_src = dd / "hardlink/hardlink.db"
    if not hdb_src.exists():
        raise MediaError(f"找不到 hardlink.db: {hdb_src}")

    tables = (
        ("image", "image_hardlink_info_v4"),
        ("video", "video_hardlink_info_v4"),
        ("file", "file_hardlink_info_v4"),
    )
    if kind:
        tables = tuple(t for t in tables if t[0] == kind)

    with tempfile.TemporaryDirectory() as td:
        snap = _wx.snapshot([hdb_src, hdb_src.with_name(hdb_src.name + "-wal"), hdb_src.with_name(hdb_src.name + "-shm")], td)
        sdb = snap / hdb_src.name
        dir_map = {int(r[0]): r[1] for r in _wx.q(sdb, "SELECT rowid, username FROM dir2id", key)}
        sql_m = m.replace("'", "''")
        for kname, tbl in tables:
            rows = _wx.q(
                sdb,
                f"SELECT md5, type, file_name, file_size, modify_time, dir1, dir2 FROM {tbl} WHERE lower(md5)='{sql_m}' LIMIT 5",
                key,
            )
            if not rows:
                continue
            r_md5, r_type, fn, fsz, mtime, d1, d2 = rows[0]
            s1 = dir_map.get(int(d1), "") if str(d1).isdigit() else ""
            s2 = dir_map.get(int(d2), "") if str(d2).isdigit() else ""
            cands: list[pathlib.Path] = []
            if kname == "image":
                cands = [acc_dir / "msg/attach" / s1 / s2 / "Img" / fn, acc_dir / "msg/attach" / s2 / s1 / "Img" / fn]
            elif kname == "video":
                cands = [acc_dir / "msg/video" / s1 / fn, acc_dir / "msg/video" / s2 / fn]
            else:
                cands = [acc_dir / "msg/file" / s1 / fn, acc_dir / "msg/file" / s2 / fn]
            found = next((c for c in cands if c.exists()), None)
            if found is None:
                hits = sorted((acc_dir / "msg").glob(f"**/{fn}"))
                found = hits[0] if hits else cands[0]
            out: dict[str, Any] = {
                "md5": r_md5,
                "kind": kname,
                "type": int(r_type) if str(r_type).isdigit() else r_type,
                "file_name": fn,
                "file_size": int(fsz) if str(fsz).isdigit() else 0,
                "modify_time": int(mtime) if str(mtime).isdigit() else 0,
                "path": str(found),
                "exists": found.exists(),
            }
            if kname == "video" and found.suffix.lower() == ".mp4":
                thumb = found.with_name(found.stem + "_thumb.jpg")
                if thumb.exists():
                    out["thumb_path"] = str(thumb)
            if kname == "image" and found.suffix.lower() == ".dat":
                stem = found.stem[:-2] if found.stem.endswith(("_h", "_t")) else found.stem
                for tag, cand_name in (("hd_path", f"{stem}_h.dat"), ("thumb_path", f"{stem}_t.dat"), ("std_path", f"{stem}.dat")):
                    sib = found.with_name(cand_name)
                    if sib.exists() and str(sib) != str(found):
                        out[tag] = str(sib)
            return out
    raise MediaError(f"hardlink.db 未找到媒体 MD5: {md5}")


def decode_voice_by_id(
    *,
    svr_id: int | str | None = None,
    local_id: int | str | None = None,
    chat_name_id: int | None = None,
    account: str | None = None,
    out_path: str | pathlib.Path | None = None,
    write_output: bool = True,
) -> tuple[bytes, dict[str, Any]]:
    """从 `message/media_*.db` 的 `VoiceInfo` 提取指定语音消息并解码为 WAV。"""
    if svr_id is None and local_id is None:
        raise MediaError("需提供 svr_id 或 local_id")
    from . import wx as _wx

    key = _wx.my_key(account)
    dd = _wx.dbdir(account)
    media_dbs = sorted((dd / "message").glob("media_*.db"))
    if not media_dbs:
        raise MediaError(f"找不到 media_*.db: {dd / 'message'}")

    conds = []
    if svr_id is not None:
        conds.append(f"svr_id={int(svr_id)}")
    if local_id is not None:
        conds.append(f"local_id={int(local_id)}")
    if chat_name_id is not None:
        conds.append(f"chat_name_id={int(chat_name_id)}")
    where = " AND ".join(conds)

    with tempfile.TemporaryDirectory() as td:
        for mdb in media_dbs:
            snap = _wx.snapshot([mdb, mdb.with_name(mdb.name + "-wal"), mdb.with_name(mdb.name + "-shm")], td)
            sdb = snap / mdb.name
            rows = _wx.q(
                sdb,
                f"SELECT chat_name_id, create_time, local_id, svr_id, hex(voice_data) FROM VoiceInfo WHERE {where} LIMIT 1",
                key,
            )
            if not rows:
                continue
            cn_id, ctime, lid, sid, vhex = rows[0]
            raw = bytes.fromhex(vhex)
            wav, meta = voice_to_wav(raw)
            meta.update({
                "db": mdb.name,
                "chat_name_id": int(cn_id),
                "create_time": int(ctime),
                "local_id": int(lid),
                "svr_id": int(sid),
                "input_size": len(raw),
                "output_size": len(wav),
                "sha256": hashlib.sha256(wav).hexdigest(),
            })
            if write_output:
                dst = (
                    pathlib.Path(os.path.expanduser(str(out_path)))
                    if out_path
                    else cache_dir() / f"voice_{sid}_{meta['sha256'][:10]}.wav"
                )
                dst.parent.mkdir(parents=True, exist_ok=True)
                dst.write_bytes(wav)
                meta["output"] = str(dst)
            return wav, meta
    raise MediaError(f"在 media_*.db 中未找到语音消息 ({where})")


def decode_file(
    path_or_rel: str,
    *,
    out_path: str | pathlib.Path | None = None,
    xor_key: int | str | None = None,
    aes_key: str | bytes | None = None,
    decode_wxgf: bool = True,
    write_output: bool = True,
) -> tuple[bytes, dict[str, Any]]:
    p = resolve_input_path(path_or_rel)
    raw = p.read_bytes()
    out_bytes, meta = decode_media_bytes(
        raw,
        xor_key=xor_key,
        aes_key=aes_key,
        decode_wxgf=decode_wxgf,
    )
    fmt = meta.get("format") or "bin"
    ext = _EXT_MAP.get(fmt, ".bin")
    meta["input"] = str(p)
    meta["input_size"] = len(raw)
    meta["output_size"] = len(out_bytes)
    meta["sha256"] = hashlib.sha256(out_bytes).hexdigest()

    if write_output:
        if out_path:
            dst = pathlib.Path(os.path.expanduser(str(out_path)))
        else:
            dst = cache_dir() / f"{meta['sha256'][:16]}{ext}"
        dst.parent.mkdir(parents=True, exist_ok=True)
        dst.write_bytes(out_bytes)
        meta["output"] = str(dst)
    return out_bytes, meta


# ---------------------------------------------------------------- CLI


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="wxr media", description="WeChat .dat / WXGF / Opus 媒体解码")
    sub = ap.add_subparsers(dest="sub", required=True)

    p_keys = sub.add_parser("keys", help="查看/刷新/写入 .dat 加解密密钥")
    p_keys.add_argument("--refresh", action="store_true", help="强制从运行中的 wxagent 重新获取")
    p_keys.add_argument("--xor-key", help="手动写入 1 字节 XOR 密钥（如 ed）")
    p_keys.add_argument("--aes-key", help="手动写入 .dat V2 AES 密钥")
    p_keys.add_argument("--save", action="store_true", help="配合 --xor-key / --aes-key 保存到配置缓存")

    p_ins = sub.add_parser("inspect", help="查看文件封装格式与元数据")
    p_ins.add_argument("file")

    p_dec = sub.add_parser("decode", help="解码 .dat / WXGF / Opus 媒体文件")
    p_dec.add_argument("file")
    p_dec.add_argument("-o", "--out", help="输出文件路径（默认写入 ~/.wxr/media_cache/）")
    p_dec.add_argument("--xor-key", help="指定 1 字节 XOR 密钥，例如 ed")
    p_dec.add_argument("--aes-key", help="指定 .dat V2 AES 密钥")
    p_dec.add_argument("--raw", action="store_true", help="仅解密 .dat 容器，不转换 WXGF")
    p_dec.add_argument("--base64", action="store_true", help="在 JSON 中附带 output_b64")
    p_dec.add_argument("--no-write", action="store_true", help="不写磁盘文件")

    p_vc = sub.add_parser("voice", help="解码 WeChat SILK_V3 / OPUS 语音（支持文件或 --svr-id 查 DB）为 WAV")
    p_vc.add_argument("file", nargs="?", help="语音文件路径")
    p_vc.add_argument("--svr-id", type=int, help="从 media_*.db VoiceInfo 按 svr_id 提取并解码")
    p_vc.add_argument("--local-id", type=int, help="从 media_*.db VoiceInfo 按 local_id 提取并解码")
    p_vc.add_argument("-o", "--out", help="输出 WAV 路径")
    p_vc.add_argument("--base64", action="store_true", help="在 JSON 中附带 output_b64")

    p_lk = sub.add_parser("lookup", help="按 MD5 查 hardlink.db 定位图片 / 视频 / 文件附件")
    p_lk.add_argument("md5")
    p_lk.add_argument("--kind", choices=["image", "video", "file"])

    args = ap.parse_args(argv)
    try:
        if args.sub == "keys":
            if args.save or args.aes_key or args.xor_key is not None:
                cur = load_cached_dat_keys()
                if args.xor_key is not None:
                    xk = _parse_xor_key(args.xor_key)
                    cur["xor_key"] = xk
                    cur["xor_hex"] = f"{xk:02x}"
                if args.aes_key:
                    cur["aes_key"] = args.aes_key
                    cur["aes_key16"] = normalize_aes_key16(args.aes_key).decode("latin-1")
                cur["source"] = "manual"
                save_cached_dat_keys(cur)
            res = get_dat_keys(refresh=args.refresh, allow_agent=True)
            print(json.dumps(res, ensure_ascii=False, indent=2))
            return 0
        if args.sub == "inspect":
            res = inspect_file(args.file)
            print(json.dumps(res, ensure_ascii=False, indent=2))
            return 0
        if args.sub == "decode":
            out_bytes, meta = decode_file(
                args.file,
                out_path=args.out,
                xor_key=args.xor_key,
                aes_key=args.aes_key,
                decode_wxgf=not args.raw,
                write_output=not args.no_write,
            )
            if args.base64:
                meta["output_b64"] = base64.b64encode(out_bytes).decode("ascii")
            print(json.dumps(meta, ensure_ascii=False, indent=2))
            return 0
        if args.sub == "voice":
            if args.svr_id is not None or args.local_id is not None:
                wav, meta = decode_voice_by_id(
                    svr_id=args.svr_id,
                    local_id=args.local_id,
                    out_path=args.out,
                    write_output=True,
                )
            elif args.file:
                in_p = resolve_input_path(args.file)
                raw = in_p.read_bytes()
                wav, meta = voice_to_wav(raw)
                dst = (
                    pathlib.Path(os.path.expanduser(args.out))
                    if args.out
                    else cache_dir() / f"{hashlib.sha256(wav).hexdigest()[:16]}.wav"
                )
                dst.parent.mkdir(parents=True, exist_ok=True)
                dst.write_bytes(wav)
                meta["input"] = str(in_p)
                meta["output"] = str(dst)
            else:
                raise MediaError("请提供语音文件路径，或传 --svr-id / --local-id")
            if args.base64:
                meta["output_b64"] = base64.b64encode(wav).decode("ascii")
            print(json.dumps(meta, ensure_ascii=False, indent=2))
            return 0
        if args.sub == "lookup":
            res = lookup_media_by_md5(args.md5, kind=args.kind)
            print(json.dumps(res, ensure_ascii=False, indent=2))
            return 0
    except MediaError as e:
        print(json.dumps({"ok": False, "error": str(e)}, ensure_ascii=False, indent=2), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
