// wxagent.dylib —— 注入微信主进程，直接调用 Qt 槽发消息（不需要辅助功能授权）
//
// 分析：docs/SEND_ANALYSIS.md    设计：docs/SEND_DESIGN.md
//
// 编译：
//   make agent        → build/wxagent.dylib   (arm64e)
//   make wxprobe      → build/wxprobe         (静态自校验，不注入)
//   ./build/wxprobe /tmp/wxre/wechat_arm64.dylib
//
// 协议：AF_UNIX，行分隔 JSON，socket 在微信容器 tmp/wxagent.sock
//   → {"id":"1","op":"ping"}
//   ← {"id":"1","ok":true,"code":0,"data":{...}}
// 旧的文件协议（wxsend.cmd / wxsend.out）保留为兼容回退。

#import <Cocoa/Cocoa.h>
#include <objc/runtime.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <pthread.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#ifndef WXAGENT_CLI
#include <atomic>
#include <memory>
#include <string>
#include <vector>
#endif

// ═══════════════════════════ 地址空间 ═══════════════════════════
// 统一坐标：live 模式 = 运行时地址（段 va 已加 slide）；static 模式 = 文件 vmaddr。

struct Seg { char name[24]; uint64_t va, size, off; int is_text; };

static Seg      g_seg[48];
static int      g_nseg;
static bool     g_live;
static uint64_t g_slide;
static char     g_build[32];
static vm_map_t g_task;
static uint8_t *g_file;                 // static: 整文件
static uint64_t g_filelen;
static uint32_t g_fs_off;
static uint32_t g_fs_size;
static uint64_t *g_fn_starts;
static int       g_fn_count;

struct Snap { Seg *seg; uint8_t *buf; };
static Snap g_snap[10];
static int  g_nsnap;

static Seg *seg_of(const char *nm) {
    for (int i = 0; i < g_nseg; i++) if (!strcmp(g_seg[i].name, nm)) return &g_seg[i];
    return NULL;
}
static bool in_named(const char *nm, uint64_t p) {
    for (int i = 0; i < g_nseg; i++) {
        Seg &s = g_seg[i];
        if (strcmp(s.name, nm)) continue;
        if (p >= s.va && p < s.va + s.size) return true;
    }
    return false;
}
// Qt 的 QMetaObject / vtable 落在 __const / __DATA_CONST
static struct { uint64_t lo, hi; } g_scratch[8]; static int g_scratch_n = 0;   // 本进程自己的扫描缓冲，必须跳过
static uint64_t g_self_lo = 0, g_self_hi = 0;
static void note_scratch(void *p, size_t n) { g_self_lo=(uint64_t)p; g_self_hi=g_self_lo+n; if (g_scratch_n<8) { g_scratch[g_scratch_n].lo=g_self_lo; g_scratch[g_scratch_n].hi=g_self_hi; g_scratch_n++; } }

static bool is_self_region(uint64_t a, uint64_t size) {
    for (int i = 0; i < g_scratch_n; i++)
        if (a <= g_scratch[i].hi && a + size >= g_scratch[i].lo) return true;
    return false;
}

static bool in_rodata(uint64_t p) {
    return in_named("__const", p) || in_named("__DATA_CONST", p);
}

static bool raw_live_read(uint64_t addr, void *dst, size_t n) {
    mach_vm_size_t out = 0;
    kern_return_t kr = mach_vm_read_overwrite(g_task, (mach_vm_address_t)addr, n,
                                              (mach_vm_address_t)dst, &out);
    return kr == KERN_SUCCESS && out == n;
}

static bool rd(uint64_t va, void *dst, size_t n) {
    for (int i = 0; i < g_nsnap; i++) {
        Seg *g = g_snap[i].seg;
        if (va >= g->va && va + n <= g->va + g->size) {
            memcpy(dst, g_snap[i].buf + (va - g->va), n);
            return true;
        }
    }
    if (!g_live) {
        for (int i = 0; i < g_nseg; i++) {
            Seg &s = g_seg[i];
            if (!s.size) continue;
            if (va >= s.va && va + n <= s.va + s.size) {
                memcpy(dst, g_file + s.off + (va - s.va), n); return true;
            }
        }
        return false;
    }
    return raw_live_read(va, dst, n);
}

static uint64_t rd64(uint64_t va) { uint64_t v = 0; return rd(va, &v, 8) ? v : 0; }
static uint32_t rd32(uint64_t va) { uint32_t v = 0; return rd(va, &v, 4) ? v : 0; }
static uint16_t rd16p(uint64_t va) { uint16_t v = 0; return rd(va, &v, 2) ? v : 0; }

static bool in_img(uint64_t p) {
    if (!p) return false;
    for (int i = 0; i < g_nseg; i++)
        if (p >= g_seg[i].va && p < g_seg[i].va + g_seg[i].size) return true;
    return false;
}
static bool in_text(uint64_t p) {
    for (int i = 0; i < g_nseg; i++)
        if (g_seg[i].is_text && p >= g_seg[i].va && p < g_seg[i].va + g_seg[i].size) return true;
    return false;
}

// ═══════════════════════════ Mach-O ═══════════════════════════
static void parse_macho(const uint8_t *base, bool from_file) {
    const struct mach_header_64 *mh = (const struct mach_header_64 *)base;
    if (mh->magic != MH_MAGIC_64) return;
    const uint8_t *p = base + sizeof(*mh);
    for (uint32_t i = 0; i < mh->ncmds && i < 8192; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmdsize < 8) break;
        if (lc->cmd == 0x26 /* LC_FUNCTION_STARTS */) {
            const struct linkedit_data_command *fs = (const struct linkedit_data_command *)p;
            g_fs_off = fs->dataoff;
            g_fs_size = fs->datasize;
        } else if (lc->cmd == LC_SEGMENT_64 && g_nseg < 46) {
            const struct segment_command_64 *sc = (const struct segment_command_64 *)p;
            Seg &s = g_seg[g_nseg];
            snprintf(s.name, sizeof s.name, "%.23s", sc->segname);
            s.va = sc->vmaddr; s.size = sc->vmsize; s.off = sc->fileoff; s.is_text = 0;
            g_nseg++;
            for (uint32_t j = 0; j < sc->nsects && g_nseg < 46; j++) {
                const struct section_64 *t =
                    (const struct section_64 *)((const uint8_t *)sc + sizeof(struct segment_command_64)
                                                + j * sizeof(struct section_64));
                if (!strcmp(t->sectname, "__text") || !strcmp(t->sectname, "__const")
                    || !strcmp(t->sectname, "__cstring")) {
                    Seg &x = g_seg[g_nseg++];
                    snprintf(x.name, sizeof x.name, "%.23s", t->sectname);
                    x.va = t->addr; x.size = t->size; x.off = t->offset;
                    x.is_text = !strcmp(t->sectname, "__text");
                }
            }
        }
        p += lc->cmdsize;
    }
}

static uint64_t clamp_size(uint64_t off, uint64_t size) {
    if (g_live || !g_filelen) return size;
    if (off >= g_filelen) return 0;
    return (off + size > g_filelen) ? (g_filelen - off) : size;
}

static void snapshot(void) {
    for (int i = 0; i < g_nseg && g_nsnap < 10; i++) {
        Seg &s = g_seg[i];
        bool want = !strcmp(s.name, "__const") || !strcmp(s.name, "__DATA_CONST")
                 || !strcmp(s.name, "__DATA")  || !strcmp(s.name, "__DATAS");
        if (!want) continue;
        s.size = clamp_size(s.off, s.size);
        if (!s.size || s.size > (256u << 20)) continue;
        uint8_t *buf = (uint8_t *)malloc(s.size);
        if (!buf) continue;
        bool ok = g_live ? raw_live_read(s.va, buf, s.size)
                         : (memcpy(buf, g_file + s.off, s.size), true);
        if (!ok) { free(buf); continue; }
        note_scratch(buf, s.size);
        g_snap[g_nsnap].seg = &s;
        g_snap[g_nsnap].buf = buf;
        g_nsnap++;
    }
}

// ═══════════════════════════ chained fixups（静态模式） ═══════════════════════════
// arm64e 的 __DATA/__DATA_CONST 里指针是 dyld chained fixup 编码，不是绝对值。
// 静态分析必须先还原，否则任何「指针相等」判断都会失败。运行时由 dyld 处理，无需关心。
struct chained_starts { uint32_t size; uint16_t page_size; uint16_t pointer_format;
                        uint64_t segment_offset; uint32_t max_valid_pointer;
                        uint16_t page_count; uint16_t page_start[1]; };

static void apply_fixups(void) {
    if (g_live || !g_file) return;
    const struct mach_header_64 *mh = (const struct mach_header_64 *)g_file;
    const uint8_t *p = g_file + sizeof(*mh);
    const struct linkedit_data_command *cf = NULL;
    for (uint32_t i = 0; i < mh->ncmds && i < 8192; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmdsize < 8) break;
        if (lc->cmd == LC_DYLD_CHAINED_FIXUPS) cf = (const struct linkedit_data_command *)p;
        p += lc->cmdsize;
    }
    if (!cf) return;
    const uint8_t *base = g_file + cf->dataoff;
    uint32_t starts_off = *(const uint32_t *)(base + 4);
    const uint8_t *si = base + starts_off;
    uint32_t seg_count = *(const uint32_t *)si;
    const uint32_t *seg_off = (const uint32_t *)(si + 4);
    int patched = 0;
    for (uint32_t s = 0; s < seg_count; s++) {
        if (!seg_off[s]) continue;
        const struct chained_starts *cs = (const struct chained_starts *)(si + seg_off[s]);
        uint64_t segbase = cs->segment_offset;
        for (uint16_t pg = 0; pg < cs->page_count; pg++) {
            uint16_t ps = cs->page_start[pg];
            if (ps == 0xFFFF) continue;
            uint64_t loc = segbase + (uint64_t)pg * cs->page_size + ps;
            for (int guard = 0; guard < 100000; guard++) {
                // loc 是 vmaddr；换算到文件偏移
                uint64_t foff = 0; bool mapped = false;
                for (int k = 0; k < g_nseg; k++) {
                    Seg &g = g_seg[k];
                    if (g.is_text) continue;
                    if (loc >= g.va && loc + 8 <= g.va + g.size) {
                        foff = g.off + (loc - g.va); mapped = true; break;
                    }
                }
                if (!mapped || foff + 8 > g_filelen) break;
                uint64_t raw = *(const uint64_t *)(g_file + foff);
                uint64_t val = 0; uint32_t next = 0; bool bound = false;
                if (cs->pointer_format == 1) {                 // ARM64E
                    val = raw & ((1ull << 43) - 1);
                    next = (raw >> 51) & 0x7FF; bound = (raw >> 62) & 1;
                } else if (cs->pointer_format == 2) {          // PTR_64
                    val = raw & ((1ull << 36) - 1);
                    next = (raw >> 51) & 0xFFF; bound = (raw >> 63) & 1;
                } else if (cs->pointer_format == 6) {          // PTR_64_OFFSET
                    val = raw & ((1ull << 36) - 1);
                    next = (raw >> 51) & 0xFFF; bound = (raw >> 63) & 1;
                } else {
                    break;                                     // 未知格式，跳过本段
                }
                if (!bound) {
                    // 写回快照（若该段已快照）
                    for (int k = 0; k < g_nsnap; k++) {
                        Seg *g = g_snap[k].seg;
                        if (g->is_text) continue;
                        if (loc >= g->va && loc + 8 <= g->va + g->size) {
                            *(uint64_t *)(g_snap[k].buf + (loc - g->va)) = val;
                            patched++;
                            break;
                        }
                    }
                    // 静态模式下 rd() 会优先读快照；无快照的段直接改文件映射不可写，忽略
                }
                if (!next) break;
                loc += (uint64_t)next * 4;
            }
        }
    }
    fprintf(stderr, "== fixups: patched %d pointers\n", patched);
}

// ═══════════════════════════ Qt 元数据 ═══════════════════════════
static bool printable_run(const uint8_t *b, int len, char *out, int outsz) {
    for (int i = 0; i + 1 < len; i++) {
        if (b[i] >= 0x20 && b[i] < 0x7f) {
            int j = i;
            while (j < len && b[j] >= 0x20 && b[j] < 0x7f) j++;
            if (j - i >= 2) {
                int n = (j - i < outsz - 1) ? j - i : outsz - 1;
                memcpy(out, b + i, n); out[n] = 0; return true;
            }
            i = j;
        }
    }
    return false;
}

// 前置声明（meta_string 定义在下方）
static const char *meta_string(uint64_t src, uint32_t idx);
static const char *vt_class(uint64_t vt, char *buf, int sz);
static uint64_t vt_lookup(uint64_t vt, char *buf, int sz);

static const char *class_name_of(uint64_t mo, char *buf, int sz) {
    uint64_t sd = rd64(mo + 8);
    if (!sd || !in_img(sd)) return NULL;
    // 正路：stringdata[0] 就是类名
    const char *nm = meta_string(sd, 0);
    if (nm) {
        snprintf(buf, sz, "%s", nm);
        free((void *)nm);
        return buf;
    }
    // 兜底：在 stringdata 块前 8KB 里找第一个像标识符的可打印串
    uint8_t tmp[8192];
    if (!rd(sd, tmp, sizeof tmp)) return NULL;
    for (int i = 0; i + 1 < (int)sizeof tmp; i++) {
        if (!((tmp[i] >= 'A' && tmp[i] <= 'Z') || (tmp[i] >= 'a' && tmp[i] <= 'z') || tmp[i] == '_')) continue;
        int j = i;
        while (j < (int)sizeof tmp && tmp[j] >= 0x20 && tmp[j] < 0x7f) j++;
        if (j - i >= 2) {
            int n = (j - i < sz - 1) ? j - i : sz - 1;
            memcpy(buf, tmp + i, n); buf[n] = 0;
            return buf;
        }
        i = j;
    }
    return NULL;
}

static uint64_t decode_adrp(uint64_t fn) {
    // 在函数前 24 条指令里找 ADRP(+ADD|+LDR) 对，返回其目标地址
    for (int k = 0; k < 24; k++) {
        uint64_t at = fn + (uint64_t)k * 4;
        uint32_t i0 = rd32(at);
        if ((i0 & 0x9F000000) != 0x90000000) continue;
        int64_t immlo = (i0 >> 29) & 3, immhi = (i0 >> 5) & 0x7FFFF;
        int64_t imm = (immhi << 2) | immlo;
        if (imm & (1 << 20)) imm -= (1 << 21);
        uint64_t page = (at & ~0xFFFULL) + ((uint64_t)imm << 12);
        int rd = (int)(i0 & 0x1F);
        // 紧接着的一条用到同一寄存器的 ADD/LDR
        for (int j = 1; j <= 2; j++) {
            uint32_t i1 = rd32(at + (uint64_t)j * 4);
            if ((int)((i1 >> 5) & 0x1F) != rd) continue;
            if ((i1 & 0xFFC00000) == 0x91000000) {
                uint64_t imm12 = (i1 >> 10) & 0xFFF;
                if (i1 & (1u << 22)) imm12 <<= 12;
                return page + imm12;
            }
            if ((i1 & 0xFFC00000) == 0xF9400000) {
                uint64_t imm12 = ((i1 >> 10) & 0xFFF) * 8;
                return rd64(page + imm12);
            }
        }
    }
    return 0;
}

struct QtClass { uint64_t metaobj, vtable, qt_metacall; int mo_idx; bool ok; };

// 4.2.0 (build 270390) 的 mmui 输入类：静态 probe 已与运行态内存逐字段核对过。
// 运行态那套"扫只读段反推 vtable"在 live 下会给出错误地址（见 SEND_DESIGN §5.3），
// 所以已知类直接走 slide+常量，并用 stringdata 里的类名自校验。
static bool meta_verify(uint64_t metaobj, const char *want) {
    uint64_t sdata = rd64(metaobj + 8);
    if (!sdata) return false;
    uint32_t size = rd32(sdata + 4);
    if (size != strlen(want)) return false;
    int64_t off = (int64_t)rd64(sdata + 16);
    uint64_t data = sdata + (uint64_t)off;
    // 注意：这个构建里 stringdata 是 ASCII 的 char 序列（不是 Qt 文档里的 UTF-16），
    // 已在 4.2.0/270390 运行态逐字确认（0x12ee163a0 = "mmui::ChatInputView\0OnSend\0…"）。
    for (uint32_t i = 0; i < size; i++) {
        char ch = 0;
        if (!raw_live_read(data + i, &ch, 1)) return false;
        if (ch != want[i]) return false;
    }
    return true;
}

static QtClass find_class_known(const char *want) {
    // 全部由 `wxprobe <dylib> vt <Class>` 静态解出（chained fixups 已还原），可复现。
    struct K { const char *nm; uint64_t mo, vt; };
    static const struct K tab[] = {
        {"mmui::ChatInputView",          0x94389a8, 0x9463fb0},
        {"mmui::ChatInputField",         0x9438978, 0x9463a40},
        {"mmui::ChatMasterView",         0x9438e28, 0x9468c08},
        {"mmui::ChatSessionList",        0x9437568, 0x94693d0},
        {"mmui::ChatSessionCell",        0x9438e58, 0x9468fe0},
        {"mmui::ChatSessionCellViewModel", 0x9438fa8, 0x946ac08},
        {"mmui::ChatMessagePage",        0x9438be8, 0x9466268},
        {"mmui::ChatDetailView",         0x9438918, 0x94636c0},
    };
    QtClass r = {};
    if (!g_live || !g_slide) return r;
    for (size_t i = 0; i < sizeof tab / sizeof *tab; i++) {
        if (strcmp(tab[i].nm, want)) continue;
        r.metaobj = tab[i].mo + g_slide;
        r.vtable = tab[i].vt + g_slide;
        r.qt_metacall = rd64(r.vtable + 32);   // vtable[4] = qt_metacall
        r.mo_idx = 2;
        r.ok = meta_verify(r.metaobj, want);
        return r;
    }
    return r;
}

static QtClass find_class(const char *want) {
    QtClass k = find_class_known(want);
    if (k.ok) return k;
    QtClass r = {};
    char nm[160];
    // 1) 扫所有只读段找 QMetaObject
    for (int si = 0; si < g_nsnap && !r.metaobj; si++) {
        Seg *sg = g_snap[si].seg;
        uint8_t *buf = g_snap[si].buf;
        for (uint64_t off = 0; off + 48 < sg->size; off += 8) {
            uint64_t sup = *(uint64_t *)(buf + off);
            if (!sup || !in_img(sup)) continue;
            if (!class_name_of(sg->va + off, nm, sizeof nm)) continue;
            if (!strcmp(nm, want)) { r.metaobj = sg->va + off; break; }
        }
    }
    if (!r.metaobj) return r;
    // 2) 扫 vtable：v[0]==0 且某项解出 metaobj
    for (int si = 0; si < g_nsnap; si++) {
        Seg *sg = g_snap[si].seg;
        uint64_t *w = (uint64_t *)g_snap[si].buf;
        for (uint64_t off = 0; off + 112 < sg->size; off += 8) {
            if (w[off / 8] != 0) continue;
            if (!in_text(w[off / 8 + 1]) && !in_text(w[off / 8 + 2]) && !in_text(w[off / 8 + 3])) continue;
            for (int i = 1; i <= 8; i++) {
                uint64_t fn = w[off / 8 + i];
                if (!in_text(fn)) continue;
                if (decode_adrp(fn) == r.metaobj) {
                    r.vtable = sg->va + off; r.mo_idx = i;
                    r.qt_metacall = w[off / 8 + i + 2]; r.ok = true;
                    return r;
                }
            }
        }
    }
    return r;
}

static const char *meta_string(uint64_t src, uint32_t idx) {
    for (int wide = 0; wide < 2; wide++) {
        uint64_t esz = wide ? 16 : 24;
        uint64_t a = src + (uint64_t)idx * esz;
        uint8_t hdr[24] = {0};
        if (!rd(a, hdr, (size_t)esz)) continue;
        int32_t size = *(int32_t *)(hdr + 4);
        int64_t off = wide ? *(int32_t *)(hdr + 12) : *(int64_t *)(hdr + 16);
        if (size <= 0 || size > 400) continue;
        uint64_t cand[2] = { a + (uint64_t)off, a + esz + (uint64_t)off };
        for (int k = 0; k < 2; k++) {
            if (!in_img(cand[k])) continue;
            char buf[420];
            if (!rd(cand[k], buf, size)) continue;
            buf[size] = 0;
            bool ok = true;
            for (int i = 0; i < size; i++)
                if ((unsigned char)buf[i] < 0x20 || (unsigned char)buf[i] > 0x7e) { ok = false; break; }
            if (ok) return strdup(buf);
        }
    }
    return NULL;
}

static int find_method(uint64_t mo, const char *name) {
    // moc 的 qt_metacall 逐层减自己的 methodCount 再转给基类，所以传进去的 id 必须是
    // 「从最派生类开始、跳过的所有类的方法数」+ 本类内的下标。
    int base = 0;
    for (int g = 0; g < 16 && mo; g++) {
        uint64_t data = rd64(mo + 16), sdata = rd64(mo + 8);
        if (data && in_img(data) && sdata && in_img(sdata)) {
            int count = (int)rd32(data + 16);
            uint32_t mdoff = rd32(data + 20) * 4;      // 注意：uint32 下标
            if (count > 0 && count < 8192) {
                for (int i = 0; i < count; i++) {
                    const char *nm = meta_string(sdata, rd32(data + mdoff + (uint64_t)i * 20));
                    if (!nm) continue;
                    bool hit = !strcmp(nm, name);
                    free((void *)nm);
                    if (hit) return base + i;
                }
                base += count;
            }
        }
        mo = rd64(mo);      // superdata
    }
    return -1;
}

static int method_argc(uint64_t mo, const char *name) {
    for (int g = 0; g < 12 && mo; g++) {
        uint64_t data = rd64(mo + 16), sdata = rd64(mo + 8);
        if (data && in_img(data) && sdata && in_img(sdata)) {
            int count = (int)rd32(data + 16);
            uint32_t mdoff = rd32(data + 20) * 4;
            for (int i = 0; i < count && i < 4096; i++) {
                uint64_t e = data + mdoff + (uint64_t)i * 20;
                const char *nm = meta_string(sdata, rd32(e));
                if (!nm) continue;
                bool hit = !strcmp(nm, name);
                int argc = (int)rd32(e + 4);
                free((void *)nm);
                if (hit) return argc;
            }
        }
        mo = rd64(mo);
    }
    return -1;
}

// ═══════════════════════════ 运行时对象 ═══════════════════════════
static uint64_t g_hook_view = 0;
static uint64_t g_orig_vt = 0;
static uint64_t *g_shadow_vt_buf = NULL;

static const char *obj_class(uint64_t obj, char *buf, int sz, QtClass *out) {
    uint64_t vptr = rd64(obj);
    if (g_hook_view && obj == g_hook_view && g_shadow_vt_buf && vptr == (uint64_t)(g_shadow_vt_buf + 2)) {
        vptr = g_orig_vt;
    }
    if (!vptr || !in_rodata(vptr)) return NULL;
    // 活体对象的 vptr 指向 vtable+0x10，所以 vptr[0] 即 metaObject()，必须从 i=0 扫起
    for (int i = 0; i <= 8; i++) {
        uint64_t fn = rd64(vptr + (uint64_t)i * 8);
        if (!in_text(fn)) continue;
        uint64_t mo = decode_adrp(fn);
        if (!mo || !in_rodata(mo)) continue;
        const char *nm = class_name_of(mo, buf, sz);
        if (!nm) continue;
        if (out) {
            out->metaobj = mo; out->vtable = vptr; out->mo_idx = i; out->ok = true;
            out->qt_metacall = rd64(vptr + (uint64_t)(i + 2) * 8);
        }
        return nm;
    }
    return NULL;
}

static uint64_t find_instance(uint64_t vtable, const char *want) {
    // 多继承下 Qt 对象实例的 [0] 可能落在主 vtable 后的次级 vptr（如 +0x10）。
    // 用 mach_vm_region（与 qobjs 相同）遍历堆区间，避免 mach_vm_region_recurse 陷入大量 submap 碎片。
    static const uint64_t vt_offs[] = {0, 0x10, 0x8, 0x18, 0x20, 0x28};
    static uint8_t sbuf[64 << 10];
    uint64_t slo = (uint64_t)sbuf, shi = slo + sizeof sbuf;
    mach_vm_address_t addr = 0;
    int regions = 0;
    while (regions++ < 20000) {
        mach_vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj_name = MACH_PORT_NULL;
        if (mach_vm_region(g_task, &addr, &size, VM_REGION_BASIC_INFO_64,
                           (vm_region_info_t)&info, &cnt, &obj_name) != KERN_SUCCESS) break;
        if (obj_name != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), obj_name);
        if (!size) break;
        if (addr <= shi && addr + size >= slo) { addr += size; continue; }
        bool cand = !is_self_region(addr, size)
                    && (info.protection & VM_PROT_WRITE) && !(info.protection & VM_PROT_EXECUTE)
                    && addr >= 0x100000000ull && addr < 0x800000000000ull
                    && size >= 16 && size <= (512ull << 20);
        if (cand) {
            mach_vm_address_t p = addr, end = addr + size;
            while (p < end) {
                size_t n = (size_t)((end - p) < (mach_vm_address_t)sizeof sbuf ? (end - p) : (mach_vm_address_t)sizeof sbuf);
                memset(sbuf, 0, n);
                if (!raw_live_read(p, sbuf, n)) { p += n; continue; }
                for (size_t o = 0; o + 16 <= n; o += 8) {
                    uint64_t w0 = *(uint64_t *)(sbuf + o);
                    bool vt_hit = false;
                    for (size_t vi = 0; vi < sizeof vt_offs / sizeof *vt_offs; vi++) {
                        if (w0 == vtable + vt_offs[vi]) { vt_hit = true; break; }
                    }
                    if (!vt_hit) continue;
                    uint64_t obj = p + o;
                    uint64_t dp = rd64(obj + 8);
                    if (!dp || (dp & 7) || rd64(dp + 8) != obj) continue;
                    if (want) {
                        char b[128];
                        const char *nm2 = obj_class(obj, b, sizeof b, NULL);
                        if (!nm2 || strcmp(nm2, want)) continue;
                    }
                    return obj;
                }
                p += n;
            }
        }
        addr += size;
    }
    return 0;
}

// 诊断用：统计某个 vtable 在堆里有多少实例（不要求 d_ptr 校验通过也计入 loose）
// 不预先求 vtable：直接看每个可疑对象的 vptr[2]（metaObject()）解出来的地址是否等于目标 metaobject。
// 这是唯一不依赖 RTTI 的可靠判据（该构建没有任何 _ZTV/_ZTS）。
static uint64_t g_dbg_bytes, g_dbg_dcwords, g_dbg_fails, g_dbg_cand, g_dbg_cand_name;

static bool in_dc(uint64_t a) {
    for (int i = 0; i < g_nseg; i++)
        if (!strcmp(g_seg[i].name, "__DATA_CONST") || !strcmp(g_seg[i].name, "__const") ||
            !strcmp(g_seg[i].name, "__DATAS")) {
            if (a >= g_seg[i].va && a < g_seg[i].va + g_seg[i].size) return true;
        }
    return false;
}

static int scan_objects_by_meta(uint64_t mo, const char *want, uint64_t *firstOut, int *looseOut, int *regionsOut) {
    g_dbg_bytes = g_dbg_dcwords = g_dbg_fails = g_dbg_cand = g_dbg_cand_name = 0;
    mach_vm_address_t addr = 0;
    int regions = 0, hits = 0, loose = 0;
    uint64_t first = 0;
    const size_t CH0 = 4 << 20, CHMIN = 64 << 10;
    uint8_t *buf = (uint8_t *)malloc(CH0);
    if (!buf) return 0;
    note_scratch(buf, CH0);
    while (regions < 20000) {
        mach_vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object_name = MACH_PORT_NULL;
        if (mach_vm_region(g_task, &addr, &size, VM_REGION_BASIC_INFO_64,
                           (vm_region_info_t)&info, &cnt, &object_name) != KERN_SUCCESS) break;
        if (object_name != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object_name);
        regions++; g_dbg_cand++;
        if (!size) break;
        if (is_self_region(addr, size)) { addr += size; continue; }
        bool cand = (info.protection & VM_PROT_WRITE) && !(info.protection & VM_PROT_EXECUTE);
        if (cand) {
            mach_vm_address_t a = addr, end = addr + size;
            size_t CH = CH0;
            while (a < end) {
                size_t n = (size_t)((end - a) < (mach_vm_address_t)CH ? (end - a) : (mach_vm_address_t)CH);
                if (!raw_live_read(a, buf, n)) {          // 洞或不可读：缩小块继续
                    if (CH > CHMIN) { CH /= 2; continue; }
                    a += CHMIN;
                    continue;
                }
                g_dbg_bytes += n;
                for (size_t o = 0; o + 8 <= n; o += 8) {
                    uint64_t vptr = *(uint64_t *)(buf + o);
                    if (!vptr || !in_dc(vptr)) continue;
                    g_dbg_dcwords++;
                    uint64_t fn = rd64(vptr + 16);        // vtable[2] 通常是 metaObject()
                    bool match = false;
                    if (fn && in_text(fn) && decode_adrp(fn) == mo + g_slide) { match = true; g_dbg_fails++; }
                    else if (want) {                       // 兜底：按类名比对（metaObject 未必在 +16）
                        char cls[120];
                        uint64_t m2 = vt_lookup(vptr, cls, sizeof cls);
                        if (m2 && !strcmp(cls, want)) { match = true; g_dbg_cand_name++; }
                    }
                    if (!match) continue;
                    loose++;
                    uint64_t obj = a + o, dp = rd64(obj + 8);
                    if (!first) first = obj;   // 先记下候选，便于人工核对 d_ptr 布局
                    if (dp && rd64(dp + 8) == obj) { hits++; if (!first) first = obj; }
                }
                a += n;
                if (CH < CH0) CH *= 2;
            }
        }
        addr += size;
    }
    free(buf);
    if (firstOut) *firstOut = first;
    if (looseOut) *looseOut = loose;
    if (regionsOut) *regionsOut = regions;
    return hits;
}

/* 在可写内存里找 64 位十六进制字符串（微信把 db key 以 hex 串形式存在内存里）。
 * 只做候选收集，正确性由外部（离线用 wxq 打开库）验证。 */
#define HEXKEY_MAX 8192
static char g_hexkeys[HEXKEY_MAX][65];
static int g_hexn = 0;
static uint64_t g_hexbytes = 0;

static int hex_dup(const char *k) {
    for (int i = 0; i < g_hexn; i++) if (!memcmp(g_hexkeys[i], k, 64)) return 1;
    return 0;
}

static int scan_hex_keys(int *regionsOut) {
    g_hexn = 0; g_hexbytes = 0;
    mach_vm_address_t addr = 0;
    uint32_t depth = 0;
    int regions = 0;
    while (regions < 4000000) {
        mach_vm_size_t size = 0;
        vm_region_submap_info_data_64_t info;
        mach_msg_type_number_t cnt = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (mach_vm_region_recurse(g_task, &addr, &size, &depth,
                                   (vm_region_recurse_info_t)&info, &cnt) != KERN_SUCCESS) break;
        if (info.is_submap) { depth++; continue; }
        if (size < 256) { addr += size; depth = 0; continue; }
        regions++;
        bool cand = (info.protection & VM_PROT_WRITE) && !(info.protection & VM_PROT_EXECUTE)
                    && size <= (2048ull << 20);
        if (cand && g_hexn < HEXKEY_MAX) {
            const size_t CH = 4 << 20;
            uint8_t *buf = (uint8_t *)malloc(CH);
            if (buf) {
                for (mach_vm_address_t a = addr; a < addr + size; a += CH) {
                    size_t n = (size_t)((addr + size - a) < CH ? (addr + size - a) : CH);
                    if (!raw_live_read(a, buf, n)) continue;
                    g_hexbytes += n;
                    size_t i = 0;
                    while (i < n && g_hexn < HEXKEY_MAX) {
                        if (!isxdigit((unsigned char)buf[i])) { i++; continue; }
                        size_t j = i;
                        while (j < n && isxdigit((unsigned char)buf[j])) j++;
                        size_t len = j - i;
                        if (len == 64) {
                            char k[65];
                            memcpy(k, buf + i, 64); k[64] = 0;
                            for (int t = 0; t < 64; t++) k[t] = (char)tolower((unsigned char)k[t]);
                            if (!hex_dup(k)) memcpy(g_hexkeys[g_hexn++], k, 65);
                        }
                        i = j + 1;
                    }
                }
                free(buf);
            }
        }
        addr += size;
        depth = 0;
    }
    if (regionsOut) *regionsOut = regions;
    return g_hexn;
}

/* 按十六进制字节串在可写内存里定位（用于找 SQLCipher 的 salt，进而扒出旁边的 key）。
 * 命中后把地址与窗口 hex 回传，外部再按 32 字节窗口逐个试。 */
#define FB_MAX 16
static uint64_t g_fb_addr[FB_MAX];
static uint8_t  g_fb_win[FB_MAX][1024];
static int      g_fb_n = 0;

static int hex2bin(const char *h, uint8_t *out, size_t cap) {
    size_t n = 0;
    while (h[0] && h[1] && n < cap) {
        int hi = isdigit((unsigned char)h[0]) ? h[0] - '0' : tolower((unsigned char)h[0]) - 'a' + 10;
        int lo = isdigit((unsigned char)h[1]) ? h[1] - '0' : tolower((unsigned char)h[1]) - 'a' + 10;
        if (hi < 0 || hi > 15 || lo < 0 || lo > 15) break;
        out[n++] = (uint8_t)((hi << 4) | lo);
        h += 2;
    }
    return (int)n;
}

static int find_bytes(const uint8_t *pat, int plen, int win) {
    g_fb_n = 0;
    if (plen <= 0 || win <= 0 || win > 1024) return 0;
    mach_vm_address_t addr = 0;
    uint32_t depth = 0;
    int regions = 0;
    while (regions < 4000000 && g_fb_n < FB_MAX) {
        mach_vm_size_t size = 0;
        vm_region_submap_info_data_64_t info;
        mach_msg_type_number_t cnt = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (mach_vm_region_recurse(g_task, &addr, &size, &depth,
                                   (vm_region_recurse_info_t)&info, &cnt) != KERN_SUCCESS) break;
        if (info.is_submap) { depth++; continue; }
        if (size < 256) { addr += size; depth = 0; continue; }
        regions++;
        bool cand = (info.protection & VM_PROT_WRITE) && !(info.protection & VM_PROT_EXECUTE)
                    && size <= (2048ull << 20);
        if (cand) {
            const size_t CH = 4 << 20;
            uint8_t *buf = (uint8_t *)malloc(CH);
            if (buf) {
                for (mach_vm_address_t a = addr; a < addr + size && g_fb_n < FB_MAX; a += CH) {
                    size_t n = (size_t)((addr + size - a) < CH ? (addr + size - a) : CH);
                    if (!raw_live_read(a, buf, n)) continue;
                    for (size_t o = 0; o + (size_t)plen <= n && g_fb_n < FB_MAX; o++) {
                        if (memcmp(buf + o, pat, (size_t)plen)) continue;
                        uint64_t hit = a + o;
                        size_t back = (size_t)win / 2;
                        mach_vm_address_t w0 = (hit > back) ? hit - back : hit;
                        if (raw_live_read(w0, g_fb_win[g_fb_n], (size_t)win)) {
                            g_fb_addr[g_fb_n++] = hit;
                        }
                        o += (size_t)plen - 1;
                    }
                }
                free(buf);
            }
        }
        addr += size;
        depth = 0;
    }
    return g_fb_n;
}

/* 可写区域的 user_tag 直方图：用来判断该扫哪类内存（malloc / stack / image buffer） */
static void region_tags(char *out, int outn) {
    mach_vm_address_t addr = 0;
    uint32_t depth = 0;
    int regions = 0;
    struct { int tag; int cnt; uint64_t bytes; } h[64];
    int nh = 0;
    while (regions < 4000000) {
        mach_vm_size_t size = 0;
        vm_region_submap_info_data_64_t info;
        mach_msg_type_number_t cnt = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (mach_vm_region_recurse(g_task, &addr, &size, &depth,
                                   (vm_region_recurse_info_t)&info, &cnt) != KERN_SUCCESS) break;
        if (info.is_submap) { depth++; continue; }
        regions++;
        bool wr = (info.protection & VM_PROT_WRITE) && !(info.protection & VM_PROT_EXECUTE);
        if (wr) {
            int i = 0;
            for (; i < nh; i++) if (h[i].tag == (int)info.user_tag) break;
            if (i == nh && nh < 64) { h[nh].tag = (int)info.user_tag; h[nh].cnt = 0; h[nh].bytes = 0; nh++; }
            if (i < nh) { h[i].cnt++; h[i].bytes += size; }
        }
        addr += size;
        depth = 0;
    }
    size_t used = (size_t)snprintf(out, (size_t)outn, "{\"regions\":%d,\"tags\":[", regions);
    for (int i = 0; i < nh && used < (size_t)outn - 64; i++)
        used += (size_t)snprintf(out + used, (size_t)outn - used, "%s{\"tag\":%d,\"n\":%d,\"mb\":%llu}",
                                 i ? "," : "", h[i].tag, h[i].cnt, (unsigned long long)(h[i].bytes >> 20));
    snprintf(out + used, (size_t)outn - used, "]}");
}

static int scan_instances(uint64_t vtable, uint64_t *firstOut, int *looseOut, int *regionsOut) {
    mach_vm_address_t addr = 0;
    int regions = 0, hits = 0, loose = 0;
    uint64_t first = 0;
    uint32_t depth = 0;
    while (regions < 20000) {
        mach_vm_size_t size = 0;
        vm_region_submap_info_data_64_t info;
        mach_msg_type_number_t cnt = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (mach_vm_region_recurse(g_task, &addr, &size, &depth,
                                   (vm_region_recurse_info_t)&info, &cnt) != KERN_SUCCESS) break;
        // 关键：malloc 的堆是 submap，depth==0 拿到的保护位常是 0，
        // 必须继续下钻，否则整片堆都被跳过（之前 count 恒为 0 就是这个原因）。
        if (info.is_submap) { depth++; continue; }
        regions++;
        bool cand = (info.protection & VM_PROT_WRITE) && !(info.protection & VM_PROT_EXECUTE)
                    && size >= 8 && size <= (1024ull << 20);
        if (cand) {
            const size_t CH = 1 << 20;
            uint8_t *buf = (uint8_t *)malloc(CH);
            if (buf) {
                for (mach_vm_address_t a = addr; a < addr + size; a += CH) {
                    size_t n = (size_t)((addr + size - a) < CH ? (addr + size - a) : CH);
                    if (!raw_live_read(a, buf, n)) continue;
                    for (size_t o = 0; o + 8 <= n; o += 8) {
                        if (*(uint64_t *)(buf + o) != vtable) continue;
                        loose++;
                        uint64_t obj = a + o, dp = rd64(obj + 8);
                        if (dp && rd64(dp + 8) == obj) { hits++; if (!first) first = obj; }
                        else if (!first) first = obj;
                    }
                }
                free(buf);
            }
        }
        addr += size;
        depth = 0;
    }
    if (firstOut) *firstOut = first;
    if (looseOut) *looseOut = loose;
    if (regionsOut) *regionsOut = regions;
    return hits;
}

static int qt_children(uint64_t obj, uint64_t *out, int max);

static uint64_t find_child(uint64_t root, const char *want, int depth, char *outName, int outSz) {
    if (depth < 0 || !root) return 0;
    uint64_t kids[512];
    int k = qt_children(root, kids, 512);
    for (int i = 0; i < k; i++) {
        uint64_t child = kids[i];
        char nm[128];
        if (!obj_class(child, nm, sizeof nm, NULL)) continue;
        if (want && strstr(nm, want)) {
            if (outName) snprintf(outName, outSz, "%s", nm);
            return child;
        }
        if (want && depth > 0) {
            uint64_t deep = find_child(child, want, depth - 1, outName, outSz);
            if (deep) return deep;
        }
    }
    return 0;
}

// Qt 5.15.14 QString = 8 字节指针 { QArrayData *d; }
// QArrayData 布局：ref(0, int32) size(4, int32) alloc(8, uint32) offset(16, int64) → data = blk + offset。
// ref 设 -1（static），Qt 5 的 deref() 会跳过释放。
static void *make_qstring(const char *utf8, int *nchars) {
    NSString *s = [NSString stringWithUTF8String:utf8 ?: ""];
    NSUInteger len = s.length;
    if (len > 16380) len = 16380;
    uint8_t *blk = (uint8_t *)calloc(1, 24 + (len + 1) * 2);
    if (!blk) { *nchars = 0; return NULL; }
    *(int32_t *)(blk + 0) = -1;               // RefCount = static
    *(int32_t *)(blk + 4) = (int32_t)len;     // size
    *(uint32_t *)(blk + 8) = (uint32_t)len;   // alloc:31 | capacityReserved:1
    *(int64_t *)(blk + 16) = 24;              // offset → data
    if (len > 0) {
        [s getCharacters:(unichar *)(blk + 24) range:NSMakeRange(0, len)];
    }
    *nchars = (int)len;
    return blk;
}

typedef int (*qt_metacall_fn)(void *self, int call, int id, void **args);

static int g_view_kind;   // 0 未定 1 slot 2 key
static uint64_t g_view, g_input;
static char g_input_class[128];
static char g_last_err[256];
static char g_cls_out[128];

struct SendChainInfo {
    uint64_t metaobj;
    uint64_t vtable;
    uint64_t qt_metacall;
    uint64_t qt_static_metacall;
    uint64_t send_case;
    uint64_t send_impl;
    uint64_t send_builder;
    int send_id;
    int mo_idx;
    bool ok;
};

// 从 qt_static_metacall 跳转表解出指定 method id 的 case 与尾调用实现地址
static void decode_smc_case(uint64_t smc, int method_id, uint64_t *case_out, uint64_t *impl_out) {
    *case_out = 0; *impl_out = 0;
    if (!smc || !in_text(smc) || method_id < 0 || method_id > 128) return;
    uint64_t tbl = 0, base = 0;
    uint64_t pages[32] = {0};
    for (int k = 0; k < 48; k++) {
        uint64_t va = smc + (uint64_t)k * 4;
        uint32_t ins = rd32(va);
        if ((ins & 0x9F000000) == 0x90000000) {
            int64_t immlo = (ins >> 29) & 3, immhi = (ins >> 5) & 0x7FFFF;
            int64_t imm = (immhi << 2) | immlo;
            if (imm & (1 << 20)) imm -= (1 << 21);
            pages[ins & 31] = (va & ~0xFFFULL) + ((uint64_t)imm << 12);
        } else if ((ins & 0x7F800000) == 0x11000000) {
            int rn = (ins >> 5) & 31;
            uint64_t imm12 = (ins >> 10) & 0xFFF;
            if (ins & (1u << 22)) imm12 <<= 12;
            if (pages[rn]) tbl = pages[rn] + imm12;
        } else if ((ins & 0x9F000000) == 0x10000000) { // ADR
            int64_t immlo = (ins >> 29) & 3, immhi = (ins >> 5) & 0x7FFFF;
            int64_t imm = (immhi << 2) | immlo;
            if (imm & (1 << 20)) imm -= (1 << 21);
            base = va + (uint64_t)imm;
        } else if ((ins & 0xFFFFFC1F) == 0xD61F0000 && tbl && base) { // BR
            uint8_t b = 0;
            if (!rd(tbl + (uint64_t)method_id, &b, 1)) break;
            uint64_t ca = base + (uint64_t)b * 4;
            if (!in_text(ca)) break;
            *case_out = ca;
            for (int j = 0; j < 12; j++) {
                uint64_t cva = ca + (uint64_t)j * 4;
                uint32_t cins = rd32(cva);
                if ((cins & 0xFC000000) == 0x14000000) { // B
                    int32_t imm = (int32_t)(cins & 0x3FFFFFF);
                    if (imm & (1 << 25)) imm -= (1 << 26);
                    uint64_t tgt = cva + (int64_t)imm * 4;
                    if (in_text(tgt)) { *impl_out = tgt; break; }
                }
            }
            break;
        }
    }
}

static SendChainInfo resolve_send_chain(void) {
    SendChainInfo info = {};
    QtClass c = find_class("mmui::ChatInputView");
    if (!c.ok) return info;
    info.metaobj = c.metaobj;
    info.vtable = c.vtable;
    info.qt_metacall = c.qt_metacall;
    info.mo_idx = c.mo_idx;
    info.qt_static_metacall = rd64(c.metaobj + 24);
    info.send_id = find_method(c.metaobj, "Send");
    if (info.qt_static_metacall && info.send_id >= 0) {
        decode_smc_case(info.qt_static_metacall, info.send_id, &info.send_case, &info.send_impl);
    }
    // 从 Send_impl 末尾的几条 BL 里找发消息构建器（紧邻两个 0x74c4f4 清理调用之前）
    if (info.send_impl && in_text(info.send_impl)) {
        uint64_t bls[32] = {0};
        int nb = 0;
        for (int k = 0; k < 140; k++) {
            uint64_t va = info.send_impl + (uint64_t)k * 4;
            uint32_t ins = rd32(va);
            if (ins == 0xD65F03C0 && k > 8) break;
            if ((ins & 0xFC000000) == 0x94000000 && nb < 32) {
                int32_t imm = (int32_t)(ins & 0x3FFFFFF);
                if (imm & (1 << 25)) imm -= (1 << 26);
                bls[nb++] = va + (int64_t)imm * 4;
            }
        }
        if (nb >= 3 && bls[nb - 1] == bls[nb - 2]) {
            info.send_builder = bls[nb - 3];
        } else if (nb >= 1) {
            info.send_builder = bls[nb - 1];
        }
    }
    info.ok = true;
    return info;
}

struct CoreSendInfo {
    uint64_t co_send_str;
    uint64_t co_send_text;
    uint64_t send_text;
    uint64_t send_text_closure;
    uint64_t get_account_ctx;
    uint64_t get_service_hub;
    uint64_t get_send_msg_svc;
    uint64_t send_msg_tag_vt;
    uint64_t get_service_create;
    uint64_t find_existing_svc;
    bool ok;
    char err[128];
};

static void load_func_starts(void) {
    static bool tried = false;
    if (tried) return;
    tried = true;
    Seg *tseg = seg_of("__TEXT");
    if (!tseg || !g_fs_off || !g_fs_size) return;
    const uint8_t *fs_ptr = NULL;
    uint8_t *owned = NULL;
    if (!g_live && g_file) {
        if ((uint64_t)g_fs_off + g_fs_size <= g_filelen) fs_ptr = g_file + g_fs_off;
    } else if (g_live) {
        Seg *le = seg_of("__LINKEDIT");
        if (le && g_fs_off >= le->off && (g_fs_off - le->off) + g_fs_size <= le->size) {
            owned = (uint8_t *)malloc(g_fs_size);
            if (owned && raw_live_read(le->va + (g_fs_off - le->off), owned, g_fs_size)) {
                fs_ptr = owned;
            }
        }
    }
    if (!fs_ptr) { if (owned) free(owned); return; }
    int cap = 65536, cnt = 0;
    uint64_t *arr = (uint64_t *)malloc((size_t)cap * sizeof(uint64_t));
    if (!arr) { if (owned) free(owned); return; }
    const uint8_t *p = fs_ptr, *end = fs_ptr + g_fs_size;
    uint64_t cur = 0;
    while (p < end) {
        uint64_t val = 0;
        int shift = 0;
        while (p < end) {
            uint8_t b = *p++;
            val |= (uint64_t)(b & 0x7F) << shift;
            if ((b & 0x80) == 0) break;
            shift += 7;
        }
        if (val == 0) break;
        cur += val;
        if (cnt >= cap) {
            cap *= 2;
            uint64_t *n = (uint64_t *)realloc(arr, (size_t)cap * sizeof(uint64_t));
            if (!n) break;
            arr = n;
        }
        arr[cnt++] = tseg->va + cur;
    }
    g_fn_starts = arr;
    g_fn_count = cnt;
    if (owned) free(owned);
}

static uint64_t find_func_start(uint64_t va, const uint32_t *insns, uint64_t text_va) {
    load_func_starts();
    if (g_fn_count > 0 && g_fn_starts) {
        int lo = 0, hi = g_fn_count;
        while (lo < hi) {
            int mid = lo + (hi - lo) / 2;
            if (g_fn_starts[mid] <= va) lo = mid + 1;
            else hi = mid;
        }
        if (lo > 0) return g_fn_starts[lo - 1];
    }
    // Fallback：向前回溯 prologue
    if (!insns || va < text_va) return 0;
    size_t idx = (size_t)((va - text_va) / 4);
    size_t lo = (idx > 4096) ? (idx - 4096) : 0;
    for (size_t k = idx; k > lo; k--) {
        uint32_t ins = insns[k];
        bool is_sub_sp = ((ins & 0xFF8003FF) == 0xD10003FF);
        bool is_stp_pre = ((ins & 0xFFE003E0) == 0xA9A003E0 || (ins & 0xFFE003E0) == 0xA98003E0);
        if (!is_sub_sp && !is_stp_pre) continue;
        // 确认前一条是函数边界指令或紧接 1..6 条内有 add x29, sp, #imm
        bool has_fp = false;
        for (size_t j = 1; j <= 7 && k + j <= idx; j++) {
            if ((insns[k + j] & 0xFF8003FF) == 0x910003FD) { has_fp = true; break; }
        }
        if (!has_fp) continue;
        if (k == 0) return text_va;
        uint32_t prev = insns[k - 1];
        if (prev == 0xD65F03C0 || (prev & 0xFC000000) == 0x14000000 ||
            (prev & 0xFFE0001F) == 0xD4200000 || prev == 0xD503201F) {
            return text_va + (uint64_t)k * 4;
        }
    }
    return 0;
}

static inline uint64_t fast_adrp_add(const uint32_t *insns, size_t k, size_t n_ins, uint64_t text_va) {
    uint32_t i0 = insns[k];
    if ((i0 & 0x9F000000) != 0x90000000) return 0;
    int64_t immlo = (i0 >> 29) & 3, immhi = (i0 >> 5) & 0x7FFFF;
    int64_t imm = (immhi << 2) | immlo;
    if (imm & (1 << 20)) imm -= (1 << 21);
    uint64_t page = ((text_va + (uint64_t)k * 4) & ~0xFFFULL) + ((uint64_t)imm << 12);
    int rd_reg = (int)(i0 & 0x1F);
    for (size_t j = 1; j <= 3 && k + j < n_ins; j++) {
        uint32_t i1 = insns[k + j];
        if ((i1 & 0xFFC00000) == 0x91000000 && (int)((i1 >> 5) & 0x1F) == rd_reg) {
            uint64_t imm12 = (i1 >> 10) & 0xFFF;
            if (i1 & (1u << 22)) imm12 <<= 12;
            return page + imm12;
        }
    }
    return 0;
}

static inline uint64_t fast_adr(const uint32_t *insns, size_t k, uint64_t text_va) {
    uint32_t i0 = insns[k];
    if ((i0 & 0x9F000000) != 0x10000000) return 0;
    int64_t immlo = (i0 >> 29) & 3, immhi = (i0 >> 5) & 0x7FFFF;
    int64_t imm = (immhi << 2) | immlo;
    if (imm & (1 << 20)) imm -= (1 << 21);
    return (text_va + (uint64_t)k * 4) + imm;
}

static inline uint64_t fast_adr_or_adrp_add(const uint32_t *insns, size_t k, size_t n_ins, uint64_t text_va, int *rd_out) {
    uint64_t a = fast_adr(insns, k, text_va);
    if (a) { if (rd_out) *rd_out = (int)(insns[k] & 0x1F); return a; }
    a = fast_adrp_add(insns, k, n_ins, text_va);
    if (a && rd_out) *rd_out = (int)(insns[k] & 0x1F);
    return a;
}

static inline uint64_t fast_bl_target(const uint32_t *insns, size_t k, uint64_t text_va) {
    uint32_t ins = insns[k];
    if ((ins & 0xFC000000) != 0x94000000) return 0;
    int32_t imm = (int32_t)(ins & 0x3FFFFFF);
    if (imm & (1 << 25)) imm -= (1 << 26);
    return (text_va + (uint64_t)k * 4) + (int64_t)imm * 4;
}

static CoreSendInfo resolve_core_chain(void) {
    static CoreSendInfo cached = {};
    static bool done = false;
    if (done) return cached;
    done = true;

    CoreSendInfo &info = cached;
    Seg *tx = NULL;
    for (int i = 0; i < g_nseg; i++) if (g_seg[i].is_text) { tx = &g_seg[i]; break; }
    Seg *cs = seg_of("__cstring");
    if (!cs) cs = seg_of("__TEXT");
    if (!tx || !cs) {
        snprintf(info.err, sizeof info.err, "missing __text or __cstring");
        return info;
    }
    const uint8_t *cs_ptr = g_live ? (const uint8_t *)(uintptr_t)cs->va : (g_file + cs->off);
    uint64_t cs_len = g_live ? cs->size : clamp_size(cs->off, cs->size);
    const char *needle = "CoSendTextMessage";
    size_t nlen = strlen(needle);
    for (uint64_t off = 0; off + nlen + 1 <= cs_len; off++) {
        if (cs_ptr[off] == 'C' && (off == 0 || cs_ptr[off - 1] == 0) &&
            memcmp(cs_ptr + off, needle, nlen + 1) == 0) {
            info.co_send_str = cs->va + off;
            break;
        }
    }
    if (!info.co_send_str) {
        snprintf(info.err, sizeof info.err, "CoSendTextMessage string not found");
        return info;
    }

    const uint32_t *insns = (const uint32_t *)(g_live ? (const void *)(uintptr_t)tx->va : (const void *)(g_file + tx->off));
    uint64_t tx_bytes = g_live ? tx->size : clamp_size(tx->off, tx->size);
    size_t n_ins = (size_t)(tx_bytes / 4);

    // 1) CoSendTextMessage：引用 "CoSendTextMessage" 的函数
    for (size_t k = 0; k < n_ins; k++) {
        if (fast_adrp_add(insns, k, n_ins, tx->va) == info.co_send_str) {
            uint64_t fn = find_func_start(tx->va + (uint64_t)k * 4, insns, tx->va);
            if (fn) { info.co_send_text = fn; break; }
        }
    }
    if (!info.co_send_text) {
        snprintf(info.err, sizeof info.err, "CoSendTextMessage xref not found");
        return info;
    }

    // 2) SendText：调用 CoSendTextMessage 且自身被 SendTextAsync closure 调用（前含 GetAccountCtx/GetServiceHub/GetSendMsgService 三连 BL）
    uint64_t co_callers[16] = {0};
    int n_co = 0;
    for (size_t k = 0; k < n_ins && n_co < 16; k++) {
        if (fast_bl_target(insns, k, tx->va) == info.co_send_text) {
            uint64_t fn = find_func_start(tx->va + (uint64_t)k * 4, insns, tx->va);
            if (!fn) continue;
            bool dup = false;
            for (int j = 0; j < n_co; j++) if (co_callers[j] == fn) { dup = true; break; }
            if (!dup) co_callers[n_co++] = fn;
        }
    }

    for (size_t k = 0; k < n_ins && !info.ok; k++) {
        uint64_t tgt = fast_bl_target(insns, k, tx->va);
        if (!tgt) continue;
        bool hit = false;
        for (int j = 0; j < n_co; j++) if (co_callers[j] == tgt) { hit = true; break; }
        if (!hit) continue;
        uint64_t c_bl_va = tx->va + (uint64_t)k * 4;
        uint64_t c_fn = find_func_start(c_bl_va, insns, tx->va);
        if (!c_fn || c_bl_va <= c_fn || (c_bl_va - c_fn) > 0x100) continue;
        size_t s_idx = (size_t)((c_fn - tx->va) / 4);
        uint64_t bls[12] = {0};
        int nb = 0;
        for (size_t m = s_idx; m < k && nb < 12; m++) {
            uint64_t b = fast_bl_target(insns, m, tx->va);
            if (b && in_text(b)) bls[nb++] = b;
        }
        if (nb >= 3) {
            info.send_text = tgt;
            info.send_text_closure = c_fn;
            info.get_account_ctx = bls[nb - 3];
            info.get_service_hub = bls[nb - 2];
            info.get_send_msg_svc = bls[nb - 1];
            // 从 GetSendMsgService 里解出 tag vtable、GetService_create 与 ServiceHub_FindExisting（绕过 zcoro TLS 守卫）
            if (info.get_send_msg_svc >= tx->va) {
                size_t gidx = (size_t)((info.get_send_msg_svc - tx->va) / 4);
                bool seen_b = false;
                for (size_t q = 0; q < 70 && gidx + q < n_ins; q++) {
                    if (!info.send_msg_tag_vt && q < 20) {
                        uint64_t ad = fast_adrp_add(insns, gidx + q, n_ins, tx->va);
                        if (ad && in_rodata(ad)) info.send_msg_tag_vt = ad;
                    }
                    uint32_t gi = insns[gidx + q];
                    if ((gi & 0xFC000000) == 0x14000000 && q > 4) seen_b = true;
                    if (seen_b && !info.get_service_create) {
                        uint64_t gc = fast_bl_target(insns, gidx + q, tx->va);
                        if (gc && in_text(gc)) {
                            info.get_service_create = gc;
                            break;
                        }
                    }
                }
                if (info.get_service_create >= tx->va) {
                    size_t cidx = (size_t)((info.get_service_create - tx->va) / 4);
                    for (size_t q = 0; q < 60 && cidx + q < n_ins; q++) {
                        uint64_t fe = fast_bl_target(insns, cidx + q, tx->va);
                        if (fe && in_text(fe)) {
                            info.find_existing_svc = fe;
                            break;
                        }
                    }
                }
            }
            info.ok = (info.send_msg_tag_vt && info.get_service_create && info.find_existing_svc);
        }
    }
    if (!info.ok && n_co > 0) {
        // 至少记下第一个候选 SendText，便于诊断
        info.send_text = co_callers[0];
        snprintf(info.err, sizeof info.err, "SendTextAsync closure chain not matched");
    } else if (!info.ok) {
        snprintf(info.err, sizeof info.err, "no callers of CoSendTextMessage");
    }
    return info;
}

#ifndef WXAGENT_CLI
static bool on_main(void (^blk)(void));
// CoSendTextMessage 的第 5 个参数（32 字节引用/回复结构）：无引用时 refer_flag = -1、quote_str 为空
struct CoQuoteReq {
    int32_t refer_flag;
    uint32_t _pad;
    std::string quote_str;
};
static_assert(sizeof(CoQuoteReq) == 32, "CoQuoteReq size must match 0x20");

using GetAccountCtxFn   = std::shared_ptr<void>(*)(void);
using GetServiceHubFn   = std::shared_ptr<void>(*)(void *);
using TagKeyFn          = const char *(*)(void *);
using FindExistingSvcFn = void *(*)(void *, const std::string *);
using GetServiceCreateFn = std::shared_ptr<void>(*)(void *, void *);
using CoSendTextMsgFn   = int64_t (*)(void *, const std::string *, const std::string *,
                                      const std::string *, const CoQuoteReq *,
                                      const std::string *);
static uint64_t g_core_seq = 0;

struct CoreHandlesDiag {
    uint64_t account_ctx;
    uint64_t service_hub;
    uint64_t send_msg_svc;
    int64_t local_id;
    bool ok;
    char err[128];
};

static CoreHandlesDiag core_probe_or_send(const CoreSendInfo &ci, const char *wxid,
                                          const char *text, bool do_send) {
    CoreHandlesDiag out = {};
    if (!ci.ok || !ci.get_account_ctx || !ci.get_service_hub ||
        !ci.send_msg_tag_vt || !ci.get_service_create || !ci.find_existing_svc ||
        (do_send && !ci.co_send_text)) {
        snprintf(out.err, sizeof out.err, "%s", ci.err[0] ? ci.err : "core chain unresolved");
        return out;
    }
    __block CoreHandlesDiag r = {};
    bool ran = on_main(^{
        auto get_ctx = (GetAccountCtxFn)(uintptr_t)ci.get_account_ctx;
        auto get_hub = (GetServiceHubFn)(uintptr_t)ci.get_service_hub;
        auto find_svc = (FindExistingSvcFn)(uintptr_t)ci.find_existing_svc;
        auto get_svc_sync = (GetServiceCreateFn)(uintptr_t)ci.get_service_create;

        std::shared_ptr<void> acc = get_ctx();
        r.account_ctx = (uint64_t)(uintptr_t)acc.get();
        if (!acc) { snprintf(r.err, sizeof r.err, "AccountContext is null (not logged in?)"); return; }
        std::shared_ptr<void> hub = get_hub(acc.get());
        r.service_hub = (uint64_t)(uintptr_t)hub.get();
        if (!hub) { snprintf(r.err, sizeof r.err, "ServiceHub is null (not logged in?)"); return; }

        void *tag_obj = (void *)(uintptr_t)ci.send_msg_tag_vt;
        uint64_t key_fn_va = *(uint64_t *)(uintptr_t)(ci.send_msg_tag_vt + 16);
        const char *svc_key = ((TagKeyFn)(uintptr_t)key_fn_va)(&tag_obj);
        if (!svc_key || !svc_key[0]) { snprintf(r.err, sizeof r.err, "empty SendMsgService key"); return; }
        std::string key_str(svc_key);
        void *existing = find_svc(hub.get(), &key_str);
        if (!existing) {
            snprintf(r.err, sizeof r.err, "SendMsgService not initialized (please scan QR / login WeChat)");
            return;
        }
        std::shared_ptr<void> svc = get_svc_sync(hub.get(), &tag_obj);
        r.send_msg_svc = (uint64_t)(uintptr_t)svc.get();
        if (!svc) { snprintf(r.err, sizeof r.err, "SendMsgService is null"); return; }
        if (!do_send) { r.ok = true; return; }
        if (!wxid || !wxid[0]) { snprintf(r.err, sizeof r.err, "empty wxid"); return; }
        auto cosend_fn = (CoSendTextMsgFn)(uintptr_t)ci.co_send_text;
        std::string to_str(wxid);
        std::string msg_str(text ?: "");
        std::string seq_str = std::to_string(++g_core_seq);
        CoQuoteReq quote = {-1, 0, {}};
        std::string ext_str;
        r.local_id = cosend_fn(svc.get(), &to_str, &msg_str, &seq_str, &quote, &ext_str);
        r.ok = (r.local_id > 0);
        if (!r.ok) snprintf(r.err, sizeof r.err, "CoSendTextMessage returned %lld (unknown wxid?)", (long long)r.local_id);
    });
    if (!ran) {
        snprintf(out.err, sizeof out.err, "main queue timeout");
        return out;
    }
    return r;
}
#endif

// ═══════════════════════════ 通用底层 CGI 引擎 (Raw-PB CGI Bridge) ═══════════════════════════
struct CgiEngineInfo {
    uint64_t async_send_req;
    uint64_t send_cgi_core;
    uint64_t cgi_task_init;
    uint64_t autobuf_write;
    uint64_t autobuf_ptr;
    uint64_t autobuf_len;
    uint64_t get_account_ctx_raw;
    uint64_t get_device_id;
    uint64_t pat_wrap;
    uint64_t pat_task_vt;
    uint64_t pat_cmdid;
    bool ok;
    char err[128];
};

static uint64_t find_cstring_va(const char *needle) {
    Seg *cs = seg_of("__cstring");
    if (!cs) cs = seg_of("__TEXT");
    if (!cs) return 0;
    const uint8_t *ptr = g_live ? (const uint8_t *)(uintptr_t)cs->va : (g_file + cs->off);
    uint64_t len = g_live ? cs->size : clamp_size(cs->off, cs->size);
    size_t nlen = strlen(needle);
    for (uint64_t off = 0; off + nlen + 1 <= len; off++) {
        if (ptr[off] == (uint8_t)needle[0] && (off == 0 || ptr[off - 1] == 0) &&
            memcmp(ptr + off, needle, nlen + 1) == 0) {
            return cs->va + off;
        }
    }
    return 0;
}

static uint64_t resolve_cgi_cmdid_by_uri(const char *uri, uint64_t fallback_cmdid) {
    uint64_t str_va = find_cstring_va(uri);
    if (!str_va) return fallback_cmdid;
    Seg *tx = NULL;
    for (int i = 0; i < g_nseg; i++) if (g_seg[i].is_text) { tx = &g_seg[i]; break; }
    if (!tx) return fallback_cmdid;
    const uint32_t *insns = (const uint32_t *)(g_live ? (const void *)(uintptr_t)tx->va : (const void *)(g_file + tx->off));
    size_t n_ins = (size_t)((g_live ? tx->size : clamp_size(tx->off, tx->size)) / 4);
    for (size_t k = 0; k < n_ins; k++) {
        if (fast_adrp_add(insns, k, n_ins, tx->va) == str_va) {
            // 在 CgiConfig 描述符构造中，紧接 URI 加载之前通常有 MOV W?, #cmdid
            size_t lo = k > 18 ? k - 18 : 0;
            for (size_t j = k; j > lo; j--) {
                uint32_t ins = insns[j];
                // MOVZ Wd, #imm16 -> (ins & 0xFFE00000) == 0x52800000 (or shift 16: 0x52A00000)
                if ((ins & 0xFF800000) == 0x52800000) {
                    uint32_t hw = (ins >> 21) & 3;
                    uint64_t imm = ((uint64_t)((ins >> 5) & 0xFFFF)) << (hw * 16);
                    if (imm > 10 && imm < 100000 && imm != 0x20 && imm != 0x28 && imm != 0x30) {
                        // 验证不是 operator new 长度：检查下一条是否 MOVK，或者 cmdid != 常见 malloc 大小
                        if (j + 1 < k && (insns[j + 1] & 0xFF800000) == 0x72800000 &&
                            (insns[j + 1] & 0x1F) == (ins & 0x1F)) {
                            uint32_t hw2 = (insns[j + 1] >> 21) & 3;
                            imm |= ((uint64_t)((insns[j + 1] >> 5) & 0xFFFF)) << (hw2 * 16);
                        }
                        if (imm >= 100 || imm == 36 || imm == 37 || imm == 34 || imm == 71) return imm;
                    }
                }
            }
        }
    }
    return fallback_cmdid;
}

static CgiEngineInfo resolve_cgi_engine(void) {
    static CgiEngineInfo cached = {};
    static bool done = false;
    if (done) return cached;
    done = true;

    CgiEngineInfo &info = cached;
    Seg *tx = NULL;
    for (int i = 0; i < g_nseg; i++) if (g_seg[i].is_text) { tx = &g_seg[i]; break; }
    if (!tx) { snprintf(info.err, sizeof info.err, "missing __text"); return info; }
    const uint32_t *insns = (const uint32_t *)(g_live ? (const void *)(uintptr_t)tx->va : (const void *)(g_file + tx->off));
    size_t n_ins = (size_t)((g_live ? tx->size : clamp_size(tx->off, tx->size)) / 4);

    uint64_t pat_str = find_cstring_va("/cgi-bin/micromsg-bin/sendpat");
    if (!pat_str) { snprintf(info.err, sizeof info.err, "sendpat string not found"); return info; }

    // 1) 找引用 sendpat 且含 BL AsyncSendRequest 的 Wrap_sendpat 函数
    uint64_t ser_fn = 0;
    for (size_t k = 0; k < n_ins; k++) {
        if (fast_adrp_add(insns, k, n_ins, tx->va) != pat_str) continue;
        uint64_t fn = find_func_start(tx->va + (uint64_t)k * 4, insns, tx->va);
        if (!fn) continue;
        size_t f_idx = (size_t)((fn - tx->va) / 4);
        size_t lim = f_idx + 120 < n_ins ? f_idx + 120 : n_ins;
        uint64_t text_bls[8] = {0};
        size_t text_bl_idx[8] = {0};
        int nbl = 0;
        for (size_t j = f_idx; j < lim && nbl < 8; j++) {
            uint64_t tgt = fast_bl_target(insns, j, tx->va);
            if (tgt && in_text(tgt)) { text_bls[nbl] = tgt; text_bl_idx[nbl] = j; nbl++; }
            if (insns[j] == 0xD65F03C0 && j > f_idx + 8) break;
        }
        // Wrap_sendpat 含 1..2 个 text BL，最后一个 text BL 即 AsyncSendRequest（前一条或前几条用 X5 加载 ser_fn）
        if (nbl >= 1) {
            size_t ak = text_bl_idx[nbl - 1];
            uint64_t cand_ser = 0;
            for (size_t p = (ak > 16 ? ak - 16 : f_idx); p < ak; p++) {
                int rd = -1;
                uint64_t addr = fast_adr_or_adrp_add(insns, p, n_ins, tx->va, &rd);
                if (addr && in_text(addr) && rd == 5) { cand_ser = addr; break; }
            }
            if (cand_ser) {
                info.pat_wrap = fn;
                info.async_send_req = text_bls[nbl - 1];
                ser_fn = cand_ser;
                break;
            }
        }
    }
    if (!info.pat_wrap || !info.async_send_req || !ser_fn) {
        snprintf(info.err, sizeof info.err, "Wrap_sendpat/AsyncSendRequest not found");
        return info;
    }
    info.pat_cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/sendpat", 849);

    // 2) 从 AsyncSendRequest 里的 closure vtable[6] 找 SendCgiCore (0x3f17154，紧邻 AsyncSendRequest 之前)
    {
        size_t a_idx = (size_t)((info.async_send_req - tx->va) / 4);
        size_t a_lim = a_idx + 180 < n_ins ? a_idx + 180 : n_ins;
        uint64_t clo_vt = 0;
        for (size_t j = a_idx; j < a_lim; j++) {
            uint64_t ad = fast_adr_or_adrp_add(insns, j, n_ins, tx->va, NULL);
            if (ad && in_rodata(ad)) {
                uint64_t vt6 = rd64(ad + 48);
                if (vt6 && in_text(vt6)) { clo_vt = ad; break; }
            }
            if (insns[j] == 0xD65F03C0 && j > a_idx + 8) break;
        }
        if (clo_vt) {
            uint64_t clo_call = rd64(clo_vt + 48);
            size_t c_idx = (size_t)((clo_call - tx->va) / 4);
            size_t c_lim = c_idx + 260 < n_ins ? c_idx + 260 : n_ins;
            for (size_t j = c_idx; j < c_lim; j++) {
                uint64_t b = fast_bl_target(insns, j, tx->va);
                if (b && in_text(b) && b < info.async_send_req && (info.async_send_req - b) < 0x1000) {
                    info.send_cgi_core = b;
                    break;
                }
            }
        }
    }

    // 3) 从 ser_fn -> task_ctor -> pat_task_vt + cgi_task_init + autobuf + get_account_ctx_raw + get_device_id
    uint64_t task_ctor = 0;
    {
        size_t s_idx = (size_t)((ser_fn - tx->va) / 4);
        size_t s_lim = s_idx + 40 < n_ins ? s_idx + 40 : n_ins;
        for (size_t j = s_idx; j < s_lim; j++) {
            uint64_t b = fast_bl_target(insns, j, tx->va);
            if (b && in_text(b)) { task_ctor = b; break; }
        }
    }
    if (task_ctor) {
        size_t t_idx = (size_t)((task_ctor - tx->va) / 4);
        size_t t_lim = t_idx + 60 < n_ins ? t_idx + 60 : n_ins;
        uint64_t bls[6] = {0};
        int nb = 0;
        for (size_t j = t_idx; j < t_lim; j++) {
            if (!info.pat_task_vt) {
                uint64_t ad = fast_adr_or_adrp_add(insns, j, n_ins, tx->va, NULL);
                if (ad && in_rodata(ad)) {
                    uint64_t v2 = rd64(ad + 16), v3 = rd64(ad + 24);
                    if (v2 && v3 && in_text(v2) && in_text(v3)) info.pat_task_vt = ad;
                }
            }
            uint64_t b = fast_bl_target(insns, j, tx->va);
            if (b && in_text(b) && nb < 6) bls[nb++] = b;
            if (insns[j] == 0xD65F03C0 && j > t_idx + 4) break;
        }
        if (nb >= 3) info.cgi_task_init = bls[nb - 1];
    }

    if (info.pat_task_vt) {
        uint64_t req2buf = rd64(info.pat_task_vt + 16);
        uint64_t buf2resp = rd64(info.pat_task_vt + 24);
        uint64_t fill_base = 0;
        if (req2buf && in_text(req2buf)) {
            size_t r_idx = (size_t)((req2buf - tx->va) / 4);
            size_t r_lim = r_idx + 60 < n_ins ? r_idx + 60 : n_ins;
            uint64_t bls[8] = {0}; int nb = 0;
            for (size_t j = r_idx; j < r_lim; j++) {
                uint64_t b = fast_bl_target(insns, j, tx->va);
                if (b && in_text(b) && nb < 8) bls[nb++] = b;
                if (insns[j] == 0xD65F03C0 && j > r_idx + 4) break;
            }
            if (nb >= 3) {
                fill_base = bls[0];
                info.autobuf_write = bls[nb - 1];
            }
        }
        if (buf2resp && in_text(buf2resp)) {
            size_t p_idx = (size_t)((buf2resp - tx->va) / 4);
            size_t p_lim = p_idx + 40 < n_ins ? p_idx + 40 : n_ins;
            uint64_t bls[6] = {0}; int nb = 0;
            for (size_t j = p_idx; j < p_lim; j++) {
                uint64_t b = fast_bl_target(insns, j, tx->va);
                if (b && in_text(b) && nb < 6) bls[nb++] = b;
                if (insns[j] == 0xD65F03C0 && j > p_idx + 4) break;
            }
            if (nb >= 2) {
                info.autobuf_ptr = bls[0];
                info.autobuf_len = bls[1];
            }
        }
        if (fill_base && in_text(fill_base)) {
            size_t f_idx = (size_t)((fill_base - tx->va) / 4);
            size_t f_lim = f_idx + 220 < n_ins ? f_idx + 220 : n_ins;
            for (size_t j = f_idx; j < f_lim; j++) {
                uint64_t b = fast_bl_target(insns, j, tx->va);
                if (b && in_text(b) && !info.get_account_ctx_raw) {
                    // 验证被调用函数是个 < 10 条指令的 getter (sub_3F5C4A4)
                    size_t g_idx = (size_t)((b - tx->va) / 4);
                    if (g_idx + 4 < n_ins && insns[g_idx + 2] == 0xD65F03C0)
                        info.get_account_ctx_raw = b;
                }
                if (info.get_account_ctx_raw && b && b != info.get_account_ctx_raw && in_text(b) && !info.get_device_id) {
                    // 特征：紧跟在 ctx->vt[2]() (BLR X8) 后面的 text BL (sub_3F630FC)
                    if (j >= 2 && (insns[j - 1] == 0xD63F0100 || insns[j - 2] == 0xD63F0100 ||
                                   insns[j - 3] == 0xD63F0100 || insns[j - 4] == 0xD63F0100)) {
                        info.get_device_id = b;
                    }
                }
            }
        }
    }

    info.ok = (info.async_send_req && info.send_cgi_core && info.cgi_task_init &&
               info.autobuf_write && info.autobuf_ptr && info.autobuf_len &&
               info.get_account_ctx_raw && info.get_device_id);
    if (!info.ok) {
        snprintf(info.err, sizeof info.err,
                 "incomplete cgi chain: core=0x%llx init=0x%llx w=0x%llx ctx=0x%llx dev=0x%llx",
                 (unsigned long long)info.send_cgi_core, (unsigned long long)info.cgi_task_init,
                 (unsigned long long)info.autobuf_write, (unsigned long long)info.get_account_ctx_raw,
                 (unsigned long long)info.get_device_id);
    }
    return info;
}

#ifndef WXAGENT_CLI
// ── Minimal Protobuf Wire Encoder & Response Parser ──
struct PbW {
    std::vector<uint8_t> b;
    void varint(uint64_t v) {
        do {
            uint8_t c = (uint8_t)(v & 0x7F);
            v >>= 7;
            if (v) c |= 0x80;
            b.push_back(c);
        } while (v);
    }
    void tag(uint32_t f, uint32_t wt) { varint(((uint64_t)f << 3) | wt); }
    void u32(uint32_t f, uint32_t v) { tag(f, 0); varint(v); }
    void i32(uint32_t f, int32_t v)  { tag(f, 0); varint((uint64_t)(int64_t)v); }
    void u64(uint32_t f, uint64_t v) { tag(f, 0); varint(v); }
    void bytes(uint32_t f, const void *p, size_t n) {
        tag(f, 2);
        varint(n);
        if (n) {
            const uint8_t *cp = (const uint8_t *)p;
            b.insert(b.end(), cp, cp + n);
        }
    }
    void str(uint32_t f, const std::string &s) { bytes(f, s.data(), s.size()); }
    void msg(uint32_t f, const PbW &sub) { bytes(f, sub.b.data(), sub.b.size()); }
};

static bool pb_read_varint(const uint8_t *p, size_t n, size_t *off, uint64_t *out) {
    uint64_t v = 0;
    int s = 0;
    while (*off < n && s < 64) {
        uint8_t c = p[(*off)++];
        v |= (uint64_t)(c & 0x7F) << s;
        if ((c & 0x80) == 0) { *out = v; return true; }
        s += 7;
    }
    return false;
}

static bool pb_skip_field(const uint8_t *p, size_t n, size_t *off, uint32_t wt) {
    uint64_t u = 0;
    switch (wt) {
        case 0: return pb_read_varint(p, n, off, &u);
        case 1: if (*off + 8 > n) return false; *off += 8; return true;
        case 2: if (!pb_read_varint(p, n, off, &u) || *off + u > n) return false; *off += (size_t)u; return true;
        case 5: if (*off + 4 > n) return false; *off += 4; return true;
        default: return false;
    }
}

static void pb_parse_base_resp(const uint8_t *buf, size_t len, int32_t *ret_out, std::string *errmsg_out) {
    *ret_out = -999;
    errmsg_out->clear();
    size_t off = 0;
    while (off < len) {
        uint64_t k = 0;
        if (!pb_read_varint(buf, len, &off, &k)) break;
        uint32_t f = (uint32_t)(k >> 3), wt = (uint32_t)(k & 7);
        if (f == 1 && wt == 2) {
            uint64_t slen = 0;
            if (!pb_read_varint(buf, len, &off, &slen) || off + slen > len) break;
            const uint8_t *sub = buf + off;
            size_t soff = 0;
            while (soff < slen) {
                uint64_t sk = 0;
                if (!pb_read_varint(sub, (size_t)slen, &soff, &sk)) break;
                uint32_t sf = (uint32_t)(sk >> 3), swt = (uint32_t)(sk & 7);
                if (sf == 1 && swt == 0) {
                    uint64_t rv = 0;
                    if (!pb_read_varint(sub, (size_t)slen, &soff, &rv)) break;
                    *ret_out = (int32_t)rv;
                } else if (sf == 2 && swt == 2) {
                    uint64_t mlen = 0;
                    if (!pb_read_varint(sub, (size_t)slen, &soff, &mlen) || soff + mlen > slen) break;
                    // SKBuiltinString_t: field 1 is string
                    const uint8_t *ms = sub + soff;
                    size_t moff = 0;
                    while (moff < mlen) {
                        uint64_t mk = 0;
                        if (!pb_read_varint(ms, (size_t)mlen, &moff, &mk)) break;
                        if ((mk >> 3) == 1 && (mk & 7) == 2) {
                            uint64_t strl = 0;
                            if (!pb_read_varint(ms, (size_t)mlen, &moff, &strl) || moff + strl > mlen) break;
                            errmsg_out->assign((const char *)(ms + moff), (size_t)strl);
                            moff += (size_t)strl;
                        } else if (!pb_skip_field(ms, (size_t)mlen, &moff, (uint32_t)(mk & 7))) break;
                    }
                    soff += (size_t)mlen;
                } else if (!pb_skip_field(sub, (size_t)slen, &soff, swt)) break;
            }
            return;
        }
        if (!pb_skip_field(buf, len, &off, wt)) break;
    }
}

static const char *json_find(const char *js, const char *key);
static bool jstr(const char *js, const char *key, char *out, int n);
static bool jint(const char *js, const char *key, int *out);
static void jesc(const char *s, char *out, int n);

static void pb_summarize_json(const uint8_t *buf, size_t len, std::string &out, int depth = 0) {
    if (depth > 3) { out += "{}"; return; }
    out += "{";
    size_t off = 0;
    int cnt = 0;
    while (off < len && cnt < 48) {
        uint64_t k = 0;
        if (!pb_read_varint(buf, len, &off, &k)) break;
        uint32_t f = (uint32_t)(k >> 3), wt = (uint32_t)(k & 7);
        if (cnt > 0) out += ",";
        cnt++;
        char fk[32]; snprintf(fk, sizeof fk, "\"f%u\":", f);
        out += fk;
        if (wt == 0) {
            uint64_t v = 0;
            if (!pb_read_varint(buf, len, &off, &v)) break;
            char nb[32]; snprintf(nb, sizeof nb, "%llu", (unsigned long long)v);
            out += nb;
        } else if (wt == 2) {
            uint64_t sl = 0;
            if (!pb_read_varint(buf, len, &off, &sl) || off + sl > len) break;
            const uint8_t *sp = buf + off;
            off += (size_t)sl;
            bool is_ascii_utf8 = (sl > 0 && sl <= 512);
            for (size_t i = 0; i < sl && is_ascii_utf8; i++) {
                uint8_t c = sp[i];
                if (c < 0x20 && c != '\n' && c != '\r' && c != '\t') is_ascii_utf8 = false;
            }
            if (is_ascii_utf8) {
                char *esc = (char *)malloc((size_t)sl * 6 + 16);
                std::string tmp((const char *)sp, (size_t)sl);
                jesc(tmp.c_str(), esc, (int)(sl * 6 + 16));
                out += "\""; out += esc; out += "\"";
                free(esc);
            } else {
                char lb[32]; snprintf(lb, sizeof lb, "\"<bytes:%llu>\"", (unsigned long long)sl);
                out += lb;
            }
        } else if (wt == 1) {
            if (off + 8 > len) break;
            uint64_t v = 0; memcpy(&v, buf + off, 8); off += 8;
            char nb[32]; snprintf(nb, sizeof nb, "%llu", (unsigned long long)v);
            out += nb;
        } else if (wt == 5) {
            if (off + 4 > len) break;
            uint32_t v = 0; memcpy(&v, buf + off, 4); off += 4;
            char nb[32]; snprintf(nb, sizeof nb, "%u", v);
            out += nb;
        } else break;
    }
    out += "}";
}

static std::string base64_encode(const uint8_t *data, size_t len) {
    static const char tbl[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    std::string out;
    out.reserve(((len + 2) / 3) * 4);
    for (size_t i = 0; i < len; i += 3) {
        uint32_t n = ((uint32_t)data[i]) << 16;
        if (i + 1 < len) n |= ((uint32_t)data[i + 1]) << 8;
        if (i + 2 < len) n |= (uint32_t)data[i + 2];
        out.push_back(tbl[(n >> 18) & 0x3F]);
        out.push_back(tbl[(n >> 12) & 0x3F]);
        out.push_back((i + 1 < len) ? tbl[(n >> 6) & 0x3F] : '=');
        out.push_back((i + 2 < len) ? tbl[n & 0x3F] : '=');
    }
    return out;
}

static std::vector<uint8_t> base64_decode(const char *s) {
    std::vector<uint8_t> out;
    uint32_t buf = 0; int bits = 0;
    for (; *s; s++) {
        int v = -1;
        char c = *s;
        if (c >= 'A' && c <= 'Z') v = c - 'A';
        else if (c >= 'a' && c <= 'z') v = c - 'a' + 26;
        else if (c >= '0' && c <= '9') v = c - '0' + 52;
        else if (c == '+') v = 62;
        else if (c == '/') v = 63;
        else continue;
        buf = (buf << 6) | (uint32_t)v;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            out.push_back((uint8_t)((buf >> bits) & 0xFF));
        }
    }
    return out;
}

struct RawCgiResult {
    bool ok;
    int32_t err_type;
    int32_t err_code;
    int32_t base_ret;
    uint32_t task_id;
    std::string base_err;
    std::vector<uint8_t> resp_bytes;
    char err[160];
};

struct RawCgiWaitState {
    dispatch_semaphore_t sem;
    std::vector<uint8_t> req_wire;
    std::vector<uint8_t> resp_wire;
    int32_t err_type = -1;
    int32_t err_code = -1;
    std::atomic<bool> finished{false};
};

// CgiTaskBase exact 128B prefix + shared_ptr<RawCgiWaitState>
struct alignas(8) RawPbCgiTask {
    void **vt;                // +0
    uint32_t task_id;         // +8
    uint32_t cmdid;           // +12
    uint32_t one_val;         // +16
    uint32_t _p20;            // +20
    std::string uri;          // +24..47
    uint32_t flags;           // +48
    uint32_t _p52;            // +52
    std::string tag;          // +56..79
    uint8_t cb_slot[32];      // +80..111 (std::function<void(CgiTask*, int, int)>)
    uint8_t b112;             // +112
    uint8_t _p113[3];
    uint32_t u116;            // +116
    uint32_t u120;            // +120
    uint32_t _p124;           // +124
    std::shared_ptr<RawCgiWaitState> state; // +128
};
static_assert(offsetof(RawPbCgiTask, uri) == 24, "CgiTask uri offset");
static_assert(offsetof(RawPbCgiTask, tag) == 56, "CgiTask tag offset");
static_assert(offsetof(RawPbCgiTask, cb_slot) == 80, "CgiTask cb_slot offset");
static_assert(offsetof(RawPbCgiTask, state) == 128, "CgiTask state offset");

struct RawPbCbFunc {
    void **vt;
    std::shared_ptr<RawCgiWaitState> state;
};

static CgiEngineInfo g_cgi_live = {};

static void raw_cb_nop(void *) {}
static void raw_cb_del_nop(void *p) { ::operator delete(p, sizeof(RawPbCbFunc)); }
static void *raw_cb_clone(void *p) {
    auto *src = (RawPbCbFunc *)p;
    auto *dst = (RawPbCbFunc *)::operator new(sizeof(RawPbCbFunc));
    new (dst) RawPbCbFunc{src->vt, src->state};
    return dst;
}
static void raw_cb_clone_to(void *p, void *dst_buf) {
    auto *src = (RawPbCbFunc *)p;
    new (dst_buf) RawPbCbFunc{src->vt, src->state};
}
static void raw_cb_destroy(void *p) { ((RawPbCbFunc *)p)->state.reset(); }
static void raw_cb_destroy_dealloc(void *p) {
    auto *self = (RawPbCbFunc *)p;
    self->~RawPbCbFunc();
    ::operator delete(self, sizeof(RawPbCbFunc));
}
static int64_t raw_cb_invoke(void *p, void *const *task_pp, const int32_t *et, const int32_t *ec) {
    (void)task_pp;
    auto *self = (RawPbCbFunc *)p;
    if (self && self->state) {
        self->state->err_type = et ? *et : -1;
        self->state->err_code = ec ? *ec : -1;
        bool expected = false;
        if (self->state->finished.compare_exchange_strong(expected, true)) {
            dispatch_semaphore_signal(self->state->sem);
        }
    }
    return 1;
}
static void *raw_cb_target(void *, const void *) { return nullptr; }
static void *g_raw_cb_vt[8] = {
    (void *)raw_cb_nop,
    (void *)raw_cb_del_nop,
    (void *)raw_cb_clone,
    (void *)raw_cb_clone_to,
    (void *)raw_cb_destroy,
    (void *)raw_cb_destroy_dealloc,
    (void *)raw_cb_invoke,
    (void *)raw_cb_target,
};

static void raw_task_dtor_cleanup(RawPbCgiTask *t) {
    void *cb_ptr = *(void **)(t->cb_slot + 24);
    if (cb_ptr == (void *)t->cb_slot) {
        void **cvt = *(void ***)cb_ptr;
        ((void (*)(void *))cvt[4])(cb_ptr);
    } else if (cb_ptr) {
        void **cvt = *(void ***)cb_ptr;
        ((void (*)(void *))cvt[5])(cb_ptr);
    }
    *(void **)(t->cb_slot + 24) = nullptr;
    t->state.reset();
    t->tag.~basic_string();
    t->uri.~basic_string();
}
static void *raw_task_dtor(void *p) { raw_task_dtor_cleanup((RawPbCgiTask *)p); return p; }
static void raw_task_del_dtor(void *p) {
    auto *t = (RawPbCgiTask *)p;
    raw_task_dtor_cleanup(t);
    ::operator delete(t, sizeof(RawPbCgiTask));
}
static uint64_t raw_task_req2buf(void *p, void *auto_buf, void *a3, uint8_t *out_flag, int32_t *out_a5) {
    (void)a3;
    auto *t = (RawPbCgiTask *)p;
    if (out_flag) *out_flag = 1;
    if (out_a5) *out_a5 = 1;
    if (t->state && g_cgi_live.autobuf_write) {
        using WriteFn = int64_t (*)(void *, const void *, int64_t);
        ((WriteFn)(uintptr_t)g_cgi_live.autobuf_write)(
            auto_buf, t->state->req_wire.data(), (int64_t)t->state->req_wire.size());
    }
    return 1;
}
static uint64_t raw_task_buf2resp(void *p, void *auto_buf) {
    auto *t = (RawPbCgiTask *)p;
    if (t->state && g_cgi_live.autobuf_ptr && g_cgi_live.autobuf_len) {
        using PtrFn = const uint8_t *(*)(void *, int32_t);
        using LenFn = uint32_t (*)(void *);
        const uint8_t *ptr = ((PtrFn)(uintptr_t)g_cgi_live.autobuf_ptr)(auto_buf, 0);
        uint32_t len = ((LenFn)(uintptr_t)g_cgi_live.autobuf_len)(auto_buf);
        if (ptr && len > 0 && len < (16u << 20)) {
            t->state->resp_wire.assign(ptr, ptr + len);
        }
    }
    return 1;
}
static void *raw_task_getreq(void *p) { return p; }
static void *raw_task_getresp(void *p) { return p; }
static void *g_raw_task_vt[6] = {
    (void *)raw_task_dtor,
    (void *)raw_task_del_dtor,
    (void *)raw_task_req2buf,
    (void *)raw_task_buf2resp,
    (void *)raw_task_getreq,
    (void *)raw_task_getresp,
};

struct CgiConfigRaw {
    uint64_t cmdid_hi;
    uint32_t zero0;
    uint32_t one1;
    uint64_t cmdid;
    std::string uri;
    uint8_t need_auth;
    uint8_t pad[7];
};

struct CgiOptsRaw {
    int32_t retry;
    int32_t timeout_ms;
    std::string extra;
    uint8_t b32;
    uint8_t p[3];
    uint64_t u36;
    uint32_t tail;
};

static thread_local std::vector<uint8_t> *tls_next_req_wire = nullptr;
static thread_local std::shared_ptr<RawCgiWaitState> *tls_next_state = nullptr;
static void *raw_serialize_bridge(void *user_req, CgiConfigRaw *cfg) {
    (void)user_req;
    auto *t = (RawPbCgiTask *)::operator new(sizeof(RawPbCgiTask));
    memset((void *)t, 0, sizeof(RawPbCgiTask));
    t->vt = g_raw_task_vt;
    t->flags = 16842752u;
    new (&t->uri) std::string();
    new (&t->tag) std::string();
    new (&t->state) std::shared_ptr<RawCgiWaitState>();
    if (tls_next_state) t->state = *tls_next_state;
    using InitFn = void (*)(void *, void *);
    ((InitFn)(uintptr_t)g_cgi_live.cgi_task_init)(t, cfg);
    return t;
}

static bool build_base_request(PbW &out, uint32_t scene = 0) {
    CgiEngineInfo &ci = g_cgi_live;
    if (!ci.ok || !ci.get_account_ctx_raw || !ci.get_device_id) return false;
    using GetCtxRawFn = void *(*)(void);
    using GetAccInfoFn = void *(*)(void *);
    using GetUinFn = uint64_t (*)(void *);
    using GetDevIdFn = void (*)(std::string *, void *); // ARM64 sret in X8

    void *ctx = ((GetCtxRawFn)(uintptr_t)ci.get_account_ctx_raw)();
    if (!ctx) return false;
    void **ctx_vt = *(void ***)ctx;
    void *acc_info = ((GetAccInfoFn)ctx_vt[2])(ctx);
    uint64_t uin = ((GetUinFn)ctx_vt[4])(ctx);
    if (!acc_info) return false;
    int32_t client_ver = *(int32_t *)((uint8_t *)acc_info + 0x60);
    std::string dev_id;
    // ARM64: X8 sret struct return requires matching prototype! Notice sub_3F630FC takes X8=sret, X0=info!
    // Use asm/C function returning non-trivial std::string by value so Clang passes &dev_id in X8 and info in X0:
    using GetDevIdByValFn = std::string (*)(void *);
    dev_id = ((GetDevIdByValFn)(uintptr_t)ci.get_device_id)(acc_info);
    const std::string &dev_type = *(const std::string *)((const uint8_t *)acc_info + 0x88);

    uint8_t sess_zero = 0;
    out.bytes(1, &sess_zero, 1);
    out.u64(2, uin);
    out.bytes(3, dev_id.data(), dev_id.size());
    out.i32(4, client_ver);
    out.bytes(5, dev_type.data(), dev_type.size());
    out.u32(6, scene);
    return true;
}

static uint64_t query_self_uin(std::string *dev_type_out = nullptr, int32_t *ver_out = nullptr) {
    CgiEngineInfo ce = resolve_cgi_engine();
    if (!ce.ok || !ce.get_account_ctx_raw) return 0;
    __block uint64_t uin = 0;
    on_main(^{
        using GetCtxRawFn = void *(*)(void);
        using GetAccInfoFn = void *(*)(void *);
        using GetUinFn = uint64_t (*)(void *);
        void *ctx = ((GetCtxRawFn)(uintptr_t)ce.get_account_ctx_raw)();
        if (!ctx) return;
        void **ctx_vt = *(void ***)ctx;
        uin = ((GetUinFn)ctx_vt[4])(ctx);
        void *acc_info = ((GetAccInfoFn)ctx_vt[2])(ctx);
        if (acc_info) {
            if (ver_out) *ver_out = *(int32_t *)((uint8_t *)acc_info + 0x60);
            if (dev_type_out) *dev_type_out = *(const std::string *)((const uint8_t *)acc_info + 0x88);
        }
    });
    return uin;
}

static std::string query_self_wxid() {
    CgiEngineInfo ce = resolve_cgi_engine();
    if (!ce.ok || !ce.get_account_ctx_raw) return "";
    __block std::string wxid;
    on_main(^{
        using GetCtxRawFn = void *(*)(void);
        using GetSelfWxidFn = const std::string *(*)(void *);
        void *ctx = ((GetCtxRawFn)(uintptr_t)ce.get_account_ctx_raw)();
        if (!ctx) return;
        void **ctx_vt = *(void ***)ctx;
        if (!ctx_vt || !ctx_vt[5]) return;
        const std::string *sp = ((GetSelfWxidFn)ctx_vt[5])(ctx);
        if (sp && (uintptr_t)sp > 0x10000) wxid = *sp;
    });
    return wxid;
}

// 发送通用 Protobuf CGI（自动前置 field 1 BaseRequest 当 with_basereq=true）
static RawCgiResult wx_send_raw_cgi(const char *uri, uint64_t cmdid,
                                    const std::vector<uint8_t> &body_no_basereq,
                                    bool with_basereq = true, uint32_t scene = 0,
                                    int timeout_ms = 25000) {
    RawCgiResult res = {};
    CgiEngineInfo ce = resolve_cgi_engine();
    g_cgi_live = ce;
    if (!ce.ok) {
        snprintf(res.err, sizeof res.err, "%s", ce.err[0] ? ce.err : "cgi engine unresolved");
        return res;
    }
    auto st = std::make_shared<RawCgiWaitState>();
    st->sem = dispatch_semaphore_create(0);

    __block RawCgiResult submit = {};
    __block uint32_t tid = 0;
    on_main(^{
        using GetCtxRawFn = void *(*)(void);
        using GetCgiCliFn = void *(*)(void *);
        void *ctx = ((GetCtxRawFn)(uintptr_t)ce.get_account_ctx_raw)();
        if (!ctx) { snprintf(submit.err, sizeof submit.err, "AccountContext is null (not logged in?)"); return; }
        void **ctx_vt = *(void ***)ctx;
        void *cgi_cli = ((GetCgiCliFn)ctx_vt[3])(ctx);
        if (!cgi_cli) { snprintf(submit.err, sizeof submit.err, "CgiClient is null"); return; }

        PbW full;
        if (with_basereq) {
            PbW base;
            if (!build_base_request(base, scene)) {
                snprintf(submit.err, sizeof submit.err, "build_base_request failed");
                return;
            }
            full.msg(1, base);
        }
        full.b.insert(full.b.end(), body_no_basereq.begin(), body_no_basereq.end());
        st->req_wire = std::move(full.b);

        CgiConfigRaw cfg = {};
        cfg.cmdid_hi = cmdid;
        cfg.zero0 = 0;
        cfg.one1 = 1;
        cfg.cmdid = cmdid;
        cfg.uri = uri;
        cfg.need_auth = 1;

        std::string empty_tag;
        CgiOptsRaw opts = {};
        opts.retry = 0;
        opts.timeout_ms = timeout_ms;

        auto *cb_obj = (RawPbCbFunc *)::operator new(sizeof(RawPbCbFunc));
        new (cb_obj) RawPbCbFunc{g_raw_cb_vt, st};
        uint64_t cb_std_fn[4] = {0, 0, 0, (uint64_t)(uintptr_t)cb_obj};

        std::shared_ptr<RawCgiWaitState> st_copy = st;
        tls_next_state = &st_copy;
        using SendCgiCoreFn = uint32_t (*)(void *, void *, void *, void *, void *, void *, void *);
        tid = ((SendCgiCoreFn)(uintptr_t)ce.send_cgi_core)(
            cgi_cli, NULL, &cfg, &empty_tag, &opts, cb_std_fn, (void *)raw_serialize_bridge);
        tls_next_state = nullptr;
        submit.ok = (tid != 0);
        if (!submit.ok) snprintf(submit.err, sizeof submit.err, "SendCgiCore returned 0");
    });

    if (!submit.ok) {
        snprintf(res.err, sizeof res.err, "%s", submit.err[0] ? submit.err : "main queue timeout");
        return res;
    }
    long w = dispatch_semaphore_wait(st->sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)timeout_ms * 1000000LL));
    if (w != 0) {
        snprintf(res.err, sizeof res.err, "cgi timeout after %dms (task_id=%u)", timeout_ms, tid);
        res.task_id = tid;
        return res;
    }
    res.task_id = tid;
    res.err_type = st->err_type;
    res.err_code = st->err_code;
    res.resp_bytes = std::move(st->resp_wire);
    if (res.err_type == 0 && res.err_code == 0 && !res.resp_bytes.empty()) {
        pb_parse_base_resp(res.resp_bytes.data(), res.resp_bytes.size(), &res.base_ret, &res.base_err);
    } else if (res.err_type == 0 && res.err_code == 0) {
        res.base_ret = 0;
    } else {
        res.base_ret = res.err_code;
    }
    res.ok = (res.err_type == 0 && res.err_code == 0 && res.base_ret == 0);
    if (!res.ok) {
        snprintf(res.err, sizeof res.err, "cgi errType=%d errCode=%d ret=%d %s",
                 res.err_type, res.err_code, res.base_ret, res.base_err.c_str());
    }
    return res;
}
#endif

// ═══════════════════════════ 免 SQLite 实时消息拦截 (NewSync Hook) ═══════════════════════════
struct NewsyncHookInfo {
    uint64_t newsync_wrap;
    uint64_t task_ctor;
    uint64_t task_vt;
    uint64_t buf2resp;
    uint64_t cmdid;
    bool ok;
    char err[128];
};

static NewsyncHookInfo resolve_newsync_hook(void) {
    static NewsyncHookInfo cached = {};
    static bool done = false;
    if (done) return cached;
    done = true;

    NewsyncHookInfo &info = cached;
    CgiEngineInfo ce = resolve_cgi_engine();
    if (!ce.ok) {
        snprintf(info.err, sizeof info.err, "cgi engine unresolved");
        return info;
    }
    Seg *tx = NULL;
    for (int i = 0; i < g_nseg; i++) if (g_seg[i].is_text) { tx = &g_seg[i]; break; }
    if (!tx) { snprintf(info.err, sizeof info.err, "missing __text"); return info; }
    const uint32_t *insns = (const uint32_t *)(g_live ? (const void *)(uintptr_t)tx->va : (const void *)(g_file + tx->off));
    size_t n_ins = (size_t)((g_live ? tx->size : clamp_size(tx->off, tx->size)) / 4);

    uint64_t ns_str = find_cstring_va("/cgi-bin/micromsg-bin/newsync");
    if (!ns_str) { snprintf(info.err, sizeof info.err, "newsync string not found"); return info; }
    info.cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/newsync", 138);

    uint64_t ser_fn = 0;
    for (size_t k = 0; k < n_ins; k++) {
        if (fast_adrp_add(insns, k, n_ins, tx->va) != ns_str) continue;
        uint64_t fn = find_func_start(tx->va + (uint64_t)k * 4, insns, tx->va);
        if (!fn) continue;
        size_t f_idx = (size_t)((fn - tx->va) / 4);
        size_t lim = f_idx + 120 < n_ins ? f_idx + 120 : n_ins;
        for (size_t j = f_idx; j < lim; j++) {
            if (insns[j] == 0xD65F03C0 && j > f_idx + 8) break;
            uint64_t tgt = fast_bl_target(insns, j, tx->va);
            if (tgt == ce.async_send_req) {
                for (size_t p = (j > 16 ? j - 16 : f_idx); p < j; p++) {
                    int rd_reg = -1;
                    uint64_t addr = fast_adr_or_adrp_add(insns, p, n_ins, tx->va, &rd_reg);
                    if (addr && in_text(addr) && rd_reg == 5) {
                        info.newsync_wrap = fn;
                        ser_fn = addr;
                        break;
                    }
                }
                if (ser_fn) break;
            }
        }
        if (ser_fn) break;
    }

    if (ser_fn) {
        size_t s_idx = (size_t)((ser_fn - tx->va) / 4);
        size_t s_lim = s_idx + 40 < n_ins ? s_idx + 40 : n_ins;
        for (size_t j = s_idx; j < s_lim; j++) {
            uint64_t b = fast_bl_target(insns, j, tx->va);
            if (b && in_text(b)) { info.task_ctor = b; break; }
        }
    }
    if (info.task_ctor) {
        size_t t_idx = (size_t)((info.task_ctor - tx->va) / 4);
        size_t t_lim = t_idx + 60 < n_ins ? t_idx + 60 : n_ins;
        for (size_t j = t_idx; j < t_lim; j++) {
            uint64_t ad = fast_adr_or_adrp_add(insns, j, n_ins, tx->va, NULL);
            if (ad && in_rodata(ad)) {
                uint64_t v2 = rd64(ad + 16), v3 = rd64(ad + 24);
                if (v2 && v3 && in_text(v2) && in_text(v3)) {
                    info.task_vt = ad;
                    info.buf2resp = v3;
                    break;
                }
            }
            if (insns[j] == 0xD65F03C0 && j > t_idx + 4) break;
        }
    }
    info.ok = (info.cmdid != 0 && info.task_vt != 0 && info.buf2resp != 0);
    if (!info.ok) {
        snprintf(info.err, sizeof info.err, "newsync hook resolve failed (wrap=0x%llx ctor=0x%llx vt=0x%llx)",
                 (unsigned long long)info.newsync_wrap, (unsigned long long)info.task_ctor,
                 (unsigned long long)info.task_vt);
    }
    return info;
}

struct MediaInfo {
    uint64_t dat_get_xor_key;
    uint64_t dat_get_aes_key;
    uint64_t has_cache_fn;
    uint64_t v2_hdr_fn;
    bool ok;
    char err[128];
};

static MediaInfo resolve_media_info(void) {
    static MediaInfo cached = {};
    static bool done = false;
    if (done) return cached;
    done = true;

    MediaInfo &info = cached;
    Seg *tx = NULL;
    for (int i = 0; i < g_nseg; i++) if (g_seg[i].is_text) { tx = &g_seg[i]; break; }
    if (!tx) { snprintf(info.err, sizeof info.err, "missing __text"); return info; }
    const uint32_t *insns = (const uint32_t *)(g_live ? (const void *)(uintptr_t)tx->va : (const void *)(g_file + tx->off));
    size_t n_ins = (size_t)((g_live ? tx->size : clamp_size(tx->off, tx->size)) / 4);

    // 1) Find fallback AES key cstring "cfcd208495d565ef66e7dff9f98764da" -> dat_get_aes_key
    uint64_t fb_str = find_cstring_va("cfcd208495d565ef66e7dff9f98764da");
    if (!fb_str) { snprintf(info.err, sizeof info.err, "fallback aes key string not found"); return info; }
    for (size_t k = 0; k < n_ins; k++) {
        if (fast_adrp_add(insns, k, n_ins, tx->va) != fb_str) continue;
        uint64_t fn = find_func_start(tx->va + (uint64_t)k * 4, insns, tx->va);
        if (fn && in_text(fn)) {
            info.dat_get_aes_key = fn;
            break;
        }
    }
    if (!info.dat_get_aes_key) { snprintf(info.err, sizeof info.err, "dat_get_aes_key not found"); return info; }

    size_t a_idx = (size_t)((info.dat_get_aes_key - tx->va) / 4);
    size_t a_lim = a_idx + 40 < n_ins ? a_idx + 40 : n_ins;
    for (size_t j = a_idx; j < a_lim; j++) {
        uint64_t b = fast_bl_target(insns, j, tx->va);
        if (b && in_text(b)) { info.has_cache_fn = b; break; }
    }

    // 2) Scan backward within 400 insns before dat_get_aes_key for dat_get_xor_key
    //    (preceded by V2 header builder containing MOVK W?, #0x3256, LSL #16)
    size_t scan_lo = a_idx > 400 ? a_idx - 400 : 0;
    for (size_t j = scan_lo; j < a_idx; j++) {
        if ((insns[j] & 0xFFFFFFE0u) == 0x72A64AC0u) {
            info.v2_hdr_fn = find_func_start(tx->va + (uint64_t)j * 4, insns, tx->va);
        }
    }
    size_t xor_search_start = info.v2_hdr_fn ? (size_t)((info.v2_hdr_fn - tx->va) / 4) : scan_lo;
    for (size_t j = a_idx - 1; j > xor_search_start; j--) {
        uint64_t b = fast_bl_target(insns, j, tx->va);
        if (info.has_cache_fn && b == info.has_cache_fn) {
            uint64_t fn = find_func_start(tx->va + (uint64_t)j * 4, insns, tx->va);
            if (fn && fn < info.dat_get_aes_key && (!info.v2_hdr_fn || fn > info.v2_hdr_fn)) {
                info.dat_get_xor_key = fn;
                break;
            }
        }
    }
    info.ok = (info.dat_get_aes_key != 0 && info.dat_get_xor_key != 0);
    if (!info.ok && info.dat_get_aes_key) snprintf(info.err, sizeof info.err, "dat_get_xor_key not found");
    return info;
}

#ifndef WXAGENT_CLI
struct SyncMsgRow {
    uint64_t seq;
    int32_t msg_id;
    int64_t new_msg_id;
    uint32_t msg_seq;
    int32_t msg_type;
    uint32_t create_time;
    char from_user[192];
    char to_user[192];
    char sender[192];
    std::string text;
    std::string raw_content;
    std::string push_content;
    std::string msg_source;
};

#define SYNC_RING_CAP 512
#define SYNC_DEDUP_CAP 1024
static SyncMsgRow g_sync_ring[SYNC_RING_CAP];
static uint64_t g_sync_seq = 0;
static int64_t g_sync_dedup_nmid[SYNC_DEDUP_CAP];
static int32_t g_sync_dedup_mid[SYNC_DEDUP_CAP];
static uint32_t g_sync_dedup_pos = 0;
static pthread_mutex_t g_sync_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_sync_cv = PTHREAD_COND_INITIALIZER;

static void *g_sync_cgi_cli = nullptr;
static void **g_sync_orig_cli_vt = nullptr;
static void *g_sync_shadow_cli_vt[128] = {0};
using CgiStartTaskFn = uint64_t (*)(void *, void *);
static CgiStartTaskFn g_orig_cgi_start_task = nullptr;
static std::atomic<bool> g_sync_hook_enabled{false};
static std::atomic<bool> g_sync_hook_installed{false};
static uint64_t g_sync_resp_packets = 0;
static uint64_t g_cgi_submits = 0;
static uint32_t g_last_cmdids[8] = {0};
static uint32_t g_last_ns_len = 0;
static uint32_t g_last_ns_cmdids[8] = {0};
static int g_last_ns_ncmds = 0;

struct TaskVtShadowSlot {
    void **orig_vt;
    void *shadow_vt[16];
    uint64_t (*orig_buf2resp)(void *, void *);
};
#define MAX_SYNC_VT_SLOTS 8
static TaskVtShadowSlot g_sync_vt_slots[MAX_SYNC_VT_SLOTS] = {};
static int g_sync_vt_nslots = 0;
static pthread_mutex_t g_sync_vt_mu = PTHREAD_MUTEX_INITIALIZER;

static void pb_read_skstr(const uint8_t *buf, size_t len, char *out, size_t outsz) {
    out[0] = 0;
    size_t off = 0;
    while (off < len) {
        uint64_t k = 0;
        if (!pb_read_varint(buf, len, &off, &k)) break;
        uint32_t f = (uint32_t)(k >> 3), wt = (uint32_t)(k & 7);
        if (f == 1 && wt == 2) {
            uint64_t sl = 0;
            if (!pb_read_varint(buf, len, &off, &sl) || off + sl > len) break;
            size_t cp = (size_t)sl < outsz - 1 ? (size_t)sl : outsz - 1;
            memcpy(out, buf + off, cp);
            out[cp] = 0;
            return;
        }
        if (!pb_skip_field(buf, len, &off, wt)) break;
    }
}

static void pb_read_skstr_std(const uint8_t *buf, size_t len, std::string &out) {
    out.clear();
    size_t off = 0;
    while (off < len) {
        uint64_t k = 0;
        if (!pb_read_varint(buf, len, &off, &k)) break;
        uint32_t f = (uint32_t)(k >> 3), wt = (uint32_t)(k & 7);
        if (f == 1 && wt == 2) {
            uint64_t sl = 0;
            if (!pb_read_varint(buf, len, &off, &sl) || off + sl > len) break;
            out.assign((const char *)(buf + off), (size_t)sl);
            return;
        }
        if (!pb_skip_field(buf, len, &off, wt)) break;
    }
}

static bool sync_is_dup_locked(int64_t new_msg_id, int32_t msg_id) {
    if (!new_msg_id && !msg_id) return false;
    for (int i = 0; i < SYNC_DEDUP_CAP; i++) {
        if (new_msg_id && g_sync_dedup_nmid[i] == new_msg_id) return true;
        if (!new_msg_id && msg_id && g_sync_dedup_mid[i] == msg_id) return true;
    }
    uint32_t idx = g_sync_dedup_pos++ % SYNC_DEDUP_CAP;
    g_sync_dedup_nmid[idx] = new_msg_id;
    g_sync_dedup_mid[idx] = msg_id;
    return false;
}

static void sync_parse_addmsg(const uint8_t *buf, size_t len) {
    SyncMsgRow row = {};
    size_t off = 0;
    while (off < len) {
        uint64_t k = 0;
        if (!pb_read_varint(buf, len, &off, &k)) break;
        uint32_t f = (uint32_t)(k >> 3), wt = (uint32_t)(k & 7);
        if (wt == 0) {
            uint64_t v = 0;
            if (!pb_read_varint(buf, len, &off, &v)) break;
            if (f == 1) row.msg_id = (int32_t)v;
            else if (f == 4) row.msg_type = (int32_t)v;
            else if (f == 9) row.create_time = (uint32_t)v;
            else if (f == 12) row.new_msg_id = (int64_t)v;
            else if (f == 13) row.msg_seq = (uint32_t)v;
        } else if (wt == 2) {
            uint64_t sl = 0;
            if (!pb_read_varint(buf, len, &off, &sl) || off + sl > len) break;
            const uint8_t *p = buf + off;
            off += (size_t)sl;
            if (f == 2) pb_read_skstr(p, (size_t)sl, row.from_user, sizeof row.from_user);
            else if (f == 3) pb_read_skstr(p, (size_t)sl, row.to_user, sizeof row.to_user);
            else if (f == 5) pb_read_skstr_std(p, (size_t)sl, row.raw_content);
            else if (f == 10) row.msg_source.assign((const char *)p, (size_t)sl);
            else if (f == 11) row.push_content.assign((const char *)p, (size_t)sl);
        } else if (!pb_skip_field(buf, len, &off, wt)) break;
    }
    if (!row.from_user[0] && !row.to_user[0]) return;
    row.text = row.raw_content;
    snprintf(row.sender, sizeof row.sender, "%s", row.from_user);
    if (strstr(row.from_user, "@chatroom")) {
        size_t colon = row.raw_content.find(":\n");
        if (colon != std::string::npos && colon > 0 && colon < sizeof(row.sender) - 1) {
            memcpy(row.sender, row.raw_content.data(), colon);
            row.sender[colon] = 0;
            row.text = row.raw_content.substr(colon + 2);
        }
    }
    pthread_mutex_lock(&g_sync_mu);
    if (!sync_is_dup_locked(row.new_msg_id, row.msg_id)) {
        row.seq = ++g_sync_seq;
        g_sync_ring[(row.seq - 1) % SYNC_RING_CAP] = std::move(row);
        pthread_cond_broadcast(&g_sync_cv);
    }
    pthread_mutex_unlock(&g_sync_mu);
}

static void sync_parse_cmd_item(const uint8_t *buf, size_t len) {
    uint32_t cmd_id = 0;
    const uint8_t *cmd_buf = nullptr;
    size_t cmd_buf_len = 0;
    size_t off = 0;
    while (off < len) {
        uint64_t k = 0;
        if (!pb_read_varint(buf, len, &off, &k)) break;
        uint32_t f = (uint32_t)(k >> 3), wt = (uint32_t)(k & 7);
        if (f == 1 && wt == 0) {
            uint64_t v = 0;
            if (!pb_read_varint(buf, len, &off, &v)) break;
            cmd_id = (uint32_t)v;
        } else if (f == 2 && wt == 2) {
            uint64_t sl = 0;
            if (!pb_read_varint(buf, len, &off, &sl) || off + sl > len) break;
            const uint8_t *sub = buf + off;
            off += (size_t)sl;
            // SKBuiltinBuffer_t: field 2 is Buffer
            size_t soff = 0;
            while (soff < sl) {
                uint64_t sk = 0;
                if (!pb_read_varint(sub, (size_t)sl, &soff, &sk)) break;
                if ((sk >> 3) == 2 && (sk & 7) == 2) {
                    uint64_t bl = 0;
                    if (!pb_read_varint(sub, (size_t)sl, &soff, &bl) || soff + bl > sl) break;
                    cmd_buf = sub + soff;
                    cmd_buf_len = (size_t)bl;
                    soff += (size_t)bl;
                } else if (!pb_skip_field(sub, (size_t)sl, &soff, (uint32_t)(sk & 7))) break;
            }
        } else if (!pb_skip_field(buf, len, &off, wt)) break;
    }
    if (cmd_id == 5 && cmd_buf && cmd_buf_len > 0) {
        sync_parse_addmsg(cmd_buf, cmd_buf_len);
    }
    if (g_last_ns_ncmds < 8) g_last_ns_cmdids[g_last_ns_ncmds++] = cmd_id;
}

static void sync_parse_newsync_resp(const uint8_t *buf, size_t len) {
    if (!buf || !len || len > (16u << 20)) return;
    g_last_ns_len = (uint32_t)len;
    g_last_ns_ncmds = 0;
    int32_t ret = -1;
    size_t off = 0;
    while (off < len) {
        uint64_t k = 0;
        if (!pb_read_varint(buf, len, &off, &k)) break;
        uint32_t f = (uint32_t)(k >> 3), wt = (uint32_t)(k & 7);
        if (f == 1 && wt == 0) {
            uint64_t v = 0;
            if (!pb_read_varint(buf, len, &off, &v)) break;
            ret = (int32_t)v;
        } else if (f == 2 && wt == 2) {
            uint64_t cl_len = 0;
            if (!pb_read_varint(buf, len, &off, &cl_len) || off + cl_len > len) break;
            if (ret == 0 || ret == -1) {
                const uint8_t *cl = buf + off;
                size_t coff = 0;
                while (coff < cl_len) {
                    uint64_t ck = 0;
                    if (!pb_read_varint(cl, (size_t)cl_len, &coff, &ck)) break;
                    if ((ck >> 3) == 2 && (ck & 7) == 2) {
                        uint64_t ilen = 0;
                        if (!pb_read_varint(cl, (size_t)cl_len, &coff, &ilen) || coff + ilen > cl_len) break;
                        sync_parse_cmd_item(cl + coff, (size_t)ilen);
                        coff += (size_t)ilen;
                    } else if (!pb_skip_field(cl, (size_t)cl_len, &coff, (uint32_t)(ck & 7))) break;
                }
            }
            off += (size_t)cl_len;
        } else if (!pb_skip_field(buf, len, &off, wt)) break;
    }
}

static uint64_t hooked_newsync_buf2resp_slot(int slot, void *task, void *auto_buf) {
    if (g_sync_hook_enabled.load() && auto_buf && g_cgi_live.autobuf_ptr && g_cgi_live.autobuf_len) {
        using PtrFn = const uint8_t *(*)(void *, int32_t);
        using LenFn = uint32_t (*)(void *);
        const uint8_t *ptr = ((PtrFn)(uintptr_t)g_cgi_live.autobuf_ptr)(auto_buf, 0);
        uint32_t len = ((LenFn)(uintptr_t)g_cgi_live.autobuf_len)(auto_buf);
        if (ptr && len > 0 && len < (16u << 20)) {
            g_sync_resp_packets++;
            sync_parse_newsync_resp(ptr, len);
        }
    }
    auto fn = g_sync_vt_slots[slot].orig_buf2resp;
    return fn ? fn(task, auto_buf) : 1;
}

#define DEF_NS_SLOT(N) \
    static uint64_t hooked_ns_b2r_##N(void *t, void *ab) { return hooked_newsync_buf2resp_slot(N, t, ab); }
DEF_NS_SLOT(0) DEF_NS_SLOT(1) DEF_NS_SLOT(2) DEF_NS_SLOT(3)
DEF_NS_SLOT(4) DEF_NS_SLOT(5) DEF_NS_SLOT(6) DEF_NS_SLOT(7)
static uint64_t (*g_ns_b2r_thunks[MAX_SYNC_VT_SLOTS])(void *, void *) = {
    hooked_ns_b2r_0, hooked_ns_b2r_1, hooked_ns_b2r_2, hooked_ns_b2r_3,
    hooked_ns_b2r_4, hooked_ns_b2r_5, hooked_ns_b2r_6, hooked_ns_b2r_7,
};

static uint64_t hooked_cgi_start_task(void *cgi_cli, void *task) {
    if (task) {
        uint32_t cmdid = *(uint32_t *)((uint8_t *)task + 12);
        g_last_cmdids[g_cgi_submits % 8] = cmdid;
        g_cgi_submits++;
        if (g_sync_hook_enabled.load()) {
            NewsyncHookInfo ni = resolve_newsync_hook();
            uint64_t vt_addr = *(uint64_t *)task;
            if (ni.cmdid && cmdid == (uint32_t)ni.cmdid && vt_addr && in_rodata(vt_addr)) {
            void **orig_vt = (void **)vt_addr;
            void **shadow_vt = nullptr;
            pthread_mutex_lock(&g_sync_vt_mu);
            for (int i = 0; i < g_sync_vt_nslots; i++) {
                if (g_sync_vt_slots[i].orig_vt == orig_vt) {
                    shadow_vt = g_sync_vt_slots[i].shadow_vt;
                    break;
                }
            }
            if (!shadow_vt && g_sync_vt_nslots < MAX_SYNC_VT_SLOTS) {
                int idx = g_sync_vt_nslots++;
                TaskVtShadowSlot &sl = g_sync_vt_slots[idx];
                sl.orig_vt = orig_vt;
                for (int k = 0; k < 16; k++) sl.shadow_vt[k] = orig_vt[k];
                sl.orig_buf2resp = (uint64_t (*)(void *, void *))orig_vt[3];
                sl.shadow_vt[3] = (void *)g_ns_b2r_thunks[idx];
                shadow_vt = sl.shadow_vt;
            }
            pthread_mutex_unlock(&g_sync_vt_mu);
            if (shadow_vt) *(void ***)task = shadow_vt;
            }
        }
    }
    return g_orig_cgi_start_task ? g_orig_cgi_start_task(cgi_cli, task) : 0;
}

static bool ju64(const char *js, const char *key, uint64_t *out);

static bool install_sync_hook(char *err, size_t errn) {
    CgiEngineInfo ce = resolve_cgi_engine();
    g_cgi_live = ce;
    NewsyncHookInfo ni = resolve_newsync_hook();
    if (!ce.ok || !ni.ok) {
        snprintf(err, errn, "%s", !ce.ok ? ce.err : ni.err);
        return false;
    }
    struct ErrBox { char s[128]; };
    __block bool ok = false;
    __block ErrBox berr = {};
    bool ran = on_main(^{
        using GetCtxRawFn = void *(*)(void);
        using GetCgiCliFn = void *(*)(void *);
        void *ctx = ((GetCtxRawFn)(uintptr_t)ce.get_account_ctx_raw)();
        if (!ctx) { snprintf(berr.s, sizeof berr.s, "AccountContext is null (not logged in?)"); return; }
        void **ctx_vt = *(void ***)ctx;
        void *cgi_cli = ((GetCgiCliFn)ctx_vt[3])(ctx);
        if (!cgi_cli) { snprintf(berr.s, sizeof berr.s, "CgiClient is null"); return; }
        void **cur_vt = *(void ***)cgi_cli;
        if (cur_vt == g_sync_shadow_cli_vt) {
            g_sync_hook_enabled.store(true);
            g_sync_hook_installed.store(true);
            ok = true;
            return;
        }
        if (!in_rodata((uint64_t)cur_vt)) {
            // 热接管场景：前一个 wxagent.dylib 已经挂过影子虚表，靠未改动的 [0]/[1]/[2]/[6] 从只读段反查原虚表
            void **recovered = nullptr;
            for (int si = 0; si < g_nsnap && !recovered; si++) {
                Seg *sg = g_snap[si].seg;
                if (strcmp(sg->name, "__DATA_CONST") && strcmp(sg->name, "__const")) continue;
                uint64_t *w = (uint64_t *)sg->va;
                size_t nw = (size_t)(sg->size / 8);
                for (size_t i = 0; i + 16 <= nw; i++) {
                    if (w[i] == (uint64_t)cur_vt[0] && w[i + 1] == (uint64_t)cur_vt[1] &&
                        w[i + 2] == (uint64_t)cur_vt[2] && w[i + 6] == (uint64_t)cur_vt[6]) {
                        recovered = (void **)(w + i);
                        break;
                    }
                }
            }
            if (!recovered) {
                snprintf(berr.s, sizeof berr.s, "CgiClient vtable not in rodata");
                return;
            }
            cur_vt = recovered;
        }
        g_sync_cgi_cli = cgi_cli;
        g_sync_orig_cli_vt = cur_vt;
        int n_slots = 0;
        while (n_slots < 128 && in_text((uint64_t)cur_vt[n_slots])) n_slots++;
        if (n_slots < 8) n_slots = 64;
        for (int i = 0; i < n_slots; i++) g_sync_shadow_cli_vt[i] = cur_vt[i];
        g_orig_cgi_start_task = (CgiStartTaskFn)cur_vt[5];
        g_sync_shadow_cli_vt[5] = (void *)hooked_cgi_start_task;
        *(void ***)cgi_cli = g_sync_shadow_cli_vt;
        g_sync_hook_enabled.store(true);
        g_sync_hook_installed.store(true);
        ok = true;
    });
    if (!ran) { snprintf(err, errn, "main queue timeout"); return false; }
    if (!ok) snprintf(err, errn, "%s", berr.s);
    return ok;
}

static int op_sync_hook(const char *js, char *data, int n, int *code) {
    int enable = 1;
    jint(js, "enable", &enable);
    const char *ep = json_find(js, "enable");
    if (ep && !strncmp(ep, "false", 5)) enable = 0;
    NewsyncHookInfo ni = resolve_newsync_hook();
    char err[128] = {0};
    bool ok = true;
    if (enable) {
        ok = install_sync_hook(err, sizeof err);
        *code = ok ? 0 : 3;
    } else {
        g_sync_hook_enabled.store(false);
        *code = 0;
    }
    pthread_mutex_lock(&g_sync_mu);
    uint64_t seq = g_sync_seq;
    pthread_mutex_unlock(&g_sync_mu);
    char esc_e[256] = {0};
    jesc(err, esc_e, sizeof esc_e);
    return snprintf(data, n,
        "{\"ok\":%s,\"hooked\":%s,\"enabled\":%s,\"cmdid\":%llu,"
        "\"task_vt\":\"0x%llx\",\"buf2resp\":\"0x%llx\",\"cgi_cli\":\"0x%llx\","
        "\"cgi_submits\":%llu,\"last_cmdids\":[%u,%u,%u,%u,%u,%u,%u,%u],"
        "\"last_ns_len\":%u,\"last_ns_ncmds\":%d,\"last_ns_cmdids\":[%u,%u,%u,%u,%u,%u,%u,%u],"
        "\"packets\":%llu,\"seq\":%llu,\"error\":\"%s\"}",
        ok ? "true" : "false",
        g_sync_hook_installed.load() ? "true" : "false",
        g_sync_hook_enabled.load() ? "true" : "false",
        (unsigned long long)ni.cmdid, (unsigned long long)ni.task_vt,
        (unsigned long long)ni.buf2resp, (unsigned long long)(uintptr_t)g_sync_cgi_cli,
        (unsigned long long)g_cgi_submits,
        g_last_cmdids[0], g_last_cmdids[1], g_last_cmdids[2], g_last_cmdids[3],
        g_last_cmdids[4], g_last_cmdids[5], g_last_cmdids[6], g_last_cmdids[7],
        g_last_ns_len, g_last_ns_ncmds,
        g_last_ns_cmdids[0], g_last_ns_cmdids[1], g_last_ns_cmdids[2], g_last_ns_cmdids[3],
        g_last_ns_cmdids[4], g_last_ns_cmdids[5], g_last_ns_cmdids[6], g_last_ns_cmdids[7],
        (unsigned long long)g_sync_resp_packets, (unsigned long long)seq, esc_e);
}

static int op_sync_poll(const char *js, char *data, int n, int *code) {
    uint64_t since = 0;
    ju64(js, "since", &since);
    int timeout_ms = 20000; jint(js, "timeout_ms", &timeout_ms);
    int limit = 50; jint(js, "limit", &limit);
    if (timeout_ms < 0) timeout_ms = 0;
    if (timeout_ms > 30000) timeout_ms = 30000;
    if (limit < 1) limit = 1;
    if (limit > 100) limit = 100;

    if (!g_sync_hook_installed.load()) {
        char err[128] = {0};
        if (!install_sync_hook(err, sizeof err)) {
            *code = 3;
            char esc_e[256] = {0};
            jesc(err, esc_e, sizeof esc_e);
            return snprintf(data, n, "{\"hooked\":false,\"error\":\"%s\"}", esc_e);
        }
    }

    struct timespec deadline;
    clock_gettime(CLOCK_REALTIME, &deadline);
    deadline.tv_sec += timeout_ms / 1000;
    deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec += 1;
        deadline.tv_nsec -= 1000000000L;
    }

    std::vector<SyncMsgRow> batch;
    uint64_t cur_seq = 0;
    pthread_mutex_lock(&g_sync_mu);
    while (g_sync_seq <= since && timeout_ms > 0) {
        int rc = pthread_cond_timedwait(&g_sync_cv, &g_sync_mu, &deadline);
        if (rc == ETIMEDOUT) break;
    }
    cur_seq = g_sync_seq;
    if (cur_seq > since) {
        uint64_t start = since + 1;
        if (cur_seq > SYNC_RING_CAP && start <= cur_seq - SYNC_RING_CAP) {
            start = cur_seq - SYNC_RING_CAP + 1;
        }
        for (uint64_t s = start; s <= cur_seq && (int)batch.size() < limit; s++) {
            batch.push_back(g_sync_ring[(s - 1) % SYNC_RING_CAP]);
        }
    }
    pthread_mutex_unlock(&g_sync_mu);

    *code = 0;
    int k = snprintf(data, (size_t)n,
        "{\"hooked\":%s,\"enabled\":%s,\"seq\":%llu,\"packets\":%llu,\"count\":%zu,\"events\":[",
        g_sync_hook_installed.load() ? "true" : "false",
        g_sync_hook_enabled.load() ? "true" : "false",
        (unsigned long long)cur_seq, (unsigned long long)g_sync_resp_packets, batch.size());

    for (size_t i = 0; i < batch.size() && k < n - 1024; i++) {
        const SyncMsgRow &r = batch[i];
        static char e_from[512], e_to[512], e_snd[512];
        jesc(r.from_user, e_from, sizeof e_from);
        jesc(r.to_user, e_to, sizeof e_to);
        jesc(r.sender, e_snd, sizeof e_snd);
        std::string e_txt(r.text.size() * 6 + 16, '\0');
        std::string e_raw(r.raw_content.size() * 6 + 16, '\0');
        std::string e_push(r.push_content.size() * 6 + 16, '\0');
        jesc(r.text.c_str(), &e_txt[0], (int)e_txt.size());
        jesc(r.raw_content.c_str(), &e_raw[0], (int)e_raw.size());
        jesc(r.push_content.c_str(), &e_push[0], (int)e_push.size());
        int need = snprintf(data + k, (size_t)(n - k),
            "%s{\"seq\":%llu,\"msg_id\":%d,\"new_msg_id\":%lld,\"msg_seq\":%u,"
            "\"msg_type\":%d,\"create_time\":%u,\"from_user\":\"%s\",\"to_user\":\"%s\","
            "\"sender\":\"%s\",\"text\":\"%s\",\"raw_content\":\"%s\",\"push_content\":\"%s\"}",
            i ? "," : "",
            (unsigned long long)r.seq, r.msg_id, (long long)r.new_msg_id, r.msg_seq,
            r.msg_type, r.create_time, e_from, e_to, e_snd,
            e_txt.c_str(), e_raw.c_str(), e_push.c_str());
        if (need <= 0 || need >= n - k) break;
        k += need;
    }
    if (k < n - 4) k += snprintf(data + k, (size_t)(n - k), "]}");
    return k;
}

static int op_dat_keys(const char *js, char *data, int n, int *code) {
    (void)js;
    MediaInfo mi = resolve_media_info();
    if (!mi.ok) {
        *code = 5;
        return snprintf(data, n, "{\"error\":\"%s\",\"xor_fn\":\"0x%llx\",\"aes_fn\":\"0x%llx\"}",
                        mi.err[0] ? mi.err : "media resolver failed",
                        (unsigned long long)mi.dat_get_xor_key,
                        (unsigned long long)mi.dat_get_aes_key);
    }
    __block uint8_t xor_key = 0;
    __block std::string aes_key;
    __block bool ran_ok = false;
    bool ran = on_main(^{
        using GetXorFn = uint8_t (*)(void);
        using GetAesFn = std::string (*)(int);
        xor_key = ((GetXorFn)(uintptr_t)mi.dat_get_xor_key)();
        aes_key = ((GetAesFn)(uintptr_t)mi.dat_get_aes_key)(2);
        ran_ok = true;
    });
    if (!ran || !ran_ok) {
        *code = 3;
        return snprintf(data, n, "{\"error\":\"main queue timeout\"}");
    }
    std::string aes16 = aes_key.size() >= 16 ? aes_key.substr(0, 16) : aes_key;
    char esc_aes[256] = {0}, esc_a16[128] = {0};
    jesc(aes_key.c_str(), esc_aes, sizeof esc_aes);
    jesc(aes16.c_str(), esc_a16, sizeof esc_a16);
    *code = 0;
    return snprintf(data, n,
        "{\"xor_key\":%u,\"xor_hex\":\"%02x\",\"aes_key\":\"%s\",\"aes_key16\":\"%s\","
        "\"dat_get_xor_key\":\"0x%llx\",\"dat_get_aes_key\":\"0x%llx\"}",
        (unsigned)xor_key, (unsigned)xor_key, esc_aes, esc_a16,
        (unsigned long long)mi.dat_get_xor_key, (unsigned long long)mi.dat_get_aes_key);
}
#endif

#ifndef WXAGENT_CLI
static bool ju64(const char *js, const char *key, uint64_t *out) {
    const char *p = json_find(js, key);
    if (!p) return false;
    if (*p == '"') p++;
    if (*p < '0' || *p > '9') return false;
    *out = strtoull(p, NULL, 10);
    return true;
}

static int fmt_cgi_result(const RawCgiResult &r, char *data, int n, int *code, const char *extra_json = NULL) {
    *code = r.ok ? 0 : 4;
    std::string sum;
    if (!r.resp_bytes.empty()) pb_summarize_json(r.resp_bytes.data(), r.resp_bytes.size(), sum);
    else sum = "{}";
    std::string b64 = base64_encode(r.resp_bytes.data(), r.resp_bytes.size());
    char esc_err[256] = {0}, esc_berr[256] = {0};
    jesc(r.err, esc_err, sizeof esc_err);
    jesc(r.base_err.c_str(), esc_berr, sizeof esc_berr);
    return snprintf(data, n,
        "{\"ok\":%s,\"task_id\":%u,\"err_type\":%d,\"err_code\":%d,\"ret\":%d,"
        "\"base_err\":\"%s\",\"error\":\"%s\",\"parsed\":%s,\"resp_b64\":\"%s\"%s%s}",
        r.ok ? "true" : "false", r.task_id, r.err_type, r.err_code, r.base_ret,
        esc_berr, esc_err, sum.c_str(), b64.c_str(),
        extra_json ? "," : "", extra_json ? extra_json : "");
}

// ── Batch 1 Ops: rawcgi, revoke, pat ──
static int op_rawcgi(const char *js, char *data, int n, int *code) {
    char uri[256] = {0};
    static char b64_buf[32768];
    b64_buf[0] = 0;
    if (!jstr(js, "uri", uri, sizeof uri) || !uri[0]) {
        *code = 1; return snprintf(data, n, "{\"error\":\"missing uri\"}");
    }
    uint64_t cmdid = 0;
    ju64(js, "cmdid", &cmdid);
    if (!cmdid) cmdid = resolve_cgi_cmdid_by_uri(uri, 0);
    if (!cmdid) {
        *code = 1; return snprintf(data, n, "{\"error\":\"missing/unknown cmdid\"}");
    }
    jstr(js, "req_b64", b64_buf, sizeof b64_buf);
    int with_base = 1; jint(js, "with_basereq", &with_base);
    int scene = 0; jint(js, "scene", &scene);
    std::vector<uint8_t> payload = base64_decode(b64_buf);
    RawCgiResult r = wx_send_raw_cgi(uri, cmdid, payload, with_base != 0, (uint32_t)scene);
    return fmt_cgi_result(r, data, n, code);
}

static int op_pat(const char *js, char *data, int n, int *code) {
    char chat[256] = {0}, target[256] = {0}, from[256] = {0}, client_id[256] = {0};
    jstr(js, "chat", chat, sizeof chat);
    jstr(js, "patted", target, sizeof target);
    if (!target[0]) jstr(js, "to", target, sizeof target);
    if (!target[0]) jstr(js, "wxid", target, sizeof target);
    jstr(js, "from", from, sizeof from);
    jstr(js, "client_msg_id", client_id, sizeof client_id);
    if (!from[0]) {
        std::string sw = query_self_wxid();
        if (!sw.empty()) snprintf(from, sizeof from, "%s", sw.c_str());
    }
    if (!chat[0] && target[0]) snprintf(chat, sizeof chat, "%s", target);
    if (!chat[0] || !target[0]) {
        *code = 1; return snprintf(data, n, "{\"error\":\"missing chat/patted wxid\"}");
    }
    if (!client_id[0]) {
        snprintf(client_id, sizeof client_id, "%s_%s_%ld", from[0] ? from : "pat", target, (long)time(NULL));
    }
    int scene = strstr(chat, "@chatroom") ? 1 : 0;
    jint(js, "scene", &scene);

    PbW w;
    w.str(2, from);
    w.str(3, chat);
    w.str(4, target);
    w.str(5, client_id);
    w.u32(6, (uint32_t)scene);
    uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/sendpat", 849);
    RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/sendpat", cmdid, w.b, true, (uint32_t)scene);
    return fmt_cgi_result(r, data, n, code);
}

static int op_revoke(const char *js, char *data, int n, int *code) {
    char chat[256] = {0}, from[256] = {0}, client_id[256] = {0};
    jstr(js, "chat", chat, sizeof chat);
    if (!chat[0]) jstr(js, "to", chat, sizeof chat);
    jstr(js, "from", from, sizeof from);
    jstr(js, "client_msg_id", client_id, sizeof client_id);
    if (!from[0]) {
        std::string sw = query_self_wxid();
        if (!sw.empty()) snprintf(from, sizeof from, "%s", sw.c_str());
    }
    uint64_t svr_id = 0, local_id = 0, create_time = 0;
    ju64(js, "svr_msg_id", &svr_id);
    if (!svr_id) ju64(js, "new_msg_id", &svr_id);
    ju64(js, "local_id", &local_id);
    ju64(js, "create_time", &create_time);
    int use_batch = 1; jint(js, "batch", &use_batch);
    int scene = strstr(chat, "@chatroom") ? 1 : 0;
    jint(js, "scene", &scene);
    if (!chat[0] || !svr_id) {
        *code = 1; return snprintf(data, n, "{\"error\":\"missing chat or svr_msg_id\"}");
    }
    if (!create_time) create_time = (uint64_t)time(NULL);
    if (!client_id[0]) snprintf(client_id, sizeof client_id, "%llu", (unsigned long long)create_time);

    if (use_batch) {
        PbW item;
        item.u64(1, svr_id);
        item.str(2, client_id);
        item.u32(3, (uint32_t)create_time);
        item.u32(4, (uint32_t)local_id);
        item.u32(5, 0);

        PbW w;
        w.str(2, from);
        w.str(3, chat);
        w.u32(4, (uint32_t)scene);
        w.u64(5, (uint64_t)time(NULL));
        w.msg(6, item);
        uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/batchrevokemsg", 24609);
        RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/batchrevokemsg", cmdid, w.b, true, (uint32_t)scene);
        return fmt_cgi_result(r, data, n, code);
    } else {
        PbW w;
        w.str(2, client_id);
        w.u32(3, (uint32_t)create_time);
        w.u32(4, (uint32_t)create_time);
        w.u32(5, 0);
        w.str(6, from);
        w.str(7, chat);
        w.u32(8, (uint32_t)local_id);
        w.u64(9, svr_id);
        uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/revokemsg", 594);
        RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/revokemsg", cmdid, w.b, true, (uint32_t)scene);
        return fmt_cgi_result(r, data, n, code);
    }
}

// ── Batch 2 Helpers & Ops: Friends / Contacts / Oplog / ChatRoom ──
static void pb_sk_str(PbW &w, uint32_t field, const std::string &s) {
    PbW sub;
    sub.str(1, s);
    w.msg(field, sub);
}

static void pb_sk_buf(PbW &w, uint32_t field, const void *p, size_t n) {
    PbW sub;
    sub.u32(1, (uint32_t)n);
    if (n) sub.bytes(2, p, n);
    w.msg(field, sub);
}

static void jstr_list(const char *js, const char *key, std::vector<std::string> &out) {
    out.clear();
    const char *p = json_find(js, key);
    if (!p) return;
    if (*p == '[') {
        p++;
        while (*p && *p != ']') {
            while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r' || *p == ',') p++;
            if (*p == '"') {
                p++;
                std::string cur;
                while (*p && *p != '"') {
                    if (*p == '\\' && p[1]) {
                        p++;
                        cur.push_back(*p++);
                    } else {
                        cur.push_back(*p++);
                    }
                }
                if (*p == '"') p++;
                if (!cur.empty()) out.push_back(cur);
            } else if (*p == ']') {
                break;
            } else {
                p++;
            }
        }
        return;
    }
    char single[4096] = {0};
    if (jstr(js, key, single, sizeof single) && single[0]) {
        const char *cur = single;
        while (*cur) {
            const char *comma = strchr(cur, ',');
            size_t len = comma ? (size_t)(comma - cur) : strlen(cur);
            while (len && (*cur == ' ' || *cur == '\t')) { cur++; len--; }
            while (len && (cur[len - 1] == ' ' || cur[len - 1] == '\t')) len--;
            if (len) out.emplace_back(cur, len);
            if (!comma) break;
            cur = comma + 1;
        }
    }
}

static int op_verifyuser(const char *js, char *data, int n, int *code) {
    char wxid[256] = {0}, ticket[1024] = {0}, antispam[1024] = {0}, content[512] = {0};
    char chatroom[256] = {0}, src_user[256] = {0}, src_nick[256] = {0}, action[32] = {0};
    jstr(js, "wxid", wxid, sizeof wxid);
    if (!wxid[0]) jstr(js, "to", wxid, sizeof wxid);
    if (!wxid[0]) jstr(js, "value", wxid, sizeof wxid);
    jstr(js, "ticket", ticket, sizeof ticket);
    if (!ticket[0]) jstr(js, "v4", ticket, sizeof ticket);
    if (!ticket[0]) jstr(js, "verify_user_ticket", ticket, sizeof ticket);
    jstr(js, "antispam_ticket", antispam, sizeof antispam);
    jstr(js, "content", content, sizeof content);
    if (!content[0]) jstr(js, "hello", content, sizeof content);
    jstr(js, "chatroom", chatroom, sizeof chatroom);
    if (!chatroom[0]) jstr(js, "chat_room_username", chatroom, sizeof chatroom);
    jstr(js, "source_username", src_user, sizeof src_user);
    jstr(js, "source_nickname", src_nick, sizeof src_nick);
    jstr(js, "action", action, sizeof action);

    if (!wxid[0]) {
        *code = 1; return snprintf(data, n, "{\"error\":\"missing wxid/value\"}");
    }
    int opcode = 2;
    if (!strcmp(action, "add")) opcode = 1;
    else if (!strcmp(action, "request")) opcode = 2;
    else if (!strcmp(action, "accept")) opcode = 3;
    else if (!strcmp(action, "reject")) opcode = 4;
    jint(js, "opcode", &opcode);

    int scene = chatroom[0] ? 14 : 3;
    jint(js, "scene", &scene);
    int sub_scene = 0; jint(js, "sub_scene", &sub_scene);
    int friend_flag = 0; bool has_flag = jint(js, "friend_flag", &friend_flag);
    int need_confirm = 0; bool has_nc = jint(js, "need_confirm", &need_confirm);

    PbW vu;
    vu.str(1, wxid);
    if (ticket[0]) vu.str(2, ticket);
    if (antispam[0]) vu.str(3, antispam);
    if (has_flag) vu.u32(4, (uint32_t)friend_flag);
    if (chatroom[0]) vu.str(5, chatroom);
    if (src_user[0]) vu.str(6, src_user);
    if (src_nick[0]) vu.str(7, src_nick);
    if (sub_scene) vu.u32(13, (uint32_t)sub_scene);

    PbW packed_scene;
    packed_scene.varint((uint32_t)scene);

    PbW w;
    w.u32(2, (uint32_t)opcode);
    w.u32(3, 1);
    w.msg(4, vu);
    w.str(5, content);
    w.u32(6, 1);
    w.bytes(7, packed_scene.b.data(), packed_scene.b.size());
    w.u32(8, 0);
    if (has_nc) w.u32(12, (uint32_t)need_confirm);

    uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/verifyuser", 137);
    RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/verifyuser", cmdid, w.b, true, (uint32_t)scene);
    return fmt_cgi_result(r, data, n, code);
}

static int send_single_oplog(int32_t cmd_id, const std::vector<uint8_t> &payload, char *data, int n, int *code) {
    PbW cmd_item;
    cmd_item.i32(1, cmd_id);
    pb_sk_buf(cmd_item, 2, payload.data(), payload.size());

    PbW cmd_list;
    cmd_list.u32(1, 1);
    cmd_list.msg(2, cmd_item);

    PbW req;
    req.msg(1, cmd_list); // OplogRequest has NO BaseRequest

    uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/oplog", 681);
    RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/oplog", cmdid, req.b, false, 0);
    return fmt_cgi_result(r, data, n, code);
}

static int op_oplog(const char *js, char *data, int n, int *code) {
    char action[64] = {0};
    jstr(js, "action", action, sizeof action);
    int cmd_id = 0;
    jint(js, "cmd_id", &cmd_id);

    if (!strcmp(action, "delete_contact") || !strcmp(action, "del_contact") || cmd_id == 7) {
        char wxid[256] = {0};
        jstr(js, "wxid", wxid, sizeof wxid);
        if (!wxid[0]) jstr(js, "to", wxid, sizeof wxid);
        if (!wxid[0]) jstr(js, "user", wxid, sizeof wxid);
        if (!wxid[0]) { *code = 1; return snprintf(data, n, "{\"error\":\"missing wxid\"}"); }
        PbW p;
        pb_sk_str(p, 1, wxid);
        return send_single_oplog(7, p.b, data, n, code);
    }
    if (!strcmp(action, "mod_chatroom_topic") || cmd_id == 27) {
        char room[256] = {0}, topic[512] = {0};
        jstr(js, "chatroom", room, sizeof room);
        if (!room[0]) jstr(js, "chat", room, sizeof room);
        jstr(js, "topic", topic, sizeof topic);
        if (!topic[0]) jstr(js, "name", topic, sizeof topic);
        if (!room[0]) { *code = 1; return snprintf(data, n, "{\"error\":\"missing chatroom\"}"); }
        PbW p;
        pb_sk_str(p, 1, room);
        pb_sk_str(p, 2, topic);
        return send_single_oplog(27, p.b, data, n, code);
    }
    if (!strcmp(action, "mod_chatroom_displayname") || cmd_id == 48) {
        char room[256] = {0}, wxid[256] = {0}, disp[256] = {0};
        jstr(js, "chatroom", room, sizeof room);
        if (!room[0]) jstr(js, "chat", room, sizeof room);
        jstr(js, "wxid", wxid, sizeof wxid);
        if (!wxid[0]) jstr(js, "user", wxid, sizeof wxid);
        jstr(js, "display_name", disp, sizeof disp);
        if (!disp[0]) jstr(js, "nickname", disp, sizeof disp);
        if (!room[0] || !wxid[0]) {
            *code = 1; return snprintf(data, n, "{\"error\":\"missing chatroom/wxid\"}");
        }
        PbW p;
        p.str(1, room);
        p.str(2, wxid);
        p.str(3, disp);
        return send_single_oplog(48, p.b, data, n, code);
    }
    if (cmd_id > 0) {
        static char b64[32768];
        b64[0] = 0;
        jstr(js, "cmd_buf_b64", b64, sizeof b64);
        std::vector<uint8_t> raw = base64_decode(b64);
        return send_single_oplog((int32_t)cmd_id, raw, data, n, code);
    }
    *code = 1;
    return snprintf(data, n, "{\"error\":\"unknown oplog action/cmd_id\"}");
}

static int op_search_contact(const char *js, char *data, int n, int *code) {
    char query[256] = {0};
    jstr(js, "query", query, sizeof query);
    if (!query[0]) jstr(js, "wxid", query, sizeof query);
    if (!query[0]) jstr(js, "user", query, sizeof query);
    if (!query[0]) { *code = 1; return snprintf(data, n, "{\"error\":\"missing query/wxid\"}"); }
    int opcode = 0; jint(js, "op_code", &opcode);
    int from_scene = 1; jint(js, "from_scene", &from_scene);

    PbW w;
    pb_sk_str(w, 2, query);
    w.u32(3, (uint32_t)opcode);
    w.u32(5, (uint32_t)from_scene);
    uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/searchcontact", 106);
    RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/searchcontact", cmdid, w.b, true, 0);
    return fmt_cgi_result(r, data, n, code);
}

static int op_get_contact(const char *js, char *data, int n, int *code) {
    std::vector<std::string> wxids;
    jstr_list(js, "wxids", wxids);
    if (wxids.empty()) jstr_list(js, "wxid", wxids);
    if (wxids.empty()) jstr_list(js, "user", wxids);
    if (wxids.empty()) { *code = 1; return snprintf(data, n, "{\"error\":\"missing wxid/wxids\"}"); }

    char ticket[1024] = {0}, room[256] = {0};
    jstr(js, "ticket", ticket, sizeof ticket);
    jstr(js, "chatroom", room, sizeof room);
    int scene = 0; jint(js, "scene", &scene);

    PbW w;
    w.u32(2, (uint32_t)wxids.size());
    for (const auto &u : wxids) pb_sk_str(w, 3, u);
    if (ticket[0]) {
        w.u32(4, 1);
        pb_sk_str(w, 5, ticket);
    } else {
        w.u32(4, 0);
    }
    if (scene) w.u32(6, (uint32_t)scene);
    if (room[0]) pb_sk_str(w, 7, room);

    uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/getcontact", 182);
    RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/getcontact", cmdid, w.b, true, 0);
    return fmt_cgi_result(r, data, n, code);
}

static int op_chatroom(const char *js, char *data, int n, int *code) {
    char action[64] = {0}, room[256] = {0};
    jstr(js, "action", action, sizeof action);
    jstr(js, "chatroom", room, sizeof room);
    if (!room[0]) jstr(js, "chat", room, sizeof room);
    if (!room[0]) jstr(js, "room_name", room, sizeof room);

    std::vector<std::string> members;
    jstr_list(js, "members", members);
    if (members.empty()) jstr_list(js, "wxids", members);
    if (members.empty()) jstr_list(js, "wxid", members);

    if (!strcmp(action, "create")) {
        if (members.empty()) { *code = 1; return snprintf(data, n, "{\"error\":\"missing members\"}"); }
        char topic[256] = {0}; jstr(js, "topic", topic, sizeof topic);
        PbW w;
        pb_sk_str(w, 2, topic);
        w.u32(3, (uint32_t)members.size());
        for (const auto &m : members) {
            PbW mr; pb_sk_str(mr, 1, m);
            w.msg(4, mr);
        }
        uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/createchatroom", 119);
        RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/createchatroom", cmdid, w.b, true, 0);
        return fmt_cgi_result(r, data, n, code);
    }
    if (!strcmp(action, "add_member") || !strcmp(action, "add")) {
        if (!room[0] || members.empty()) { *code = 1; return snprintf(data, n, "{\"error\":\"missing chatroom/members\"}"); }
        PbW w;
        w.u32(2, (uint32_t)members.size());
        for (const auto &m : members) {
            PbW mr; pb_sk_str(mr, 1, m);
            w.msg(3, mr);
        }
        pb_sk_str(w, 4, room);
        uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/addchatroommember", 120);
        RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/addchatroommember", cmdid, w.b, true, 0);
        return fmt_cgi_result(r, data, n, code);
    }
    if (!strcmp(action, "invite_member") || !strcmp(action, "invite")) {
        if (!room[0] || members.empty()) { *code = 1; return snprintf(data, n, "{\"error\":\"missing chatroom/members\"}"); }
        int iscene = 0; jint(js, "invite_scene", &iscene);
        char reason[512] = {0}; jstr(js, "reason", reason, sizeof reason);
        PbW w;
        w.u32(2, (uint32_t)members.size());
        for (const auto &m : members) {
            PbW mr; pb_sk_str(mr, 1, m);
            w.msg(3, mr);
        }
        pb_sk_str(w, 4, room);
        w.u32(5, (uint32_t)iscene);
        if (reason[0]) w.str(6, reason);
        uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/invitechatroommember", 610);
        RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/invitechatroommember", cmdid, w.b, true, 0);
        return fmt_cgi_result(r, data, n, code);
    }
    if (!strcmp(action, "del_member") || !strcmp(action, "kick") || !strcmp(action, "del")) {
        if (!room[0] || members.empty()) { *code = 1; return snprintf(data, n, "{\"error\":\"missing chatroom/members\"}"); }
        int scene = 0; jint(js, "scene", &scene);
        PbW w;
        w.u32(2, (uint32_t)members.size());
        for (const auto &m : members) {
            PbW dmr; pb_sk_str(dmr, 1, m);
            w.msg(3, dmr);
        }
        w.str(4, room);
        w.u32(5, (uint32_t)scene);
        uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/delchatroommember", 179);
        RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/delchatroommember", cmdid, w.b, true, (uint32_t)scene);
        return fmt_cgi_result(r, data, n, code);
    }
    if (!strcmp(action, "approve")) {
        char ticket[1024] = {0}, inviter[256] = {0};
        jstr(js, "ticket", ticket, sizeof ticket);
        jstr(js, "inviter", inviter, sizeof inviter);
        if (!inviter[0]) jstr(js, "inviter_username", inviter, sizeof inviter);
        if (!room[0] || !ticket[0]) { *code = 1; return snprintf(data, n, "{\"error\":\"missing chatroom/ticket\"}"); }
        PbW w;
        w.str(1, room); // ApproveAddChatRoomMemberRequest has NO BaseRequest
        w.str(2, ticket);
        if (inviter[0]) w.str(3, inviter);
        for (const auto &m : members) w.str(4, m);
        uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/approveaddchatroommember", 774);
        RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/approveaddchatroommember", cmdid, w.b, false, 0);
        return fmt_cgi_result(r, data, n, code);
    }
    if (!strcmp(action, "set_announcement") || !strcmp(action, "announcement")) {
        if (!room[0]) { *code = 1; return snprintf(data, n, "{\"error\":\"missing chatroom\"}"); }
        char text[2048] = {0}, xml[2048] = {0};
        jstr(js, "announcement", text, sizeof text);
        if (!text[0]) jstr(js, "content", text, sizeof text);
        if (!text[0]) jstr(js, "text", text, sizeof text);
        jstr(js, "xml_content", xml, sizeof xml);
        int flag = 1; jint(js, "flag", &flag);
        int save = 1; jint(js, "is_save", &save);
        PbW w;
        w.str(2, room);
        w.str(3, text);
        w.u32(4, (uint32_t)flag);
        if (xml[0]) w.str(5, xml);
        w.u32(6, (uint32_t)save);
        uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/setchatroomannouncement", 993);
        RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/setchatroomannouncement", cmdid, w.b, true, 0);
        return fmt_cgi_result(r, data, n, code);
    }
    if (!strcmp(action, "mod_topic") || !strcmp(action, "topic")) {
        char topic[512] = {0}; jstr(js, "topic", topic, sizeof topic);
        if (!topic[0]) jstr(js, "name", topic, sizeof topic);
        if (!room[0]) { *code = 1; return snprintf(data, n, "{\"error\":\"missing chatroom\"}"); }
        PbW p;
        pb_sk_str(p, 1, room);
        pb_sk_str(p, 2, topic);
        return send_single_oplog(27, p.b, data, n, code);
    }
    if (!strcmp(action, "mod_displayname") || !strcmp(action, "displayname")) {
        char wxid[256] = {0}, disp[256] = {0};
        jstr(js, "wxid", wxid, sizeof wxid);
        jstr(js, "display_name", disp, sizeof disp);
        if (!disp[0]) jstr(js, "nickname", disp, sizeof disp);
        if (!room[0] || !wxid[0]) { *code = 1; return snprintf(data, n, "{\"error\":\"missing chatroom/wxid\"}"); }
        PbW p;
        p.str(1, room);
        p.str(2, wxid);
        p.str(3, disp);
        return send_single_oplog(48, p.b, data, n, code);
    }
    if (!strcmp(action, "detail") || !strcmp(action, "info") || !strcmp(action, "info_detail")) {
        if (!room[0]) { *code = 1; return snprintf(data, n, "{\"error\":\"missing chatroom\"}"); }
        PbW w;
        w.str(2, room);
        uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/getchatroominfodetail", 223);
        RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/getchatroominfodetail", cmdid, w.b, true, 0);
        return fmt_cgi_result(r, data, n, code);
    }
    *code = 1;
    return snprintf(data, n, "{\"error\":\"unknown chatroom action\"}");
}

// ── Batch 3 Ops: SNS (Moments) & Finder / Biz ──
static std::string xml_escape(const char *s) {
    std::string out;
    for (; *s; s++) {
        switch (*s) {
            case '&': out += "&amp;"; break;
            case '<': out += "&lt;"; break;
            case '>': out += "&gt;"; break;
            case '"': out += "&quot;"; break;
            case '\'': out += "&apos;"; break;
            default: out.push_back(*s);
        }
    }
    return out;
}

static int op_sns_post(const char *js, char *data, int n, int *code) {
    static char xml_buf[32768];
    static char text_buf[16384];
    char title[512] = {0}, url[2048] = {0}, username[256] = {0}, client_id[256] = {0};
    xml_buf[0] = 0;
    text_buf[0] = 0;
    jstr(js, "xml", xml_buf, sizeof xml_buf);
    jstr(js, "text", text_buf, sizeof text_buf);
    if (!text_buf[0]) jstr(js, "content", text_buf, sizeof text_buf);
    if (!text_buf[0]) jstr(js, "desc", text_buf, sizeof text_buf);
    jstr(js, "title", title, sizeof title);
    jstr(js, "url", url, sizeof url);
    if (!url[0]) jstr(js, "content_url", url, sizeof url);
    jstr(js, "username", username, sizeof username);
    if (!username[0]) jstr(js, "from", username, sizeof username);
    if (!username[0]) {
        std::string sw = query_self_wxid();
        if (!sw.empty()) snprintf(username, sizeof username, "%s", sw.c_str());
    }
    jstr(js, "client_id", client_id, sizeof client_id);
    int privacy = 0; jint(js, "privacy", &privacy);
    int sync_flag = 0; jint(js, "sync_flag", &sync_flag);
    uint64_t ts = (uint64_t)time(NULL);
    if (!client_id[0]) {
        snprintf(client_id, sizeof client_id, "wxagent_sns_%llu", (unsigned long long)ts);
    }

    std::string xml_str;
    if (xml_buf[0]) {
        xml_str = xml_buf;
    } else if (text_buf[0] || url[0]) {
        int cstyle = url[0] ? 3 : 2;
        char cstyle_s[16], ts_s[32], priv_s[16];
        snprintf(cstyle_s, sizeof cstyle_s, "%d", cstyle);
        snprintf(ts_s, sizeof ts_s, "%llu", (unsigned long long)ts);
        snprintf(priv_s, sizeof priv_s, "%d", privacy ? 1 : 0);
        xml_str = "<TimelineObject><id>0</id><username>" + xml_escape(username) + "</username>"
                  "<createTime>" + std::string(ts_s) + "</createTime>"
                  "<contentDesc>" + xml_escape(text_buf) + "</contentDesc>"
                  "<contentDescShowType>0</contentDescShowType><contentDescScene>3</contentDescScene>"
                  "<private>" + std::string(priv_s) + "</private><sightFolded>0</sightFolded><showFlag>0</showFlag>"
                  "<ContentObject><contentStyle>" + std::string(cstyle_s) + "</contentStyle>"
                  "<title>" + xml_escape(title) + "</title>"
                  "<description>" + xml_escape(text_buf) + "</description>";
        if (url[0]) xml_str += "<contentUrl>" + xml_escape(url) + "</contentUrl>";
        xml_str += "</ContentObject></TimelineObject>";
    } else {
        *code = 1; return snprintf(data, n, "{\"error\":\"missing text/content/xml\"}");
    }

    std::vector<std::string> with_users;
    jstr_list(js, "with_users", with_users);

    PbW w;
    pb_sk_buf(w, 2, xml_str.data(), xml_str.size());
    w.u32(3, (uint32_t)with_users.size());
    for (const auto &u : with_users) pb_sk_str(w, 4, u);
    w.u32(5, (uint32_t)privacy);
    w.u32(6, (uint32_t)sync_flag);
    w.str(7, client_id);
    w.u32(8, 0);

    uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/mmsnspost", 209);
    RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/mmsnspost", cmdid, w.b, true, 0);
    return fmt_cgi_result(r, data, n, code);
}

static int op_sns_comment(const char *js, char *data, int n, int *code) {
    uint64_t sns_id = 0, parent_id = 0, reply_cid = 0;
    ju64(js, "id", &sns_id);
    if (!sns_id) ju64(js, "sns_id", &sns_id);
    ju64(js, "parent_id", &parent_id);
    if (!parent_id) parent_id = sns_id;
    ju64(js, "reply_comment_id", &reply_cid);
    if (!sns_id) { *code = 1; return snprintf(data, n, "{\"error\":\"missing sns id\"}"); }

    char action[32] = {0}, content[2048] = {0}, from_u[256] = {0}, to_u[256] = {0};
    char from_nick[256] = {0}, to_nick[256] = {0}, client_id[256] = {0};
    jstr(js, "action", action, sizeof action);
    jstr(js, "content", content, sizeof content);
    if (!content[0]) jstr(js, "text", content, sizeof content);
    jstr(js, "from", from_u, sizeof from_u);
    if (!from_u[0]) jstr(js, "from_username", from_u, sizeof from_u);
    if (!from_u[0]) {
        std::string sw = query_self_wxid();
        if (!sw.empty()) snprintf(from_u, sizeof from_u, "%s", sw.c_str());
    }
    jstr(js, "to", to_u, sizeof to_u);
    if (!to_u[0]) jstr(js, "to_username", to_u, sizeof to_u);
    jstr(js, "from_nickname", from_nick, sizeof from_nick);
    jstr(js, "to_nickname", to_nick, sizeof to_nick);
    jstr(js, "client_id", client_id, sizeof client_id);

    int type = 1;
    if (!strcmp(action, "comment") || content[0]) type = 2;
    else if (!strcmp(action, "like")) type = 1;
    jint(js, "type", &type);
    int source = 0; jint(js, "source", &source);
    if (type == 2 && !content[0]) {
        *code = 1; return snprintf(data, n, "{\"error\":\"missing comment content\"}");
    }
    uint32_t now_ts = (uint32_t)time(NULL);
    if (!client_id[0]) {
        snprintf(client_id, sizeof client_id, "wxagent_cm_%llu_%u", (unsigned long long)sns_id, now_ts);
    }

    PbW act;
    if (from_u[0]) act.str(1, from_u);
    if (to_u[0]) act.str(2, to_u);
    if (from_nick[0]) act.str(3, from_nick);
    if (to_nick[0]) act.str(4, to_nick);
    act.u32(5, (uint32_t)type);
    act.u32(6, (uint32_t)source);
    act.u32(7, now_ts);
    if (content[0]) act.str(8, content);
    if (reply_cid > 0) {
        if (reply_cid <= 0x7FFFFFFFULL) act.i32(9, (int32_t)reply_cid);
        act.u64(12, reply_cid);
    }

    PbW grp;
    grp.u64(1, sns_id);
    grp.u64(2, parent_id);
    grp.msg(3, act);
    if (reply_cid > 0 && to_u[0]) {
        PbW ref;
        ref.str(1, to_u);
        ref.u32(5, 2);
        ref.u64(13, reply_cid);
        grp.msg(4, ref);
    }
    grp.str(5, client_id);

    PbW w;
    w.msg(2, grp);
    w.str(3, client_id);

    uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/mmsnscomment", 213);
    RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/mmsnscomment", cmdid, w.b, true, (uint32_t)source);
    return fmt_cgi_result(r, data, n, code);
}

static int op_sns_op(const char *js, char *data, int n, int *code) {
    uint64_t sns_id = 0, cid = 0;
    ju64(js, "id", &sns_id);
    if (!sns_id) ju64(js, "sns_id", &sns_id);
    ju64(js, "comment_id", &cid);
    if (!sns_id) { *code = 1; return snprintf(data, n, "{\"error\":\"missing sns id\"}"); }

    char action[64] = {0};
    jstr(js, "action", action, sizeof action);
    int op_type = 0;
    if (!strcmp(action, "delete") || !strcmp(action, "delete_post")) op_type = 1;
    else if (!strcmp(action, "set_privacy") || !strcmp(action, "private")) op_type = 2;
    else if (!strcmp(action, "cancel_privacy") || !strcmp(action, "public")) op_type = 3;
    else if (!strcmp(action, "delete_comment")) op_type = 4;
    else if (!strcmp(action, "unlike") || !strcmp(action, "cancel_like")) op_type = 5;
    jint(js, "op_type", &op_type);
    if (!op_type) { *code = 1; return snprintf(data, n, "{\"error\":\"missing op_type/action\"}"); }

    char ext_b64[4096] = {0};
    jstr(js, "ext_b64", ext_b64, sizeof ext_b64);
    std::vector<uint8_t> ext = ext_b64[0] ? base64_decode(ext_b64) : std::vector<uint8_t>{};
    if (ext.empty() && op_type == 4 && cid > 0) {
        PbW dc;
        if (cid <= 0x7FFFFFFFULL) dc.i32(1, (int32_t)cid);
        ext = std::move(dc.b);
    }

    PbW item;
    item.u64(1, sns_id);
    item.u32(2, (uint32_t)op_type);
    if (!ext.empty()) pb_sk_buf(item, 3, ext.data(), ext.size());

    PbW w;
    w.u32(2, 1);
    w.msg(3, item);

    uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/mmsnsobjectop", 218);
    RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/mmsnsobjectop", cmdid, w.b, true, 0);
    return fmt_cgi_result(r, data, n, code);
}

static int op_sns_feed(const char *js, char *data, int n, int *code) {
    char action[32] = {0}, md5[256] = {0}, username[256] = {0};
    jstr(js, "action", action, sizeof action);
    jstr(js, "first_page_md5", md5, sizeof md5);
    jstr(js, "username", username, sizeof username);
    if (!username[0]) jstr(js, "wxid", username, sizeof username);
    uint64_t max_id = 0, min_id = 0, client_latest = 0, obj_id = 0;
    ju64(js, "max_id", &max_id);
    ju64(js, "min_filter_id", &min_id);
    ju64(js, "client_latest_id", &client_latest);
    ju64(js, "id", &obj_id);
    if (!obj_id) ju64(js, "sns_id", &obj_id);
    int last_req = 0; jint(js, "last_request_time", &last_req);

    if (!action[0]) snprintf(action, sizeof action, obj_id ? "detail" : (username[0] ? "userpage" : "timeline"));

    if (!strcmp(action, "detail")) {
        if (!obj_id) { *code = 1; return snprintf(data, n, "{\"error\":\"missing sns id\"}"); }
        int grp_det = 0; jint(js, "group_detail", &grp_det);
        PbW w;
        w.u64(2, obj_id);
        w.u32(3, (uint32_t)grp_det);
        uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/mmsnsobjectdetail", 210);
        RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/mmsnsobjectdetail", cmdid, w.b, true, 0);
        return fmt_cgi_result(r, data, n, code);
    }
    if (!strcmp(action, "userpage")) {
        if (!username[0]) {
            std::string sw = query_self_wxid();
            if (!sw.empty()) snprintf(username, sizeof username, "%s", sw.c_str());
        }
        int source = 0; jint(js, "source", &source);
        int filter_type = 0; jint(js, "filter_type", &filter_type);
        PbW w;
        w.str(2, md5);
        w.str(3, username);
        w.u64(4, max_id);
        w.u32(5, (uint32_t)source);
        w.u64(6, min_id);
        w.u32(7, (uint32_t)last_req);
        w.u32(8, (uint32_t)filter_type);
        uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/mmsnsuserpage", 212);
        RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/mmsnsuserpage", cmdid, w.b, true, 0);
        return fmt_cgi_result(r, data, n, code);
    }
    PbW w;
    w.str(2, md5);
    w.u64(3, max_id);
    w.u64(4, min_id);
    w.u32(5, (uint32_t)last_req);
    w.u64(6, client_latest);
    uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/mmsnstimeline", 211);
    RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/mmsnstimeline", cmdid, w.b, true, 0);
    return fmt_cgi_result(r, data, n, code);
}

static int op_finder_biz(const char *js, char *data, int n, int *code) {
    char action[64] = {0};
    jstr(js, "action", action, sizeof action);
    PbW fbr;
    int userver = 20240000; jint(js, "userver", &userver);
    fbr.u32(1, (uint32_t)userver);

    if (!strcmp(action, "finderinit")) {
        PbW w;
        w.msg(2, fbr);
        uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/finderinit", 3930);
        RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/finderinit", cmdid, w.b, true, 0);
        return fmt_cgi_result(r, data, n, code);
    }
    if (!strcmp(action, "findersync")) {
        int selector = 0; jint(js, "selector", &selector);
        int scene = 0; jint(js, "scene", &scene);
        char key_b64[4096] = {0}; jstr(js, "key_buf_b64", key_b64, sizeof key_b64);
        PbW w;
        w.u32(3, (uint32_t)selector);
        if (key_b64[0]) {
            std::vector<uint8_t> kb = base64_decode(key_b64);
            pb_sk_buf(w, 4, kb.data(), kb.size());
        }
        w.u32(8, (uint32_t)scene);
        w.msg(10, fbr);
        uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/findersync", 3565);
        RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/findersync", cmdid, w.b, true, (uint32_t)scene);
        return fmt_cgi_result(r, data, n, code);
    }
    if (!strcmp(action, "finderuserpagepreview") || !strcmp(action, "finder_preview")) {
        char fuser[256] = {0};
        jstr(js, "finder_username", fuser, sizeof fuser);
        if (!fuser[0]) jstr(js, "username", fuser, sizeof fuser);
        if (!fuser[0]) { *code = 1; return snprintf(data, n, "{\"error\":\"missing finder_username\"}"); }
        PbW w;
        w.msg(2, fbr);
        w.str(11, fuser);
        uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/finderuserpagepreview", 6611);
        RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/finderuserpagepreview", cmdid, w.b, true, 0);
        return fmt_cgi_result(r, data, n, code);
    }
    if (!strcmp(action, "batchgetappmsg")) {
        std::vector<std::string> urls;
        jstr_list(js, "urls", urls);
        if (urls.empty()) jstr_list(js, "url", urls);
        if (urls.empty()) { *code = 1; return snprintf(data, n, "{\"error\":\"missing url/urls\"}"); }
        int scene = 0, subscene = 0;
        jint(js, "scene", &scene);
        jint(js, "subscene", &subscene);
        PbW w;
        for (const auto &u : urls) w.str(2, u);
        if (scene) w.u32(6, (uint32_t)scene);
        if (subscene) w.u32(7, (uint32_t)subscene);
        uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/mmbiz-bin/batchgetappmsg", 2594);
        RawCgiResult r = wx_send_raw_cgi("/cgi-bin/mmbiz-bin/batchgetappmsg", cmdid, w.b, true, (uint32_t)scene);
        return fmt_cgi_result(r, data, n, code);
    }
    *code = 1;
    return snprintf(data, n, "{\"error\":\"unknown finder/biz action\"}");
}

// ── 直接通过微信 InitContact CGI 获取全量好友/群 wxid（不走 SQLite） ──
static bool parse_initcontact_resp(const std::vector<uint8_t> &buf,
                                   uint32_t *seq_wx, uint32_t *seq_cr, uint32_t *cont,
                                   std::vector<std::string> &users, std::string &seen_guard) {
    (void)seen_guard;
    const uint8_t *p = buf.data();
    size_t len = buf.size(), off = 0;
    while (off < len) {
        uint64_t k = 0;
        if (!pb_read_varint(p, len, &off, &k)) break;
        uint32_t f = (uint32_t)(k >> 3), wt = (uint32_t)(k & 7);
        if (wt == 0) {
            uint64_t v = 0;
            if (!pb_read_varint(p, len, &off, &v)) break;
            if (f == 2 && seq_wx) *seq_wx = (uint32_t)v;
            else if (f == 3 && seq_cr) *seq_cr = (uint32_t)v;
            else if (f == 4 && cont) *cont = (uint32_t)v;
        } else if (wt == 2) {
            uint64_t sl = 0;
            if (!pb_read_varint(p, len, &off, &sl) || off + sl > len) break;
            if (f == 5 && sl > 0) {
                users.emplace_back((const char *)(p + off), (size_t)sl);
            }
            off += (size_t)sl;
        } else if (!pb_skip_field(p, len, &off, wt)) break;
    }
    return true;
}

static int op_friends(const char *js, char *data, int n, int *code) {
    std::string self_wxid = query_self_wxid();
    if (self_wxid.empty()) {
        *code = 3;
        return snprintf(data, n, "{\"error\":\"self_wxid empty (not logged in?)\"}");
    }
    int seq_wx_i = 0, seq_cr_i = 0, max_pages = 25;
    jint(js, "seq_wx", &seq_wx_i);
    jint(js, "seq_cr", &seq_cr_i);
    jint(js, "max_pages", &max_pages);
    if (max_pages < 1) max_pages = 1;
    if (max_pages > 100) max_pages = 100;

    uint32_t seq_wx = (uint32_t)seq_wx_i, seq_cr = (uint32_t)seq_cr_i, cont = 0;
    std::vector<std::string> all_users;
    uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/initcontact", 851);

    int pages = 0;
    RawCgiResult last_r = {};
    for (; pages < max_pages; pages++) {
        PbW w;
        w.str(1, self_wxid);
        w.u32(2, seq_wx);
        w.u32(3, seq_cr);
        last_r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/initcontact", cmdid, w.b, false, 0);
        if (!last_r.ok) {
            return fmt_cgi_result(last_r, data, n, code);
        }
        uint32_t n_wx = seq_wx, n_cr = seq_cr, n_cont = 0;
        size_t prev_sz = all_users.size();
        parse_initcontact_resp(last_r.resp_bytes, &n_wx, &n_cr, &n_cont, all_users, self_wxid);
        bool progressed = (n_wx != seq_wx || n_cr != seq_cr || all_users.size() > prev_sz);
        seq_wx = n_wx;
        seq_cr = n_cr;
        cont = n_cont;
        if (cont == 0 || !progressed) break;
    }

    // Deduplicate preserving order
    std::vector<std::string> uniq;
    uniq.reserve(all_users.size());
    for (const auto &u : all_users) {
        bool dup = false;
        for (const auto &e : uniq) {
            if (e == u) { dup = true; break; }
        }
        if (!dup) uniq.push_back(u);
    }

    *code = 0;
    std::string json;
    json.reserve(uniq.size() * 32 + 256);
    char esc_self[256] = {0};
    jesc(self_wxid.c_str(), esc_self, sizeof esc_self);
    char hdr[512];
    snprintf(hdr, sizeof hdr,
             "{\"ok\":true,\"self_wxid\":\"%s\",\"pages\":%d,\"seq_wx\":%u,\"seq_cr\":%u,"
             "\"continue\":%u,\"count\":%zu,\"wxids\":[",
             esc_self, pages + (cont ? 0 : 1), seq_wx, seq_cr, cont, uniq.size());
    json += hdr;
    bool first = true;
    for (const auto &u : uniq) {
        char esc[512] = {0};
        jesc(u.c_str(), esc, sizeof esc);
        if (json.size() + strlen(esc) + 16 >= (size_t)n) break;
        if (!first) json += ",";
        first = false;
        json += "\""; json += esc; json += "\"";
    }
    json += "]}";
    return snprintf(data, n, "%s", json.c_str());
}

// ── 直接通过 NewSendMsg CGI (522) 发文本消息（不依赖 UI 或本地会话） ──
static RawCgiResult wx_send_text_cgi(const char *to_wxid, const char *text,
                                     uint64_t *msg_id_out = nullptr,
                                     uint64_t *new_msg_id_out = nullptr,
                                     uint32_t *create_time_out = nullptr) {
    static std::atomic<uint32_t> seq{1};
    uint32_t now_ts = (uint32_t)time(NULL);
    uint32_t cid = (now_ts ^ (seq.fetch_add(1) << 16)) & 0x7FFFFFFFu;
    if (!cid) cid = now_ts;

    PbW item;
    pb_sk_str(item, 1, to_wxid);
    item.str(2, text);
    item.u32(3, 1);       // type = 1 (Text)
    item.u32(4, now_ts);
    item.u32(5, cid);
    item.u32(7, 0);

    PbW w;
    w.u32(1, 1);
    w.msg(2, item);
    uint64_t cmdid = resolve_cgi_cmdid_by_uri("/cgi-bin/micromsg-bin/newsendmsg", 522);
    RawCgiResult r = wx_send_raw_cgi("/cgi-bin/micromsg-bin/newsendmsg", cmdid, w.b, false, 0);
    if (r.ok && !r.resp_bytes.empty()) {
        const uint8_t *p = r.resp_bytes.data();
        size_t len = r.resp_bytes.size(), off = 0;
        while (off < len) {
            uint64_t k = 0;
            if (!pb_read_varint(p, len, &off, &k)) break;
            uint32_t f = (uint32_t)(k >> 3), wt = (uint32_t)(k & 7);
            if (wt == 2 && f == 3) {
                uint64_t sl = 0;
                if (!pb_read_varint(p, len, &off, &sl) || off + sl > len) break;
                const uint8_t *sp = p + off; size_t soff = 0;
                while (soff < sl) {
                    uint64_t sk = 0;
                    if (!pb_read_varint(sp, (size_t)sl, &soff, &sk)) break;
                    uint32_t sf = (uint32_t)(sk >> 3), swt = (uint32_t)(sk & 7);
                    if (swt == 0) {
                        uint64_t sv = 0;
                        if (!pb_read_varint(sp, (size_t)sl, &soff, &sv)) break;
                        if (sf == 3 && msg_id_out) *msg_id_out = sv;
                        else if (sf == 5 && create_time_out) *create_time_out = (uint32_t)sv;
                        else if (sf == 8 && new_msg_id_out) *new_msg_id_out = sv;
                    } else if (!pb_skip_field(sp, (size_t)sl, &soff, swt)) break;
                }
                off += (size_t)sl;
            } else if (!pb_skip_field(p, len, &off, wt)) break;
        }
    }
    return r;
}
#endif

static bool looks_like_wxid(const char *s) {
    if (!s || !s[0]) return false;
    if (!strcmp(s, "filehelper")) return true;
    if (strstr(s, "@chatroom") != NULL) return true;
    if (!strncmp(s, "wxid_", 5) || !strncmp(s, "gh_", 3)) return true;
    for (const char *p = s; *p; p++) {
        unsigned char c = (unsigned char)*p;
        if (c >= 0x80 || c == ' ') return false;
    }
    return false;
}

static bool locate(bool force) {
    if (!force && g_view && g_input) return true;
    uint64_t v = 0;
    if (g_hook_view && rd64(rd64(g_hook_view + 8) + 8) == g_hook_view) {
        v = g_hook_view;
    } else {
        const char *view_cls[] = {"mmui::ChatInputView", "mmui::RedesignChatInputView", NULL};
        for (int i = 0; view_cls[i] && !v; i++) {
            QtClass c = find_class(view_cls[i]);
            if (!c.ok) continue;
            v = find_instance(c.vtable, view_cls[i]);
        }
        if (!v) { snprintf(g_last_err, sizeof g_last_err, "view metaobject/instance not found"); return false; }
    }
    g_view = v;
    g_input_class[0] = 0;
    uint64_t inp = find_child(v, "QTextEdit", 4, g_input_class, sizeof g_input_class);
    if (!inp) inp = find_child(v, "QLineEdit", 4, g_input_class, sizeof g_input_class);
    if (!inp) inp = find_child(v, "ChatInputField", 4, g_input_class, sizeof g_input_class);
    g_input = inp;
    if (!inp) snprintf(g_last_err, sizeof g_last_err, "input widget not found");
    return inp != 0;
}

static bool set_text(uint64_t widget, const char *text) {
    char nm[128]; QtClass c = {};
    if (!obj_class(widget, nm, sizeof nm, &c) || !c.ok) return false;
    int id = find_method(c.metaobj, "setPlainText");
    if (id < 0) id = find_method(c.metaobj, "setText");
    if (id < 0) id = find_method(c.metaobj, "insertPlainText");
    if (id < 0) return false;
    int n = 0;
    void *blk = make_qstring(text, &n);
    if (!blk) return false;
    void *args[2] = { NULL, &blk };
    // setPlainText 位于基类 QTextEdit，需走虚表 qt_metacall（逐层扣减方法数）
    ((qt_metacall_fn)c.qt_metacall)((void *)widget, 0, id, args);
    return true;
}

static bool trigger_send(uint64_t view, int action) {
    char nm[128]; QtClass c = {};
    if (!obj_class(view, nm, sizeof nm, &c) || !c.ok) return false;
    int id = find_method(c.metaobj, "Send");
    if (id < 0) return false;
    // Send 在派生类 mmui::ChatInputView 自身的方法表内，直接走 qt_static_metacall 按本类下标分发
    uint64_t smc = rd64(c.metaobj + 24);
    qt_metacall_fn fn = (qt_metacall_fn)(smc ? smc : c.qt_metacall);
    if (!fn) return false;
    int32_t a = action;
    void *args[2] = {NULL, &a};
    fn((void *)view, 0, id, args);
    return true;
}

// ═══════════════════════════ 运行时影子虚表 Hook（抓包） ═══════════════════════════
struct CapRow {
    time_t ts;
    int call;
    int id;
    uint64_t self;
    uint64_t state200;
    int32_t arg0;
    char cls[64];
    char method[64];
};
static CapRow g_cap[32];
static int g_capn = 0;
static pthread_mutex_t g_cap_mu = PTHREAD_MUTEX_INITIALIZER;
static qt_metacall_fn g_orig_metacall = NULL;
static uint64_t g_hook_mo = 0;

static void method_name_by_id(uint64_t mo, int want_id, char *out, int n) {
    out[0] = 0;
    int base = 0;
    for (int g = 0; g < 16 && mo; g++) {
        uint64_t data = rd64(mo + 16), sdata = rd64(mo + 8);
        if (data && in_img(data) && sdata && in_img(sdata)) {
            int count = (int)rd32(data + 16);
            uint32_t mdoff = rd32(data + 20) * 4;
            if (count > 0 && count < 8192) {
                if (want_id >= base && want_id < base + count) {
                    const char *nm = meta_string(sdata, rd32(data + mdoff + (uint64_t)(want_id - base) * 20));
                    if (nm) { snprintf(out, (size_t)n, "%s", nm); free((void *)nm); }
                    return;
                }
                base += count;
            }
        }
        mo = rd64(mo);
    }
}

static int hooked_qt_metacall(void *self, int call, int id, void **args) {
    if (call == 0) {
        CapRow r = {};
        r.ts = time(NULL);
        r.call = call;
        r.id = id;
        r.self = (uint64_t)self;
        r.state200 = rd64((uint64_t)self + 0x200);
        r.arg0 = (args && args[1]) ? *(int32_t *)args[1] : 0;
        snprintf(r.cls, sizeof r.cls, "mmui::ChatInputView");
        if (g_hook_mo) method_name_by_id(g_hook_mo, id, r.method, sizeof r.method);
        pthread_mutex_lock(&g_cap_mu);
        g_cap[g_capn % 32] = r;
        g_capn++;
        pthread_mutex_unlock(&g_cap_mu);
    }
    return g_orig_metacall ? g_orig_metacall(self, call, id, args) : -1;
}

static bool install_view_hook(uint64_t view, char *err, int errn) {
    if (!view) { snprintf(err, (size_t)errn, "no view"); return false; }
    if (g_hook_view == view && g_shadow_vt_buf && rd64(view) == (uint64_t)(g_shadow_vt_buf + 2)) {
        return true;
    }
    char nm[128]; QtClass c = {};
    if (!obj_class(view, nm, sizeof nm, &c) || !c.ok) {
        snprintf(err, (size_t)errn, "obj_class failed");
        return false;
    }
    uint64_t vt = rd64(view);
    if (!vt || !in_rodata(vt)) {
        snprintf(err, (size_t)errn, "vptr not in rodata");
        return false;
    }
    uint64_t *buf = (uint64_t *)calloc(64, sizeof(uint64_t));
    if (!buf) { snprintf(err, (size_t)errn, "oom"); return false; }
    if (!rd(vt - 16, buf, 64 * sizeof(uint64_t))) {
        free(buf);
        snprintf(err, (size_t)errn, "read vtable failed");
        return false;
    }
    int mc_idx = c.mo_idx + 2;
    g_orig_metacall = (qt_metacall_fn)buf[2 + mc_idx];
    g_orig_vt = vt;
    g_hook_mo = c.metaobj;
    buf[2 + mc_idx] = (uint64_t)hooked_qt_metacall;
    g_shadow_vt_buf = buf;
    g_hook_view = view;
    *(uint64_t *)view = (uint64_t)(buf + 2);
    return true;
}

// ═══════════════════════════ AppKit 兜底 ═══════════════════════════
static NSWindow *main_win(void) {
    // 优先 QNSWindow（Qt 的窗口），避免选到 TUINSWindow / NSStatusBarWindow
    NSWindow *best = nil;
    double bestA = 0;
    for (NSWindow *w in [NSApp windows]) {
        const char *cn = object_getClassName((id)w);
        if (!cn || !strncmp(cn, "NSStatusBar", 11)) continue;
        NSRect f = w.frame;
        double a = f.size.width * f.size.height;
        double bonus = (cn && !strncmp(cn, "QNS", 3)) ? 1e9 : 0;   // Qt 窗口直接胜出
        if (f.size.width > 200 && a + bonus > bestA) { best = w; bestA = a + bonus; }
    }
    return best ?: [NSApp keyWindow];
}

static void post_key(CGKeyCode code, NSEventModifierFlags flags, NSString *chars) {
    NSWindow *w = [NSApp keyWindow] ?: main_win();
    NSInteger win = w ? w.windowNumber : 0;
    NSEvent *(^mk)(NSEventType) = ^NSEvent *(NSEventType t) {
        return [NSEvent keyEventWithType:t location:NSZeroPoint modifierFlags:flags
                               timestamp:NSProcessInfo.processInfo.systemUptime
                            windowNumber:win context:nil characters:chars
           charactersIgnoringModifiers:chars isARepeat:NO keyCode:code];
    };
    [NSApp postEvent:mk(NSEventTypeKeyDown) atStart:NO];
    [NSApp postEvent:mk(NSEventTypeKeyUp) atStart:NO];
}

static void bring_up(void) {
    if (!NSApp.isActive) {
        if (@available(macOS 10.15, *)) {
            NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
            cfg.activates = YES;
            [[NSWorkspace sharedWorkspace] openApplicationAtURL:NSBundle.mainBundle.bundleURL
                                                  configuration:cfg
                                              completionHandler:nil];
        } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            [NSRunningApplication.currentApplication
                activateWithOptions:NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps];
#pragma clang diagnostic pop
        }
    }
    NSWindow *w = main_win();
    if (w) [w makeKeyAndOrderFront:nil];
}

static NSString *keyboard_send(NSString *to, NSString *body) {
    bring_up();
    usleep(400 * 1000);
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    if (to.length) {
        [pb clearContents]; [pb setString:to forType:NSPasteboardTypeString];
        usleep(150 * 1000);
        post_key(0x03, NSEventModifierFlagCommand, @"f");
        usleep(600 * 1000);
        post_key(0x09, NSEventModifierFlagCommand, @"v");
        usleep(900 * 1000);
        post_key(0x24, 0, @"\r");
        usleep(1100 * 1000);
    }
    [pb clearContents]; [pb setString:body forType:NSPasteboardTypeString];
    usleep(150 * 1000);
    post_key(0x09, NSEventModifierFlagCommand, @"v");
    usleep(400 * 1000);
    post_key(0x24, 0, @"\r");
    usleep(400 * 1000);
    return [NSString stringWithFormat:@"ok chars=%lu via=key active=%d",
            (unsigned long)body.length, (int)NSApp.isActive];
}

// ═══════════════════════════ 迷你 JSON ═══════════════════════════
static const char *json_find(const char *js, const char *key) {
    char pat[64];
    snprintf(pat, sizeof pat, "\"%s\"", key);
    const char *p = strstr(js, pat);
    if (!p) return NULL;
    p += strlen(pat);
    while (*p == ' ' || *p == '\t') p++;
    if (*p != ':') return NULL;
    p++;
    while (*p == ' ' || *p == '\t') p++;
    return p;
}

static bool jstr(const char *js, const char *key, char *out, int n) {
    const char *p = json_find(js, key);
    if (!p) return false;
    if (*p != '"') return false;
    p++;
    int i = 0;
    while (*p && *p != '"' && i < n - 1) {
        if (*p == '\\' && p[1]) {
            p++;
            switch (*p) {
                case 'n': out[i++] = '\n'; break;
                case 't': out[i++] = '\t'; break;
                case 'r': out[i++] = '\r'; break;
                case 'b': out[i++] = '\b'; break;
                case 'f': out[i++] = '\f'; break;
                case 'u': {
                    unsigned cp = 0;
                    if (sscanf(p + 1, "%4x", &cp) == 1) {
                        if (cp < 0x80) out[i++] = (char)cp;
                        else if (cp < 0x800) { out[i++] = (char)(0xC0 | (cp >> 6)); out[i++] = (char)(0x80 | (cp & 0x3F)); }
                        else { out[i++] = (char)(0xE0 | (cp >> 12)); out[i++] = (char)(0x80 | ((cp >> 6) & 0x3F)); out[i++] = (char)(0x80 | (cp & 0x3F)); }
                        p += 4;
                    }
                    break;
                }
                default: out[i++] = *p;
            }
            p++;
        } else out[i++] = *p++;
    }
    out[i] = 0;
    return true;
}

static bool jint(const char *js, const char *key, int *out) {
    const char *p = json_find(js, key);
    if (!p) return false;
    if (*p == '"') { *out = atoi(p + 1); return true; }
    *out = atoi(p);
    return true;
}

static void jesc(const char *s, char *out, int n) {
    int i = 0;
    for (; *s && i < n - 8; s++) {
        unsigned char c = (unsigned char)*s;
        if (c == '"' || c == '\\') { out[i++] = '\\'; out[i++] = (char)c; }
        else if (c == '\n') { out[i++] = '\\'; out[i++] = 'n'; }
        else if (c == '\r') { out[i++] = '\\'; out[i++] = 'r'; }
        else if (c == '\t') { out[i++] = '\\'; out[i++] = 't'; }
        else if (c < 0x20) { i += snprintf(out + i, n - i, "\\u%04x", c); }
        else out[i++] = (char)c;
    }
    out[i] = 0;
}

// ═══════════════════════════ 日志环形缓冲 ═══════════════════════════
struct LogRow { time_t ts; char op[16]; int ok, code, ms; };
static LogRow g_log[32];
static int g_logn;

static void logrow(const char *op, int ok, int code, int ms) {
    LogRow &r = g_log[g_logn % 32];
    r.ts = time(NULL); snprintf(r.op, sizeof r.op, "%s", op);
    r.ok = ok; r.code = code; r.ms = ms;
    g_logn++;
}

// ═══════════════════════════ 主线程投递 ═══════════════════════════
static bool on_main(void (^blk)(void)) {
    __block bool done = false;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool { blk(); }
        done = true;
        dispatch_semaphore_signal(sem);
    });
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 15ull * NSEC_PER_SEC)) != 0)
        return false;
    return done;
}

// ═══════════════════════════ 操作分发 ═══════════════════════════
static int op_status(char *data, int n) {
    SendChainInfo sc = resolve_send_chain();
    CoreSendInfo cc = resolve_core_chain();
    CgiEngineInfo ce = resolve_cgi_engine();
#ifndef WXAGENT_CLI
    CoreHandlesDiag ch = cc.ok ? core_probe_or_send(cc, NULL, NULL, false) : CoreHandlesDiag{};
#endif
    // 默认仅检查核心非 UI 通路状态；不再主动触发 UI 树扫描（UI 方案保留供 via=slot 显式调用）
    int ready = (g_view && g_input) ? 1 : 0;
    snprintf(g_cls_out, sizeof g_cls_out, "%s", g_input_class);
    return snprintf(data, n,
        "{\"core_ok\":%s,\"core_live\":%s,\"cgi_ok\":%s,\"send_msg_svc\":%llu,"
        "\"send_text\":%llu,\"co_send_text\":%llu,\"send_cgi_core\":%llu,"
        "\"metaobject\":%llu,\"vtable\":%llu,\"qt_static_metacall\":%llu,"
        "\"send_impl\":%llu,\"send_builder\":%llu,\"send_id\":%d,"
        "\"view\":%llu,\"input\":%llu,\"hooked\":%s,"
        "\"object_ready\":%s,\"input_class\":\"%s\",\"active\":%s,\"windows\":%lu,"
        "\"err\":\"%s\"}",
        cc.ok ? "true" : "false",
#ifndef WXAGENT_CLI
        ch.ok ? "true" : "false",
#else
        "false",
#endif
        ce.ok ? "true" : "false",
#ifndef WXAGENT_CLI
        (unsigned long long)ch.send_msg_svc,
#else
        0ULL,
#endif
        (unsigned long long)cc.send_text, (unsigned long long)cc.co_send_text,
        (unsigned long long)ce.send_cgi_core,
        (unsigned long long)sc.metaobj, (unsigned long long)sc.vtable,
        (unsigned long long)sc.qt_static_metacall,
        (unsigned long long)sc.send_impl, (unsigned long long)sc.send_builder, sc.send_id,
        (unsigned long long)g_view, (unsigned long long)g_input,
        g_hook_view ? "true" : "false",
        ready ? "true" : "false", g_cls_out,
        NSApp.isActive ? "true" : "false", (unsigned long)NSApp.windows.count,
        g_last_err);
}

struct StrBox { char s[256]; };

static int op_resolve(char *data, int n) {
    SendChainInfo sc = resolve_send_chain();
    CoreSendInfo cc = resolve_core_chain();
    CgiEngineInfo ce = resolve_cgi_engine();
    NewsyncHookInfo ni = resolve_newsync_hook();
#ifndef WXAGENT_CLI
    CoreHandlesDiag ch = cc.ok ? core_probe_or_send(cc, NULL, NULL, false) : CoreHandlesDiag{};
    uint64_t self_uin = query_self_uin();
    std::string self_wxid_s = ch.ok ? query_self_wxid() : "";
    char self_wxid_esc[256] = {0};
    jesc(self_wxid_s.c_str(), self_wxid_esc, sizeof self_wxid_esc);
#endif
    int ready = (g_view && g_input) ? 1 : 0;
    snprintf(g_cls_out, sizeof g_cls_out, "%s", g_input_class);
    return snprintf(data, n,
        "{\"ok\":%s,\"slide\":\"0x%llx\",\"build\":\"%s\","
        "\"core_ok\":%s,\"cgi_ok\":%s,\"newsync_hook_ok\":%s,"
#ifndef WXAGENT_CLI
        "\"sync_hooked\":%s,\"sync_enabled\":%s,\"sync_seq\":%llu,"
#endif
        "\"newsync_cmdid\":%llu,\"newsync_task_vt\":\"0x%llx\",\"newsync_buf2resp\":\"0x%llx\","
        "\"co_send_text\":\"0x%llx\",\"send_text\":\"0x%llx\","
        "\"send_cgi_core\":\"0x%llx\",\"cgi_task_init\":\"0x%llx\",\"get_device_id\":\"0x%llx\","
        "\"get_account_ctx\":\"0x%llx\",\"get_service_hub\":\"0x%llx\",\"get_send_msg_svc\":\"0x%llx\","
#ifndef WXAGENT_CLI
        "\"core_live\":%s,\"self_uin\":%llu,\"self_wxid\":\"%s\",\"account_ctx\":\"0x%llx\",\"service_hub\":\"0x%llx\",\"send_msg_svc\":\"0x%llx\",\"core_err\":\"%s\","
#endif
        "\"metaobject\":\"0x%llx\",\"vtable\":\"0x%llx\",\"qt_metacall\":\"0x%llx\","
        "\"qt_static_metacall\":\"0x%llx\",\"send_id\":%d,"
        "\"send_case\":\"0x%llx\",\"send_impl\":\"0x%llx\",\"send_builder\":\"0x%llx\","
        "\"object_ready\":%s,\"view\":\"0x%llx\",\"input\":\"0x%llx\",\"input_class\":\"%s\"}",
        (cc.ok && ce.ok) ? "true" : "false", (unsigned long long)g_slide, g_build,
        cc.ok ? "true" : "false", ce.ok ? "true" : "false", ni.ok ? "true" : "false",
#ifndef WXAGENT_CLI
        g_sync_hook_installed.load() ? "true" : "false",
        g_sync_hook_enabled.load() ? "true" : "false",
        (unsigned long long)g_sync_seq,
#endif
        (unsigned long long)ni.cmdid, (unsigned long long)ni.task_vt, (unsigned long long)ni.buf2resp,
        (unsigned long long)cc.co_send_text, (unsigned long long)cc.send_text,
        (unsigned long long)ce.send_cgi_core, (unsigned long long)ce.cgi_task_init,
        (unsigned long long)ce.get_device_id,
        (unsigned long long)cc.get_account_ctx, (unsigned long long)cc.get_service_hub,
        (unsigned long long)cc.get_send_msg_svc,
#ifndef WXAGENT_CLI
        ch.ok ? "true" : "false", (unsigned long long)self_uin, self_wxid_esc, (unsigned long long)ch.account_ctx,
        (unsigned long long)ch.service_hub, (unsigned long long)ch.send_msg_svc, ch.err,
#endif
        (unsigned long long)sc.metaobj, (unsigned long long)sc.vtable,
        (unsigned long long)sc.qt_metacall, (unsigned long long)sc.qt_static_metacall,
        sc.send_id, (unsigned long long)sc.send_case,
        (unsigned long long)sc.send_impl, (unsigned long long)sc.send_builder,
        ready ? "true" : "false", (unsigned long long)g_view, (unsigned long long)g_input,
        g_cls_out);
}

static int op_hook(char *data, int n, int *code) {
    __block bool hok = false;
    __block StrBox err = {};
    on_main(^{
        if (locate(true)) {
            hok = install_view_hook(g_view, err.s, sizeof err.s);
        } else {
            snprintf(err.s, sizeof err.s, "%s", g_last_err);
        }
    });
    *code = hok ? 0 : 2;
    return snprintf(data, n, "{\"hooked\":%s,\"view\":\"0x%llx\",\"orig_vt\":\"0x%llx\",\"err\":\"%s\"}",
                    hok ? "true" : "false", (unsigned long long)g_hook_view,
                    (unsigned long long)g_orig_vt, err.s);
}

static int op_capture(char *data, int n) {
    pthread_mutex_lock(&g_cap_mu);
    int cnt = g_capn < 32 ? g_capn : 32;
    int k = snprintf(data, (size_t)n, "{\"hooked\":%s,\"total\":%d,\"events\":[",
                     g_hook_view ? "true" : "false", g_capn);
    for (int i = 0; i < cnt && k < n - 240; i++) {
        CapRow &r = g_cap[(g_capn - cnt + i) % 32];
        k += snprintf(data + k, (size_t)(n - k),
                      "%s{\"t\":%ld,\"call\":%d,\"id\":%d,\"method\":\"%s\","
                      "\"self\":\"0x%llx\",\"state200\":\"0x%llx\",\"arg0\":%d}",
                      i ? "," : "", (long)r.ts, r.call, r.id, r.method,
                      (unsigned long long)r.self, (unsigned long long)r.state200, r.arg0);
    }
    pthread_mutex_unlock(&g_cap_mu);
    k += snprintf(data + k, (size_t)(n - k), "]}");
    return k;
}

static void pump_ms(int ms) {
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                             beforeDate:[NSDate dateWithTimeIntervalSinceNow:(double)ms / 1000.0]];
}

static void open_chat_by_search(NSString *to) {
    bring_up();
    pump_ms(300);
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    [pb clearContents]; [pb setString:to forType:NSPasteboardTypeString];
    pump_ms(120);
    post_key(0x03, NSEventModifierFlagCommand, @"f");
    pump_ms(500);
    post_key(0x09, NSEventModifierFlagCommand, @"v");
    pump_ms(700);
    post_key(0x24, 0, @"\r");
    pump_ms(700);
}

static int op_send(const char *js, char *data, int n, int *code) {
    char text[32768] = {0}, chat[512] = {0}, wxid[512] = {0}, via[32] = "core";
    int action = 0, dry = 0, sw = 0;
    if (!jstr(js, "text", text, sizeof text) || !text[0]) { *code = 1; return snprintf(data, n, "{\"error\":\"empty text\"}"); }
    jstr(js, "chat", chat, sizeof chat);
    jstr(js, "wxid", wxid, sizeof wxid);
    jstr(js, "via", via, sizeof via);
    jint(js, "action", &action);
    if (jint(js, "dry", &dry) && dry) { }
    const char *dryp = json_find(js, "dry");
    if (dryp && !strncmp(dryp, "true", 4)) dry = 1;
    const char *swp = json_find(js, "switch_chat");
    if (swp && (!strncmp(swp, "true", 4) || *swp == '1')) sw = 1;

    NSString *body = [NSString stringWithUTF8String:text];
    NSString *to = chat[0] ? [NSString stringWithUTF8String:chat] : nil;
    const char *core_to = wxid[0] ? wxid : chat;
    bool need_ui = (!strcmp(via, "slot") || !strcmp(via, "key") || !strcmp(via, "auto"));

    if (dry) {
        CoreSendInfo cc = resolve_core_chain();
#ifndef WXAGENT_CLI
        CoreHandlesDiag ch = cc.ok ? core_probe_or_send(cc, NULL, NULL, false) : CoreHandlesDiag{};
#endif
        SendChainInfo sc = need_ui ? resolve_send_chain() : SendChainInfo{};
        __block int ok = 0;
        if (need_ui) {
            on_main(^{ ok = locate(true) ? 1 : 0; snprintf(g_cls_out, sizeof g_cls_out, "%s", g_input_class); });
        }
#ifndef WXAGENT_CLI
        *code = (ch.ok || (need_ui && ok)) ? 0 : 2;
        return snprintf(data, n,
            "{\"via\":\"dry\",\"core_ok\":%s,\"core_live\":%s,"
            "\"send_msg_svc\":\"0x%llx\",\"co_send_text\":\"0x%llx\",\"send_text\":\"0x%llx\","
            "\"located\":%s,\"view\":\"0x%llx\",\"input\":\"0x%llx\","
            "\"input_class\":\"%s\",\"send_impl\":\"0x%llx\",\"send_id\":%d}",
            cc.ok ? "true" : "false", ch.ok ? "true" : "false",
            (unsigned long long)ch.send_msg_svc, (unsigned long long)cc.co_send_text,
            (unsigned long long)cc.send_text,
            ok ? "true" : "false",
            (unsigned long long)g_view, (unsigned long long)g_input,
            g_cls_out, (unsigned long long)sc.send_impl, sc.send_id);
#else
        *code = (cc.ok || ok) ? 0 : 2;
        return snprintf(data, n,
            "{\"via\":\"dry\",\"core_ok\":%s,\"located\":%s,\"view\":\"0x%llx\",\"input\":\"0x%llx\","
            "\"input_class\":\"%s\",\"send_impl\":\"0x%llx\",\"send_id\":%d}",
            cc.ok ? "true" : "false", ok ? "true" : "false",
            (unsigned long long)g_view, (unsigned long long)g_input,
            g_cls_out, (unsigned long long)sc.send_impl, sc.send_id);
#endif
    }

#ifndef WXAGENT_CLI
    // 路线 CGI：direct SendCgiCore newsendmsg (522) — 或 via=core 失败时自动回落
    if (!strcmp(via, "cgi")) {
        if (!core_to || !core_to[0]) {
            *code = 1;
            return snprintf(data, n, "{\"via\":\"cgi\",\"error\":\"missing wxid/chat\"}");
        }
        uint64_t mid = 0, nmid = 0; uint32_t cts = 0;
        RawCgiResult cr = wx_send_text_cgi(core_to, text, &mid, &nmid, &cts);
        if (cr.ok) {
            *code = 0;
            char esc_to[256] = {0};
            jesc(core_to, esc_to, sizeof esc_to);
            return snprintf(data, n,
                "{\"via\":\"cgi\",\"task_id\":%u,\"wxid\":\"%s\",\"msg_id\":%llu,"
                "\"new_msg_id\":%llu,\"create_time\":%u,\"ret\":0}",
                cr.task_id, esc_to, (unsigned long long)mid, (unsigned long long)nmid, cts);
        }
        return fmt_cgi_result(cr, data, n, code);
    }

    // 路线 K：非 UI 底层 Core SendText 直发（不切窗口；若 CoSendTextMessage 返 0 则自动走 NewSendMsg CGI）
    bool want_core = !strcmp(via, "core");
    bool try_core = want_core || (!strcmp(via, "auto") && (wxid[0] || looks_like_wxid(chat)));
    char core_err[128] = {0};
    if (try_core) {
        CoreSendInfo cc = resolve_core_chain();
        CoreHandlesDiag ch = core_probe_or_send(cc, core_to, text, true);
        if (ch.ok) {
            *code = 0;
            char esc_to[256] = {0};
            jesc(core_to ?: "", esc_to, sizeof esc_to);
            return snprintf(data, n,
                "{\"via\":\"core\",\"local_id\":%lld,\"wxid\":\"%s\",\"send_msg_svc\":\"0x%llx\"}",
                (long long)ch.local_id, esc_to, (unsigned long long)ch.send_msg_svc);
        }
        if (core_to && core_to[0] && looks_like_wxid(core_to)) {
            uint64_t mid = 0, nmid = 0; uint32_t cts = 0;
            RawCgiResult cr = wx_send_text_cgi(core_to, text, &mid, &nmid, &cts);
            if (cr.ok) {
                *code = 0;
                char esc_to[256] = {0};
                jesc(core_to, esc_to, sizeof esc_to);
                return snprintf(data, n,
                    "{\"via\":\"core->cgi\",\"task_id\":%u,\"wxid\":\"%s\",\"msg_id\":%llu,"
                    "\"new_msg_id\":%llu,\"create_time\":%u,\"ret\":0}",
                    cr.task_id, esc_to, (unsigned long long)mid, (unsigned long long)nmid, cts);
            }
        }
        snprintf(core_err, sizeof core_err, "%s", ch.err);
        if (want_core) {
            *code = 4;
            char esc_e[256] = {0};
            jesc(core_err, esc_e, sizeof esc_e);
            return snprintf(data, n, "{\"via\":\"core\",\"error\":\"%s\",\"local_id\":%lld}",
                            esc_e, (long long)ch.local_id);
        }
    }
#endif

    // 路线 A：进程内槽调用（支持 switch_chat 先用搜索切会话再走 Qt 槽）
    if (strcmp(via, "key") != 0) {
        __block int ok = 0, filled = 0, cleared = 0;
        __block int32_t act = action;
        __block uint64_t inp = 0, view = 0;
        __block bool located = false;
        on_main(^{
            if (sw && to.length) open_chat_by_search(to);
            located = locate(sw != 0);
            if (located) {
                inp = g_input; view = g_view;
                snprintf(g_cls_out, sizeof g_cls_out, "%s", g_input_class);
                filled = set_text(inp, body.UTF8String) ? 1 : 0;
                if (filled) { usleep(120 * 1000); ok = trigger_send(view, act) ? 1 : 0; }
                if (ok) { usleep(250 * 1000); cleared = -1; }
            }
        });

        if (ok) {
            *code = 0;
            return snprintf(data, n,
                "{\"via\":\"slot\",\"chars\":%d,\"input_class\":\"%s\",\"view\":\"0x%llx\",\"cleared\":%s}",
                (int)body.length, g_cls_out, (unsigned long long)view, cleared ? "true" : "false");
        }
        if (!strcmp(via, "slot") || !to) {
            *code = located ? 4 : 2;
            return snprintf(data, n, "{\"via\":\"slot\",\"error\":\"%s\"}", g_last_err);
        }
    }

    // 路线 B：键盘（需要 chat）
    if (!to) {
        *code = 2;
        return snprintf(data, n, "{\"via\":\"key\",\"error\":\"missing chat\"}");
    }
    __block NSString *res = nil;
    on_main(^{ res = keyboard_send(to, body); });
    *code = 0;
    char esc[512] = {0};
    jesc(res.UTF8String ?: "", esc, sizeof esc);
    return snprintf(data, n, "{\"via\":\"key\",\"detail\":\"%s\"}", esc);
}

static int op_key(const char *js, char *data, int n, int *code) {
    int kc = 0x24, flags = 0;
    jint(js, "code", &kc); jint(js, "flags", &flags);
    NSString *ch = (kc == 0x03) ? @"f" : (kc == 0x09 ? @"v" : @"\r");
    on_main(^{ bring_up(); post_key((CGKeyCode)kc, (NSEventModifierFlags)flags, ch); });
    *code = 0;
    return snprintf(data, n, "{\"posted\":%d}", kc);
}

static int op_tree(char *data, int n) {
    __block int wrote = 0;
    on_main(^{
        locate(false);
        if (!g_view) return;
        char nm[128] = {0};
        obj_class(g_view, nm, sizeof nm, NULL);
        wrote = snprintf(data, n, "{\"view\":\"%s\",\"input\":\"%s\"}", nm, g_input_class);
    });
    return wrote ? wrote : snprintf(data, n, "{\"view\":null}");
}

static int op_log(char *data, int n) {
    int k = snprintf(data, n, "{\"rows\":[");
    int cnt = g_logn < 32 ? g_logn : 32;
    for (int i = 0; i < cnt && k < n - 80; i++) {
        LogRow &r = g_log[(g_logn - cnt + i) % 32];
        k += snprintf(data + k, n - k, "%s{\"t\":%ld,\"op\":\"%s\",\"ok\":%d,\"code\":%d,\"ms\":%d}",
                      i ? "," : "", (long)r.ts, r.op, r.ok, r.code, r.ms);
    }
    k += snprintf(data + k, n - k, "]}");
    return k;
}

static uint64_t jaddr(const char *line, const char *key, uint64_t def) {
    char pat[64]; snprintf(pat, sizeof pat, "\"%s\"", key);
    const char *p = strstr(line, pat);
    if (!p) return def;
    p = strchr(p + strlen(pat), ':');
    if (!p) return def;
    p++;
    while (*p == ' ' || *p == '"') p++;
    if (*p == '0' && (p[1] == 'x' || p[1] == 'X')) return strtoull(p, NULL, 16);
    return (uint64_t)strtod(p, NULL);
}

static bool jnum(const char *js, const char *key, double *out) {
    char pat[64];
    snprintf(pat, sizeof pat, "\"%s\"", key);
    const char *p = strstr(js, pat);
    if (!p) return false;
    p = strchr(p + strlen(pat), ':');
    if (!p) return false;
    char *end = NULL;
    double v = strtod(p + 1, &end);
    if (end == p + 1) return false;
    *out = v;
    return true;
}


// ═══════════════════════════ Qt 对象图（从 AppKit 借道） ═══════════════════════════
// QObject: vptr(0) d_ptr(8)；QObjectPrivate: vptr(0) q_ptr(8) parent(16) children(24)
// 微信实测 QObjectList::Data: int32 ref(0) alloc(4) begin(8) end(12) array(16)
static int qt_children(uint64_t obj, uint64_t *out, int max) {
    uint64_t dp = rd64(obj + 8);
    if (!dp || rd64(dp + 8) != obj) return -1;          // d_ptr->q_ptr 必须回指
    uint64_t d = rd64(dp + 24);
    if (!d) return 0;
    uint32_t alloc32 = rd32(d + 4);
    int32_t beg32 = (int32_t)rd32(d + 8), end32 = (int32_t)rd32(d + 12);
    if (alloc32 > 0 && alloc32 <= 4096 && beg32 >= 0 && end32 >= beg32 && (uint32_t)end32 <= alloc32) {
        int n = 0;
        for (int32_t i = beg32; i < end32 && n < max; i++) {
            uint64_t p = rd64(d + 16 + (uint64_t)i * 8);
            if (p) out[n++] = p;
        }
        return n;
    }
    static const int cand[2][3] = {{16, 24, 32}, {24, 32, 40}};
    for (int k = 0; k < 2; k++) {
        int64_t begin = (int64_t)rd64(d + cand[k][0]), end = (int64_t)rd64(d + cand[k][1]);
        if (begin < 0 || end < begin || end - begin > max) continue;
        int n = 0;
        for (int64_t i = begin; i < end && n < max; i++) {
            uint64_t p = rd64(d + (uint64_t)cand[k][2] + (uint64_t)i * 8);
            if (p) out[n++] = p;
        }
        if (n > 0) return n;
    }
    return 0;
}

static int qt_dump(uint64_t obj, int depth, int maxdepth, char *out, int n, int *used) {
    char cls[128];
    const char *nm = obj_class(obj, cls, sizeof cls, NULL);
    int lines = 0;
    if (*used + 200 < n)
        *used += snprintf(out + *used, (size_t)(n - *used), "%*s%s @0x%llx\n",
                          depth * 2, "", nm ? cls : "?", (unsigned long long)obj);
    lines++;
    if (depth >= maxdepth) return lines;
    uint64_t kids[512];
    int k = qt_children(obj, kids, 512);
    if (k <= 0) return lines;
    for (int i = 0; i < k && lines < 2000; i++) lines += qt_dump(kids[i], depth + 1, maxdepth, out, n, used);
    return lines;
}

static bool looks_qobject(uint64_t v);   // 实现在 collect_qobjects 之前

static int qt_roots(uint64_t *out, int max) {
    int n = 0;
    for (NSWindow *w in [NSApp windows]) {
        id objs[2] = { w, w.contentView };
        for (int oi = 0; oi < 2; oi++) {
            id o = objs[oi];
            if (!o) continue;
            for (Class c = object_getClass(o); c; c = class_getSuperclass(c)) {
                unsigned int cnt = 0;
                Ivar *ivs = class_copyIvarList(c, &cnt);
                for (unsigned int i = 0; ivs && i < cnt; i++) {
                    ptrdiff_t off = ivar_getOffset(ivs[i]);
                    if (off % 8) continue;
                    uint64_t p = *(uint64_t *)((uint8_t *)(__bridge void *)o + off);
                    if (!p || !looks_qobject(p)) continue;
                    int dup = 0;
                    for (int j = 0; j < n; j++) if (out[j] == p) dup = 1;
                    if (!dup && n < max) out[n++] = p;
                }
                if (ivs) free(ivs);
            }
        }
    }
    return n;
}

// vt → (类名, metaobject 运行态地址)，带 64 项缓存（堆里同一个 vtable 会出现几十万次）
static struct { uint64_t vt, mo; char cls[120]; } g_vtl[64];
static int g_vtln = 0;

static uint64_t vt_lookup(uint64_t vt, char *buf, int sz) {
    for (int i = 0; i < g_vtln; i++)
        if (g_vtl[i].vt == vt) {
            if (buf) snprintf(buf, (size_t)sz, "%s", g_vtl[i].cls);
            return g_vtl[i].mo;
        }
    static char tmp[120];
    const char *nm = vt_class(vt, tmp, sizeof tmp);
    uint64_t mo = 0;
    if (nm) {
        for (int i = 0; i <= 10 && !mo; i++) {
            uint64_t fn = rd64(vt + (uint64_t)i * 8);
            if (!fn || !in_text(fn)) continue;
            uint64_t m = decode_adrp(fn);
            if (m && in_rodata(m)) {
                char b2[120];
                const char *n2 = class_name_of(m, b2, sizeof b2);
                if (n2 && !strcmp(n2, nm)) mo = m;
            }
        }
    }
    if (g_vtln < 64) {
        g_vtl[g_vtln].vt = vt; g_vtl[g_vtln].mo = mo;
        snprintf(g_vtl[g_vtln].cls, sizeof g_vtl[g_vtln].cls, "%s", nm ? nm : "");
        g_vtln++;
    }
    if (buf) snprintf(buf, (size_t)sz, "%s", nm ? nm : "");
    return nm ? mo : 0;
}

// ═══════════════ vtable 直方图：直接在堆里统计真实的 vptr → 类名 ═══════════════
#define VTOP_MAX 4096
static struct { uint64_t vt; int n; } g_vtop[VTOP_MAX];
static int g_vtopn = 0;

static void vtop_add(uint64_t vt) {
    for (int i = 0; i < g_vtopn; i++) if (g_vtop[i].vt == vt) { g_vtop[i].n++; return; }
    if (g_vtopn < VTOP_MAX) { g_vtop[g_vtopn].vt = vt; g_vtop[g_vtopn].n = 1; g_vtopn++; }
}


// 给一个 vtable 地址，按 Itanium ABI 逐个虚表槽试解出 Qt 类名（metaObject 未必在 +16）
static bool plausible_class(const char *nm) {
    if (!nm || strlen(nm) < 2 || strlen(nm) > 120) return false;
    if (!isalpha((unsigned char)nm[0])) return false;
    for (const char *p = nm; *p; p++) {
        unsigned char ch = (unsigned char)*p;
        if (!(isalnum(ch) || ch == '_' || ch == ':' || ch == '<' || ch == '>' || ch == '~' || ch == ' ')) return false;
    }
    return nm[0] == 'Q' || strstr(nm, "::") != NULL || strstr(nm, "mmui") != NULL;
}

static const char *vt_class(uint64_t vt, char *buf, int sz) {
    for (int i = 0; i <= 10; i++) {
        uint64_t fn = rd64(vt + (uint64_t)i * 8);
        if (!fn || !in_text(fn)) continue;
        uint64_t mo = decode_adrp(fn);
        if (!mo || !in_rodata(mo)) continue;
        const char *nm = class_name_of(mo, buf, sz);
        if (nm && plausible_class(nm)) return nm;
    }
    return NULL;
}

static void vtop_scan(void) {
    g_vtopn = 0;
    mach_vm_address_t addr = 0;
    int regions = 0;
    const size_t CH0 = 4 << 20, CHMIN = 64 << 10;
    uint8_t *buf = (uint8_t *)malloc(CH0);
    if (!buf) return;
    while (regions < 20000) {
        mach_vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t on = MACH_PORT_NULL;
        if (mach_vm_region(g_task, &addr, &size, VM_REGION_BASIC_INFO_64,
                           (vm_region_info_t)&info, &cnt, &on) != KERN_SUCCESS) break;
        if (on != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), on);
        regions++;
        if (!size) break;
        if ((info.protection & VM_PROT_WRITE) && !(info.protection & VM_PROT_EXECUTE)) {
            mach_vm_address_t a = addr, end = addr + size;
            size_t CH = CH0;
            while (a < end) {
                size_t n = (size_t)((end - a) < (mach_vm_address_t)CH ? (end - a) : (mach_vm_address_t)CH);
                if (!raw_live_read(a, buf, n)) { if (CH > CHMIN) { CH /= 2; continue; } a += CHMIN; continue; }
                for (size_t o = 0; o + 8 <= n; o += 8) {
                    uint64_t v = *(uint64_t *)(buf + o);
                    if (v && in_dc(v)) vtop_add(v);
                }
                a += n;
                if (CH < CH0) CH *= 2;
            }
        }
        addr += size;
    }
    free(buf);
}



// 判断地址是否是"合法的 ObjC 对象"：isa 必须命中已注册类表。
// 之前直接 object_getClass(garbage) 会把微信打崩两次（SIGSEGV），这里先做只读校验。
static bool is_objc_ptr(uint64_t addr) {
    if (!addr || (addr & 7)) return false;
    uint64_t isa = rd64(addr);
    if (!isa) return false;
    static Class *list = NULL;
    static int cnt = 0;
    if (!list) {
        int n = objc_getClassList(NULL, 0);
        if (n <= 0) return false;
        list = (Class *)malloc(sizeof(Class) * (size_t)n);
        if (!list) return false;
        cnt = objc_getClassList(list, n);
    }
    // arm64e: isa 带 PAC/TBI 高位，先按原值比，再按去高位比
    uint64_t cand[4] = { isa, isa & 0x0000000FFFFFFFFFull, isa & 0x00FFFFFFFFFFFFFFull, isa & 0xFFFFFFFFFFFull };
    for (int i = 0; i < cnt; i++)
        for (int k = 0; k < 4; k++)
            if ((uint64_t)list[i] == cand[k]) return true;
    return false;
}

// NSView 的 ivar 清单 + 指针值，用来找 Qt 的 QWindow 入口
static void op_ivars(char *out, int n) {
    NSWindow *w = main_win();
    id cv = (id)w.contentView;
    size_t used = 0;
    used += snprintf(out, (size_t)n, "{\"win\":\"%s\",\"cv\":\"%s\",\"ivars\":[",
                     object_getClassName((id)w), cv ? object_getClassName(cv) : "");
    int first = 1;
    for (Class c = object_getClass(cv); c; c = class_getSuperclass(c)) {
        unsigned int cnt = 0;
        Ivar *ivs = class_copyIvarList(c, &cnt);
        for (unsigned int i = 0; ivs && i < cnt; i++) {
            const char *nm = ivar_getName(ivs[i]);
            ptrdiff_t off = ivar_getOffset(ivs[i]);
            uint64_t v = (cv && off % 8 == 0) ? *(uint64_t *)((uint8_t *)(__bridge void *)cv + off) : 0;
            char cls[128] = "";
            const char *qc = v ? obj_class(v, cls, sizeof cls, NULL) : NULL;
            if (used + 256 < (size_t)n)
                used += snprintf(out + used, (size_t)n - used,
                                 "%s{\"cls\":\"%s\",\"ivar\":\"%s\",\"off\":%lld,\"val\":\"0x%llx\",\"qt\":\"%s\"}",
                                 first ? "" : ",", class_getName(c), nm ? nm : "", (long long)off,
                                 (unsigned long long)v, qc ? qc : "");
            first = 0;
        }
        if (ivs) free(ivs);
    }
    used += snprintf(out + used, (size_t)n - used, "]}");
}


// 任意 ObjC 对象：类名 + ivar 清单 + 指针值（顺带标出能解出的 Qt 类）
static void op_nsdump(uint64_t addr, char *out, int n) {
    if (!is_objc_ptr(addr)) { snprintf(out, (size_t)n, "{\"err\":\"not an objc object\"}"); return; }
    id o = (__bridge id)(void *)addr;
    size_t used = 0;
    used += snprintf(out, (size_t)n, "{\"cls\":\"%s\",\"ivars\":[", object_getClassName(o));
    int first = 1;
    for (Class c = object_getClass(o); c; c = class_getSuperclass(c)) {
        unsigned int cnt = 0;
        Ivar *ivs = class_copyIvarList(c, &cnt);
        for (unsigned int i = 0; ivs && i < cnt; i++) {
            ptrdiff_t off = ivar_getOffset(ivs[i]);
            if (off % 8) continue;
            uint64_t v = *(uint64_t *)((uint8_t *)(__bridge void *)o + off);
            char cls[128] = "";
            const char *qc = v ? obj_class(v, cls, sizeof cls, NULL) : NULL;
            if (used + 256 < (size_t)n)
                used += snprintf(out + used, (size_t)n - used,
                                 "%s{\"cls\":\"%s\",\"ivar\":\"%s\",\"off\":%lld,\"val\":\"0x%llx\",\"qt\":\"%s\"}",
                                 first ? "" : ",", class_getName(c), ivar_getName(ivs[i]), (long long)off,
                                 (unsigned long long)v, qc ? qc : "");
            first = 0;
        }
        if (ivs) free(ivs);
    }
    used += snprintf(out + used, (size_t)n - used, "]}");
}


// ═══════════ 从 AppKit 对象反推 Qt 对象：collect_qobjects ═══════════
static bool looks_qobject(uint64_t v) {
    if (!v || (v & 7)) return false;
    uint64_t vt = rd64(v);
    if (!vt || !in_rodata(vt)) return false;
    char b[120];
    return vt_lookup(vt, b, sizeof b) != 0;
}

static int push_uniq(uint64_t *out, int n, int max, uint64_t v) {
    for (int i = 0; i < n; i++) if (out[i] == v) return n;
    if (n < max) out[n++] = v;
    return n;
}

// 扫一个 ObjC 对象的 ivar（含一层：ivar 指向的 ObjC 对象的 ivar），收集像 QObject 的指针
static int collect_qobjects(id o, uint64_t *out, int n, int max, int depth) {
    if (!o || depth > 2) return n;
    for (Class c = object_getClass(o); c; c = class_getSuperclass(c)) {
        unsigned int cnt = 0;
        Ivar *ivs = class_copyIvarList(c, &cnt);
        for (unsigned int i = 0; ivs && i < cnt; i++) {
            ptrdiff_t off = ivar_getOffset(ivs[i]);
            if (off % 8) continue;
            uint64_t v = *(uint64_t *)((uint8_t *)(__bridge void *)o + off);
            if (!v || (v & 7)) continue;
            if (looks_qobject(v)) { n = push_uniq(out, n, max, v); continue; }
            if (depth < 2 && is_objc_ptr(v)) n = collect_qobjects((__bridge id)(void *)v, out, n, max, depth + 1);
        }
        if (ivs) free(ivs);
    }
    return n;
}

static void op_qtroot(char *out, int n) {
    uint64_t roots[64];
    int nr = 0;
    nr = collect_qobjects(NSApp, roots, nr, 64, 0);
    if (NSApp.delegate) nr = collect_qobjects(NSApp.delegate, roots, nr, 64, 0);
    for (NSWindow *w in [NSApp windows]) {
        nr = collect_qobjects(w, roots, nr, 64, 0);
        NSView *cv = w.contentView;
        if (cv) nr = collect_qobjects(cv, roots, nr, 64, 0);
        for (NSView *v in cv.subviews) nr = collect_qobjects(v, roots, nr, 64, 0);
    }
    size_t used = 0;
    used += snprintf(out, (size_t)n, "{\"roots\":[");
    for (int i = 0; i < nr && used + 200 < (size_t)n; i++) {
        char cls[120] = "?";
        uint64_t vt = rd64(roots[i]);
        vt_lookup(vt, cls, sizeof cls);
        used += snprintf(out + used, (size_t)n - used, "%s{\"addr\":\"0x%llx\",\"cls\":\"%s\"}",
                         i ? "," : "", (unsigned long long)roots[i], cls);
    }
    used += snprintf(out + used, (size_t)n - used, "],\"count\":%d}", nr);
}

// 从一个 QObject 出发按 QObject::children 递归打印
static int qwalk_lines(uint64_t obj, int depth, int maxdepth, char *out, int n, int *used) {
    char cls[120] = "?";
    uint64_t vt = rd64(obj);
    if (!vt_lookup(vt, cls, sizeof cls)) snprintf(cls, sizeof cls, "?");
    int lines = 0;
    if (*used + 220 < n)
        *used += snprintf(out + *used, (size_t)(n - *used), "%*s%s @0x%llx\n",
                          depth * 2, "", cls, (unsigned long long)obj);
    lines++;
    if (depth >= maxdepth || lines > 4000) return lines;
    uint64_t kids[512];
    int k = qt_children(obj, kids, 512);
    for (int i = 0; i < k && k > 0; i++) lines += qwalk_lines(kids[i], depth + 1, maxdepth, out, n, used);
    return lines;
}

static void op_qwalk(uint64_t addr, int depth, char *out, int n) {
    size_t used = 0;
    int lines = 0;
    used += snprintf(out, (size_t)n, "{\"tree\":\"");
    lines = qwalk_lines(addr, 0, depth, out, n, (int *)&used);
    if (used + 24 < (size_t)n) used += snprintf(out + used, (size_t)n - used, "\",\"lines\":%d}", lines);
}

static void handle(const char *line, char *out, int outn) {
    char id[64] = {0}, op[32] = {0};
    jstr(line, "id", id, sizeof id);
    if (!jstr(line, "op", op, sizeof op)) {
        snprintf(out, outn, "{\"id\":\"%s\",\"ok\":false,\"code\":1,\"data\":{\"error\":\"no op\"}}\n", id);
        return;
    }
    struct timespec t0; clock_gettime(CLOCK_MONOTONIC, &t0);
    int code = 0;
    const int dn = 512 * 1024;
    char *data = (char *)calloc(1, (size_t)dn);
    int ok = 1;

    if (!strcmp(op, "ping")) {
        snprintf(data, (size_t)dn,
                 "{\"pid\":%d,\"version\":\"%s\",\"build\":\"%s\",\"active\":%s,\"windows\":%lu}",
                 getpid(),
                 (const char *)[[[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] description] UTF8String] ?: "?",
                 (const char *)[[[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] description] UTF8String] ?: "?",
                 NSApp.isActive ? "true" : "false", (unsigned long)NSApp.windows.count);
    } else if (!strcmp(op, "status")) {
        op_status(data, (size_t)dn);
    } else if (!strcmp(op, "resolve")) {
        op_resolve(data, (size_t)dn);
    } else if (!strcmp(op, "hook")) {
        op_hook(data, (size_t)dn, &code);
        ok = (code == 0);
    } else if (!strcmp(op, "capture")) {
        op_capture(data, (size_t)dn);
    } else if (!strcmp(op, "locate")) {
        int force = 1;
        __block int okk = 0;
        on_main(^{ okk = locate(force != 0) ? 1 : 0; });
        ok = okk; code = ok ? 0 : 2;
        snprintf(data, (size_t)dn, "{\"located\":%s,\"err\":\"%s\"}", ok ? "true" : "false", g_last_err);
    } else if (!strcmp(op, "diag")) {
        QtClass v = find_class_known("mmui::ChatInputView");
        QtClass f = find_class_known("mmui::ChatInputField");
        snprintf(data, (size_t)dn,
                 "{\"slide\":\"0x%llx\",\"build\":\"%s\","
                 "\"view\":{\"ok\":%s,\"mo\":\"0x%llx\",\"vt\":\"0x%llx\",\"mc\":\"0x%llx\"},"
                 "\"field\":{\"ok\":%s,\"mo\":\"0x%llx\",\"vt\":\"0x%llx\",\"mc\":\"0x%llx\"},"
                 "\"sdata\":\"0x%llx\"}",
                 (unsigned long long)g_slide, g_build,
                 v.ok ? "true" : "false", (unsigned long long)v.metaobj,
                 (unsigned long long)v.vtable, (unsigned long long)v.qt_metacall,
                 f.ok ? "true" : "false", (unsigned long long)f.metaobj,
                 (unsigned long long)f.vtable, (unsigned long long)f.qt_metacall,
                 (unsigned long long)rd64(v.metaobj + 8));
    } else if (!strcmp(op, "focus")) {
        __block int done = 0;
        on_main(^{
            NSWindow *w = main_win();
            if (!w) return;
            [NSApp activateIgnoringOtherApps:YES];
            [w makeKeyAndOrderFront:nil];
            done = 1;
        });
        snprintf(data, (size_t)dn, "{\"focused\":%s}", done ? "true" : "false");
        ok = done; code = done ? 0 : 3;
    } else if (!strcmp(op, "qinfo")) {
        // 一个 QObject 的类名 / 父对象 / 子对象清单（按 d_ptr 布局：q_ptr@8 parent@16 children@24）
        uint64_t o = jaddr(line, "addr", 0);
        char c0[120] = {0}, pc[120] = {0};
        uint64_t vt = rd64(o), dp = rd64(o + 8);
        if (vt) vt_lookup(vt, c0, sizeof c0);
        uint64_t par = dp ? rd64(dp + 16) : 0;
        if (par) { uint64_t pvt = rd64(par); if (pvt) vt_lookup(pvt, pc, sizeof pc); }
        char kids[2048]; size_t ku = 0;
        ku += snprintf(kids + ku, sizeof kids - ku, "[");
        uint64_t kid_arr[64];
        int kc2 = qt_children(o, kid_arr, 64);
        int kn = 0;
        for (int i = 0; i < kc2 && kn < 24; i++) {
            uint64_t p = kid_arr[i];
            char kc[120] = {0};
            uint64_t kvt = rd64(p);
            if (kvt) vt_lookup(kvt, kc, sizeof kc);
            ku += snprintf(kids + ku, sizeof kids - ku, "%s{\"addr\":\"0x%llx\",\"cls\":\"%s\"}",
                           kn ? "," : "", (unsigned long long)p, kc);
            kn++;
        }
        ku += snprintf(kids + ku, sizeof kids - ku, "]");
        char out[4096];
        snprintf(out, sizeof out, "{\"addr\":\"0x%llx\",\"cls\":\"%s\",\"dp\":\"0x%llx\",\"parent\":\"0x%llx\",\"pcls\":\"%s\",\"kids\":%s,\"nk\":%d}",
                 (unsigned long long)o, c0, (unsigned long long)dp, (unsigned long long)par, pc, kids, kn);
        snprintf(data, (size_t)dn, "%s", out);
    } else if (!strcmp(op, "settext")) {
        uint64_t w = jaddr(line, "addr", 0);
        char text[2048] = {0}; jstr(line, "text", text, sizeof text);
        NSString *nsText = [NSString stringWithUTF8String:text] ?: @"";
        __block int sok = 0;
        on_main(^{ sok = set_text(w, nsText.UTF8String) ? 1 : 0; });
        snprintf(data, (size_t)dn, "{\"addr\":\"0x%llx\",\"set\":%d,\"chars\":%d}", (unsigned long long)w, sok, (int)strlen(text));
    } else if (!strcmp(op, "sendonly")) {
        // 直接对给定地址调 Send（空输入是安全空转）；dry=1 只回报 obj+0x200 的形态供判断
        uint64_t view = jaddr(line, "view", 0);
        double dd = 0; jnum(line, "dry", &dd); int dry = (int)dd;
        double dan = 0; jnum(line, "action", &dan); int action = (int)dan;
        __block uint64_t st = 0;
        __block int st_ok = 0, sent = -1;
        __block StrBox sc = {};
        on_main(^{
            st = rd64(view + 0x200);
            st_ok = (st && in_img(rd64(st))) ? 1 : 0;
            if (st_ok) { uint64_t svt = rd64(st); if (svt) vt_lookup(svt, sc.s, sizeof sc.s); }
            if (!dry) sent = trigger_send(view, action) ? 1 : 0;
        });
        snprintf(data, (size_t)dn,
                 "{\"view\":\"0x%llx\",\"state_200\":\"0x%llx\",\"state_ok\":%d,\"state_cls\":\"%s\",\"sent\":%d,\"action\":%d}",
                 (unsigned long long)view, (unsigned long long)st, st_ok, sc.s, sent, action);
    } else if (!strcmp(op, "kids")) {
        // 在 d_ptr 偏移 off 处按 QList 布局试解，回传前 8 个元素类名
        uint64_t o = jaddr(line, "addr", 0);
        double dof = 0; jnum(line, "off", &dof); int off = (int)dof;
        uint64_t dp = rd64(o + 8);
        char kb[1024]; size_t ku = 0; ku += snprintf(kb + ku, sizeof kb - ku, "[");
        int kn = 0;
        uint64_t d = dp ? rd64(dp + (uint64_t)off) : 0;
        if (d && in_img(d)) {
            int64_t beg = (int64_t)rd64(d + 16), e2 = (int64_t)rd64(d + 24);
            if (beg >= 0 && e2 >= beg && e2 - beg < 4096) {
                for (int64_t i = beg; i < e2 && kn < 8; i++) {
                    uint64_t p = rd64(d + 32 + (uint64_t)i * 8);
                    if (!p) continue;
                    char kc[120] = {0}; uint64_t kv = rd64(p);
                    if (kv) vt_lookup(kv, kc, sizeof kc);
                    ku += snprintf(kb + ku, sizeof kb - ku, "%s{\"a\":\"0x%llx\",\"c\":\"%s\"}", kn ? "," : "", (unsigned long long)p, kc);
                    kn++;
                }
            }
        }
        ku += snprintf(kb + ku, sizeof kb - ku, "]");
        snprintf(data, (size_t)dn, "{\"addr\":\"0x%llx\",\"off\":%d,\"dp\":\"0x%llx\",\"list\":\"0x%llx\",\"kids\":%s,\"n\":%d}",
                 (unsigned long long)o, off, (unsigned long long)dp, (unsigned long long)(dp ? rd64(dp + (uint64_t)off) : 0), kb, kn);
    } else if (!strcmp(op, "sendat")) {
        // 对指定 ChatInputView 地址：找 QTextEdit 子对象 → setPlainText → Send
        uint64_t view = jaddr(line, "view", 0);
        double dd = 0; jnum(line, "dry", &dd); int dry = (int)dd;
        double dan = 0; jnum(line, "action", &dan); int action = (int)dan;
        char text[2048] = {0}; jstr(line, "text", text, sizeof text);
        NSString *nsText = [NSString stringWithUTF8String:text] ?: @"";
        __block StrBox vc = {};
        __block uint64_t child = 0;
        __block int typed = -1, sent = -1;
        on_main(^{
            uint64_t vvt = rd64(view); if (vvt) vt_lookup(vvt, vc.s, sizeof vc.s);
            child = find_child(view, "QTextEdit", 4, NULL, 0);
            if (!child) child = find_child(view, "ChatInputField", 4, NULL, 0);
            if (!dry && child) {
                typed = set_text(child, nsText.UTF8String) ? 1 : 0;
                usleep(120000);
                sent = trigger_send(view, action) ? 1 : 0;
            }
        });
        snprintf(data, (size_t)dn,
                 "{\"view\":\"0x%llx\",\"vcls\":\"%s\",\"child\":\"0x%llx\",\"typed\":%d,\"sent\":%d,\"action\":%d,\"chars\":%d}",
                 (unsigned long long)view, vc.s, (unsigned long long)child, typed, sent, action, (int)strlen(text));
    } else if (!strcmp(op, "qobjs")) {
        // 枚举进程里所有"真 QObject"（[0]=rodata 里的 vptr，[8]=d_ptr，d_ptr->q_ptr==self），按类名过滤
        char sub[96] = {0}; jstr(line, "name", sub, sizeof sub);
        double dm = 0; jnum(line, "max", &dm); int maxn = dm > 0 ? (int)dm : 24;
        static uint8_t sb[64 << 10];
        uint64_t lo = (uint64_t)sb, hi = lo + sizeof sb;
        char out[6144]; size_t used = 0;
        used += snprintf(out + used, sizeof out - used, "{\"name\":\"%s\",\"objs\":[", sub);
        mach_vm_address_t a = 0; int guard = 0, nn = 0, seen = 0;
        while (guard++ < 20000 && nn < maxn) {
            mach_vm_size_t size = 0; vm_region_basic_info_data_64_t info;
            mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64; mach_port_t on = MACH_PORT_NULL;
            if (mach_vm_region(g_task, &a, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &cnt, &on) != KERN_SUCCESS) break;
            if (on != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), on);
            if (!size) break;
            if (a <= hi && a + size >= lo) { a += size; continue; }
            if ((info.protection & VM_PROT_WRITE) && !(info.protection & VM_PROT_EXECUTE) &&
                a >= 0x100000000ull && a < 0x800000000000ull) {
                mach_vm_address_t p = a, end = a + size;
                while (p < end && nn < maxn) {
                    size_t n = (size_t)((end - p) < (mach_vm_address_t)sizeof sb ? (end - p) : (mach_vm_address_t)sizeof sb);
                    memset(sb, 0, sizeof sb);
                    if (!raw_live_read(p, sb, n)) { p += n; continue; }
                    for (size_t o = 0; o + 8 <= n && nn < maxn; o += 8) {
                        uint64_t obj = p + o, vt = *(uint64_t *)(sb + o);
                        if (!vt || (vt & 7) || !in_rodata(vt)) continue;
                        uint64_t dp = *((uint64_t *)(sb + o) + 1);
                        if (!dp || (dp & 7)) continue;
                        if (rd64(dp + 8) != obj) continue;          // 真 QObject
                        char cls[120] = {0};
                        if (!vt_lookup(vt, cls, sizeof cls) || !cls[0]) continue;
                        if (sub[0] && !strstr(cls, sub)) continue;
                        seen++;
                        used += snprintf(out + used, sizeof out - used, "%s{\"addr\":\"0x%llx\",\"cls\":\"%s\"}",
                                         nn ? "," : "", (unsigned long long)obj, cls);
                        nn++;
                    }
                    p += n;
                }
            }
            a += size;
        }
        used += snprintf(out + used, sizeof out - used, "],\"n\":%d}", nn);
        snprintf(data, (size_t)dn, "%s", out);
    } else if (!strcmp(op, "probe_obj")) {
        // 用栈缓冲扫描（不留堆缓冲，避免扫到自己的副本），命中 vt 后立刻校验 QObject 布局
        double dv = 0; jnum(line, "vt", &dv); uint64_t vt = (uint64_t)dv;
        char out[4096]; size_t used = 0;
        used += snprintf(out + used, sizeof out - used, "{\"vt\":\"0x%llx\",\"hits\":[", (unsigned long long)vt);
        static uint8_t sbuf[64 << 10];
        uint64_t stk_lo = (uint64_t)sbuf, stk_hi = stk_lo + sizeof sbuf;
        mach_vm_address_t a = 0; int guard = 0, nh = 0, cand = 0;
        while (guard++ < 20000 && nh < 6) {
            mach_vm_size_t size = 0; vm_region_basic_info_data_64_t info;
            mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64; mach_port_t on = MACH_PORT_NULL;
            if (mach_vm_region(g_task, &a, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &cnt, &on) != KERN_SUCCESS) break;
            if (on != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), on);
            if (!size) break;
            if (a <= stk_hi && a + size >= stk_lo) { a += size; continue; }
            if ((info.protection & VM_PROT_WRITE) && !(info.protection & VM_PROT_EXECUTE) &&
                a >= 0x100000000ull && a < 0x800000000000ull) {
                mach_vm_address_t p = a, end = a + size;
                while (p < end && nh < 6) {
                    size_t n = (size_t)((end - p) < (mach_vm_address_t)sizeof sbuf ? (end - p) : (mach_vm_address_t)sizeof sbuf);
                    memset(sbuf, 0, sizeof sbuf);                 // 失败/短读时不能留上一块的残字节
                    if (!raw_live_read(p, sbuf, n)) { p += n; continue; }
                    for (size_t o = 0; o + 8 <= n && nh < 6; o += 8) {
                        if (*(uint64_t *)(sbuf + o) != vt) continue;
                        uint64_t obj = p + o, v0 = rd64(obj), dp = rd64(obj + 8);
                        if (v0 != vt) continue;
                        cand++;
                        int q8 = 0, q0 = 0, q16 = 0;
                        if (dp) { q8 = rd64(dp + 8) == obj; q0 = rd64(dp) == obj; q16 = rd64(dp + 16) == obj; }
                        used += snprintf(out + used, sizeof out - used,
                                         "%s{\"addr\":\"0x%llx\",\"dp\":\"0x%llx\",\"q8\":%d,\"q0\":%d,\"q16\":%d,\"w2\":\"0x%llx\"}",
                                         nh ? "," : "", (unsigned long long)obj, (unsigned long long)dp, q8, q0, q16,
                                         (unsigned long long)rd64(obj + 16));
                        nh++;
                    }
                    p += n;
                }
            }
            a += size;
        }
        used += snprintf(out + used, sizeof out - used, "],\"n\":%d,\"cand\":%d}", nh, cand);
        snprintf(data, (size_t)dn, "%s", out);
    } else if (!strcmp(op, "autosend")) {
        // 一次扫描内完成：找 ChatInputView 实例 → 校验 QObject 布局 → setPlainText → Send
        double dv = 0; jnum(line, "vt", &dv);
        uint64_t vt = (uint64_t)dv;
        double dd = 0; jnum(line, "dry", &dd); int dry = (int)dd;
        double da = 0; jnum(line, "action", &da); int action = (int)da;
        char text[2048] = {0}; jstr(line, "text", text, sizeof text);
        static struct { uint64_t a, b; } r2[4096]; int nr2 = 0;
        { mach_vm_address_t q = 0; int g2 = 0;
          while (g2++ < 20000 && nr2 < 4096) {
              mach_vm_size_t sz = 0; vm_region_basic_info_data_64_t in2;
              mach_msg_type_number_t c2 = VM_REGION_BASIC_INFO_COUNT_64; mach_port_t o2 = MACH_PORT_NULL;
              if (mach_vm_region(g_task, &q, &sz, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&in2, &c2, &o2) != KERN_SUCCESS) break;
              if (o2 != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), o2);
              if (!sz) break;
              if ((in2.protection & VM_PROT_WRITE) && !(in2.protection & VM_PROT_EXECUTE)) { r2[nr2].a = q; r2[nr2].b = q + sz; nr2++; }
              q += sz;
          } }
        size_t CH2 = 4 << 20, CHM2 = 64 << 10;
        uint8_t *b2 = (uint8_t *)malloc(CH2);
        note_scratch(b2, CH2);
        mach_vm_address_t p2 = 0; int g3 = 0, found = 0; char cls2[120] = {0};
        uint64_t objFound = 0;
        while (b2 && g3++ < 20000 && !found) {
            mach_vm_size_t sz = 0; vm_region_basic_info_data_64_t in2;
            mach_msg_type_number_t c2 = VM_REGION_BASIC_INFO_COUNT_64; mach_port_t o2 = MACH_PORT_NULL;
            if (mach_vm_region(g_task, &p2, &sz, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&in2, &c2, &o2) != KERN_SUCCESS) break;
            if (o2 != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), o2);
            if (!sz) break;
            if (is_self_region(p2, sz)) { p2 += sz; continue; }
            if ((in2.protection & VM_PROT_WRITE) && !(in2.protection & VM_PROT_EXECUTE)) {
                mach_vm_address_t a2 = p2, e2 = p2 + sz; size_t ch2 = CH2;
                while (a2 < e2 && !found) {
                    size_t n2 = (size_t)((e2 - a2) < (mach_vm_address_t)ch2 ? (e2 - a2) : (mach_vm_address_t)ch2);
                    if (!raw_live_read(a2, b2, n2)) { if (ch2 > CHM2) { ch2 /= 2; continue; } a2 += CHM2; continue; }
                    for (size_t o3 = 0; o3 + 8 <= n2; o3 += 8) {
                        if (*(uint64_t *)(b2 + o3) != vt) continue;
                        uint64_t obj = a2 + o3;
                        uint64_t v0 = rd64(obj), dp = rd64(obj + 8);
                        if (v0 != vt || !dp) continue;
                        int inw = 0;
                        for (int i = 0; i < nr2; i++) if (dp >= r2[i].a && dp < r2[i].b) { inw = 1; break; }
                        if (!inw || rd64(dp + 8) != obj) continue;      // q_ptr 必须回指
                        objFound = obj; found = 1; break;
                    }
                    a2 += n2; if (ch2 < CH2) ch2 *= 2;
                }
            }
            p2 += sz;
        }
        if (b2) free(b2);
        if (!found) { snprintf(data, (size_t)dn, "{\"found\":false,\"vt\":\"0x%llx\"}", (unsigned long long)vt); }
        else {
            obj_class(objFound, cls2, sizeof cls2, NULL);
            char childInfo[160] = {0};
            int sent = -1, typed = -1;
            if (!dry) {
                uint64_t child = find_child(objFound, "QTextEdit", 0, NULL, 0);
                if (!child) child = find_child(objFound, "Input", 0, NULL, 0);
                if (!child) child = find_child(objFound, "Edit", 0, NULL, 0);
                if (child) {
                    snprintf(childInfo, sizeof childInfo, "0x%llx", (unsigned long long)child);
                    typed = set_text(child, text) ? 1 : 0;
                    usleep(80000);
                    sent = trigger_send(objFound, action) ? 1 : 0;
                }
            }
            snprintf(data, (size_t)dn,
                     "{\"found\":true,\"obj\":\"0x%llx\",\"cls\":\"%s\",\"child\":\"%s\",\"typed\":%d,\"sent\":%d,\"action\":%d,\"chars\":%d}",
                     (unsigned long long)objFound, cls2, childInfo, typed, sent, action, (int)strlen(text));
        }
    } else if (!strcmp(op, "vfind")) {
        // 按"类名包含子串"找活对象：堆里每个字 X，若 X 指向可写区且 rd64(X) 在只读段并能解出类名
        char sub[96] = {0};
        jstr(line, "name", sub, sizeof sub);
        static struct { uint64_t a, b; } rng[4096];
        int nr = 0;
        { mach_vm_address_t a = 0; int guard = 0;
          while (guard++ < 20000 && nr < 4096) {
              mach_vm_size_t size = 0; vm_region_basic_info_data_64_t info;
              mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64; mach_port_t on = MACH_PORT_NULL;
              if (mach_vm_region(g_task, &a, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &cnt, &on) != KERN_SUCCESS) break;
              if (on != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), on);
              if (!size) break;
              if ((info.protection & VM_PROT_WRITE) && !(info.protection & VM_PROT_EXECUTE)) { rng[nr].a = a; rng[nr].b = a + size; nr++; }
              a += size;
          } }
        size_t CH = 4 << 20, CHMIN = 64 << 10;
        uint8_t *buf = (uint8_t *)malloc(CH);
        note_scratch(buf, CH);
        mach_vm_address_t a = 0; int guard = 0, nh = 0;
        char out[4096]; size_t used = 0;
        used += snprintf(out + used, sizeof out - used, "{\"name\":\"%s\",\"hits\":[", sub);
        while (buf && guard++ < 20000 && nh < 8) {
            mach_vm_size_t size = 0; vm_region_basic_info_data_64_t info;
            mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64; mach_port_t on = MACH_PORT_NULL;
            if (mach_vm_region(g_task, &a, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &cnt, &on) != KERN_SUCCESS) break;
            if (on != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), on);
            if (!size) break;
            if (is_self_region(a, size)) { a += size; continue; }
            if ((info.protection & VM_PROT_WRITE) && !(info.protection & VM_PROT_EXECUTE)) {
                mach_vm_address_t p = a, end = a + size; size_t ch = CH;
                while (p < end && nh < 8) {
                    size_t n = (size_t)((end - p) < (mach_vm_address_t)ch ? (end - p) : (mach_vm_address_t)ch);
                    if (!raw_live_read(p, buf, n)) { if (ch > CHMIN) { ch /= 2; continue; } p += CHMIN; continue; }
                    for (size_t o = 0; o + 8 <= n && nh < 8; o += 8) {
                        uint64_t x = *(uint64_t *)(buf + o);
                        if (x < 0x100000000ull || (x & 7)) continue;
                        int inw = 0;
                        for (int i = 0; i < nr; i++) if (x >= rng[i].a && x < rng[i].b) { inw = 1; break; }
                        if (!inw) continue;
                        uint64_t vt = rd64(x);
                        if (!vt || !in_rodata(vt)) continue;
                        char cls[120] = {0};
                        if (!vt_lookup(vt, cls, sizeof cls)) continue;
                        if (sub[0] && !strstr(cls, sub)) continue;
                        used += snprintf(out + used, sizeof out - used,
                                         "%s{\"addr\":\"0x%llx\",\"cls\":\"%s\",\"at\":\"0x%llx\",\"w1\":\"0x%llx\"}",
                                         nh ? "," : "", (unsigned long long)x, cls,
                                         (unsigned long long)(p + o), (unsigned long long)rd64(x + 8));
                        nh++;
                    }
                    p += n; if (ch < CH) ch *= 2;
                }
            }
            a += size;
        }
        if (buf) free(buf);
        used += snprintf(out + used, sizeof out - used, "],\"n\":%d}", nh);
        snprintf(data, (size_t)dn, "%s", out);
    } else if (!strcmp(op, "findq")) {
        // 精确找某个 8 字节值（通常是 vtable 指针）在可写内存里的出现位置，并回读上下文
        double dv = 0; jnum(line, "vt", &dv);
        uint64_t want = (uint64_t)dv;
        if (!want) { snprintf(data, (size_t)dn, "{\"err\":\"vt required\"}"); }
        else {
            char out[4096]; size_t used = 0;
            used += snprintf(out + used, sizeof out - used, "{\"vt\":\"0x%llx\",\"hits\":[",
                             (unsigned long long)want);
            int nh = 0; size_t CH = 4 << 20, CHMIN = 64 << 10;
            uint8_t *buf = (uint8_t *)malloc(CH);
            note_scratch(buf, CH);
            mach_vm_address_t addr = 0;
            int regions = 0;
            while (buf && regions++ < 20000 && nh < 8) {
                mach_vm_size_t size = 0;
                vm_region_basic_info_data_64_t info;
                mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
                mach_port_t on = MACH_PORT_NULL;
                if (mach_vm_region(g_task, &addr, &size, VM_REGION_BASIC_INFO_64,
                                   (vm_region_info_t)&info, &cnt, &on) != KERN_SUCCESS) break;
                if (on != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), on);
                if (!size) break;
                if (is_self_region(addr, size)) { addr += size; continue; }
                if ((info.protection & VM_PROT_WRITE) && !(info.protection & VM_PROT_EXECUTE)) {
                    mach_vm_address_t a = addr, end = addr + size;
                    size_t ch = CH;
                    while (a < end && nh < 8) {
                        size_t n = (size_t)((end - a) < (mach_vm_address_t)ch ? (end - a) : (mach_vm_address_t)ch);
                        if (!raw_live_read(a, buf, n)) { if (ch > CHMIN) { ch /= 2; continue; } a += CHMIN; continue; }
                        for (size_t o = 0; o + 8 <= n && nh < 8; o += 8) {
                            if (*(uint64_t *)(buf + o) != want) continue;
                            uint64_t obj = a + o;
                            used += snprintf(out + used, sizeof out - used,
                                             "%s{\"addr\":\"0x%llx\",\"w\":[\"0x%llx\",\"0x%llx\",\"0x%llx\",\"0x%llx\"]}",
                                             nh ? "," : "", (unsigned long long)obj,
                                             (unsigned long long)rd64(obj), (unsigned long long)rd64(obj + 8),
                                             (unsigned long long)rd64(obj + 16), (unsigned long long)rd64(obj + 24));
                            nh++;
                        }
                        a += n;
                        if (ch < CH) ch *= 2;
                    }
                }
                addr += size;
            }
            if (buf) free(buf);
            used += snprintf(out + used, sizeof out - used, "],\"n\":%d}", nh);
            snprintf(data, (size_t)dn, "%s", out);
        }
    } else if (!strcmp(op, "click2")) {
        double cx = 0, cy = 0;
        int mode = 0;
        jnum(line, "x", &cx); jnum(line, "y", &cy); jnum(line, "mode", (double *)0);
        { double m = 0; jnum(line, "mode", &m); mode = (int)m; }
        NSWindow *w = main_win();
        if (!w) { snprintf(data, (size_t)dn, "{\"err\":\"no window\"}"); }
        else {
            NSPoint p = NSMakePoint(cx, cy);                 // 窗口坐标（左下原点）
            NSTimeInterval t = [NSDate timeIntervalSinceReferenceDate];
            NSEvent *dn = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:p
                                             modifierFlags:0 timestamp:t windowNumber:w.windowNumber
                                                  context:nil eventNumber:0 clickCount:1 pressure:1.0];
            NSEvent *up = [NSEvent mouseEventWithType:NSEventTypeLeftMouseUp location:p
                                             modifierFlags:0 timestamp:t windowNumber:w.windowNumber
                                                  context:nil eventNumber:0 clickCount:1 pressure:0.0];
            if (mode == 1) {
                NSPoint sp = [w convertPointToScreen:p];
                CGEventRef cd = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDown, CGPointMake(sp.x + 0, (CGFloat)sp.y), kCGMouseButtonLeft);
                CGEventRef cu = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseUp, CGPointMake(sp.x, (CGFloat)sp.y), kCGMouseButtonLeft);
                CGEventPostToPid(getpid(), cd); usleep(30000); CGEventPostToPid(getpid(), cu);
                if (cd) CFRelease(cd); if (cu) CFRelease(cu);
            } else if (mode == 2) {
                [w sendEvent:dn]; usleep(20000); [w sendEvent:up];
            } else {
                [NSApp postEvent:dn atStart:NO]; usleep(20000); [NSApp postEvent:up atStart:NO];
            }
            usleep(700000);
            usleep(100000);
            NSWindow *mw = main_win();
            snprintf(data, (size_t)dn, "{\"clicked\":true,\"mode\":%d,\"key\":%s,\"num\":%ld}",
                     mode, (mw && mw.isKeyWindow) ? "true" : "false", (long)(mw ? mw.windowNumber : 0));
        }
    } else if (!strcmp(op, "activate")) {
        NSRunningApplication *me = [NSRunningApplication currentApplication];
        BOOL ok = [me activateWithOptions:NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps];
        usleep(300000);
        snprintf(data, (size_t)dn, "{\"activate\":%s,\"isActive\":%s,\"policy\":%ld}",
                 ok ? "true" : "false", [NSApp isActive] ? "true" : "false",
                 (long)[me activationPolicy]);
    } else if (!strcmp(op, "click")) {
        // 进程内投递真实 NSEvent（不是 CGEventPostToPid），Qt 会按普通鼠标事件处理。
        double cx = 0, cy = 0;
        if (!jnum(line, "x", &cx) || !jnum(line, "y", &cy)) { code = 1; ok = 0; snprintf(data, (size_t)dn, "{}"); }
        else {
            __block int done = 0;
            __block double hit_x = 0, hit_y = 0;
            on_main(^{
                NSWindow *w = main_win();
                if (!w) return;
                [NSApp activateIgnoringOtherApps:YES];
                [w makeKeyAndOrderFront:nil];
                NSPoint p = NSMakePoint(cx, cy);
                NSEvent *down = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:p
                                              modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
                                               windowNumber:w.windowNumber context:nil
                                              eventNumber:0 clickCount:1 pressure:1.0];
                NSEvent *up = [NSEvent mouseEventWithType:NSEventTypeLeftMouseUp location:p
                                            modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime + 0.02
                                             windowNumber:w.windowNumber context:nil
                                            eventNumber:0 clickCount:1 pressure:0.0];
                [w sendEvent:down];
                [w sendEvent:up];
                hit_x = cx; hit_y = cy; done = 1;
            });
            snprintf(data, (size_t)dn, "{\"clicked\":%s,\"x\":%.0f,\"y\":%.0f}",
                     done ? "true" : "false", hit_x, hit_y);
            ok = done; code = done ? 0 : 3;
        }
    } else if (!strcmp(op, "qtroot")) {
        op_qtroot(data, dn);
    } else if (!strcmp(op, "qwalk")) {
        double a = 0, d = 4;
        jnum(line, "addr", &a); jnum(line, "depth", &d);
        op_qwalk((uint64_t)a, (int)d, data, dn);
    } else if (!strcmp(op, "wins")) {
        char buf[4096]; size_t used = 0;
        used += snprintf(buf + used, sizeof buf - used, "{\"windows\":[");
        int n = 0;
        for (NSWindow *w in [NSApp windows]) {
            if (n++ >= 12) break;
            NSRect f = w.frame;
            const char *cls = object_getClassName(w);
            used += snprintf(buf + used, sizeof buf - used,
                             "%s{\"addr\":\"0x%llx\",\"n\":%ld,\"cls\":\"%s\",\"title\":\"%s\",\"vis\":%s,"
                             "\"x\":%.0f,\"y\":%.0f,\"w\":%.0f,\"h\":%.0f,\"lvl\":%ld}",
                             n > 1 ? "," : "", (unsigned long long)(uintptr_t)(__bridge void *)w,
                             (long)w.windowNumber, cls ?: "?",
                             w.title.UTF8String ?: "", w.isVisible ? "true" : "false",
                             f.origin.x, f.origin.y, f.size.width, f.size.height, (long)w.level);
        }
        snprintf(buf + used, sizeof buf - used, "],\"count\":%d}", n);
        snprintf(data, (size_t)dn, "%s", buf);
    } else if (!strcmp(op, "scan")) {
        static const char *defaults[] = {"mmui::ChatInputView", "mmui::ChatInputField",
                                         "QTextEdit", "QLineEdit", "mmui::ChatMessageView"};
        char req[512] = {0};
        const char *names[16];
        size_t nnames = 0;
        if (jstr(line, "class", req, sizeof req)) {
            char *save = NULL;
            for (char *t = strtok_r(req, ",", &save); t && nnames < 16; t = strtok_r(NULL, ",", &save))
                names[nnames++] = strdup(t);
        } else {
            for (size_t i = 0; i < sizeof defaults / sizeof *defaults; i++) names[nnames++] = defaults[i];
        }
        int regions = 0, n = 0, tot = 0;
        char buf[2048]; size_t used = 0;
        used += snprintf(buf + used, sizeof buf - used, "{\"classes\":[");
        for (size_t i = 0; i < nnames; i++) {
            QtClass c = find_class(names[i]);
            // 支持 "name@mo@vt"（十六进制偏移），便于不重编就试任意类
            const char *at1 = strchr(names[i], '@');
            if (at1) {
                char nm2[128] = {0};
                size_t l = (size_t)(at1 - names[i]);
                if (l >= sizeof nm2) l = sizeof nm2 - 1;
                memcpy(nm2, names[i], l);
                const char *at2 = strchr(at1 + 1, '@');
                uint64_t mo = strtoull(at1 + 1, NULL, 16);
                uint64_t vt = at2 ? strtoull(at2 + 1, NULL, 16) : 0;
                c.metaobj = mo; c.vtable = vt ? vt + g_slide : 0;   // metaobj 保持静态偏移，函数内部再加 slide
                c.qt_metacall = vt ? rd64(c.vtable + 32) : 0; c.mo_idx = 2;
                c.ok = mo != 0;
                snprintf((char *)names[i], 0, "%s", "");  // no-op 占位
                names[i] = strdup(nm2);
            }
            char nm[128] = {0};
            int cnt = -1, loose = 0;
            uint64_t first = 0;
            if (c.ok && c.vtable) {
                cnt = scan_instances(c.vtable, &first, &loose, &regions);
            } else if (c.ok && c.metaobj) {
                cnt = scan_objects_by_meta(c.metaobj, names[i], &first, &loose, &regions);
                tot += cnt;
            }
            used += snprintf(buf + used, sizeof buf - used,
                             "%s{\"name\":\"%s\",\"found\":%s,\"count\":%d,\"loose\":%d,"
                             "\"first\":\"0x%llx\",\"vt\":\"0x%llx\"}",
                             i ? "," : "", names[i], c.ok && c.vtable ? "true" : "false",
                             cnt, loose, (unsigned long long)first, (unsigned long long)c.vtable);
            (void)nm;
        }
        used += snprintf(buf + used, sizeof buf - used,
                         "],\"regions\":%d,\"total\":%d,"
                         "\"stats\":{\"bytes\":%llu,\"dc\":%llu,\"fast\":%llu,\"named\":%llu,\"cand\":%llu}}",
                         regions, tot, (unsigned long long)g_dbg_bytes,
                         (unsigned long long)g_dbg_dcwords, (unsigned long long)g_dbg_fails,
                         (unsigned long long)g_dbg_cand_name, (unsigned long long)g_dbg_cand);
        snprintf(data, (size_t)dn, "%s", buf);
    } else if (!strcmp(op, "hexscan")) {
        int reg = 0;
        int n = scan_hex_keys(&reg);
        size_t used = 0;
        used += snprintf(data + used, (size_t)dn - used > 0 ? (size_t)dn - used : 0,
                         "{\"n\":%d,\"regions\":%d,\"bytes\":%llu,\"keys\":[", n, reg,
                         (unsigned long long)g_hexbytes);
        for (int i = 0; i < n; i++)
            used += snprintf(data + used, used < (size_t)dn ? (size_t)dn - used : 0,
                             "%s\"%s\"", i ? "," : "", g_hexkeys[i]);
        if (used + 2 < (size_t)dn) { data[used++] = ']'; data[used++] = '}'; data[used] = 0; }
    } else if (!strcmp(op, "findbytes")) {
        char hexp[256] = {0};
        jstr(line, "hex", hexp, sizeof hexp);
        int win = 1024; double dw = 1024; if (jnum(line, "win", &dw)) win = (int)dw;
        uint8_t pat[128];
        int plen = hex2bin(hexp, pat, sizeof pat);
        int n = find_bytes(pat, plen, win);
        size_t used = 0;
        used += snprintf(data, (size_t)dn, "{\"n\":%d,\"plen\":%d,\"hits\":[", n, plen);
        for (int i = 0; i < n && used + 2100 < (size_t)dn; i++) {
            used += snprintf(data + used, (size_t)dn - used, "%s{\"addr\":\"0x%llx\",\"hex\":\"",
                             i ? "," : "", (unsigned long long)g_fb_addr[i]);
            for (int b = 0; b < win; b++)
                used += snprintf(data + used, (size_t)dn - used, "%02x", g_fb_win[i][b]);
            used += snprintf(data + used, (size_t)dn - used, "\"}");
        }
        used += snprintf(data + used, (size_t)dn - used, "]}");
    } else if (!strcmp(op, "read")) {
        char addrs[32] = {0};
        jstr(line, "addr", addrs, sizeof addrs);
        double dlen = 256; jnum(line, "len", &dlen);
        uint64_t a = strtoull(addrs, NULL, 0);
        int len = (int)dlen;
        if (len < 0) len = 0;
        if (len > 8192) len = 8192;
        uint8_t *tmp = (uint8_t *)malloc((size_t)len);
        mach_vm_size_t got = 0;
        kern_return_t kr = tmp ? mach_vm_read_overwrite(mach_task_self(), a, (mach_vm_size_t)len,
                                                       (mach_vm_address_t)tmp, &got) : 1;
        size_t used = 0;
        used += snprintf(data, (size_t)dn, "{\"addr\":\"0x%llx\",\"len\":%llu,\"kr\":%d,\"hex\":\"",
                         (unsigned long long)a, (unsigned long long)got, (int)kr);
        for (mach_vm_size_t i = 0; kr == 0 && i < got && used + 4 < (size_t)dn; i++)
            used += snprintf(data + used, (size_t)dn - used, "%02x", tmp[i]);
        if (used + 2 < (size_t)dn) { data[used++] = '"'; data[used++] = '}'; data[used] = 0; }
        free(tmp);
    } else if (!strcmp(op, "qtree")) {
        double dd = 4; jnum(line, "depth", &dd);
        uint64_t roots[32];
        int nr = qt_roots(roots, 32);
        size_t used = 0;
        int lines = 0;
        used += snprintf(data, (size_t)dn, "{\"roots\":%d,\"tree\":\"", nr);
        for (int i = 0; i < nr; i++) lines += qt_dump(roots[i], 0, (int)dd, data, dn, (int *)&used);
        if (used + 20 < (size_t)dn) used += snprintf(data + used, (size_t)dn - used, "\",\"lines\":%d}", lines);
    } else if (!strcmp(op, "nsdump")) {
        double a = 0; jnum(line, "addr", &a);
        op_nsdump((uint64_t)a, data, dn);
    } else if (!strcmp(op, "ivars")) {
        op_ivars(data, dn);
    } else if (!strcmp(op, "vtop")) {
        double dn = 20; jnum(line, "n", &dn);
        vtop_scan();
        for (int i = 0; i < g_vtopn; i++)
            for (int j = i + 1; j < g_vtopn; j++)
                if (g_vtop[j].n > g_vtop[i].n) { uint64_t t = g_vtop[i].vt; int c = g_vtop[i].n;
                    g_vtop[i].vt = g_vtop[j].vt; g_vtop[i].n = g_vtop[j].n; g_vtop[j].vt = t; g_vtop[j].n = c; }
        size_t used = 0;
        used += snprintf(data, (size_t)dn, "{\"total\":%d,\"top\":[", g_vtopn);
        int lim = (int)dn > g_vtopn ? g_vtopn : (int)dn;
        for (int i = 0; i < lim && used + 200 < (size_t)dn; i++) {
            char cls[128];
            const char *nm2 = vt_class(g_vtop[i].vt, cls, sizeof cls);
            used += snprintf(data + used, (size_t)dn - used, "%s{\"vt\":\"0x%llx\",\"n\":%d,\"cls\":\"%s\"}",
                             i ? "," : "", (unsigned long long)g_vtop[i].vt, g_vtop[i].n, nm2 ? nm2 : "?");
        }
        if (used + 4 < (size_t)dn) { data[used++] = ']'; data[used++] = '}'; data[used] = 0; }
    } else if (!strcmp(op, "tags")) {
        region_tags(data, dn);
    } else if (!strcmp(op, "tree")) {
        op_tree(data, (size_t)dn);
    } else if (!strcmp(op, "key")) {
        op_key(line, data, (size_t)dn, &code);
    } else if (!strcmp(op, "log")) {
        op_log(data, (size_t)dn);
    } else if (!strcmp(op, "send")) {
        op_send(line, data, dn, &code);
        ok = (code == 0);
#ifndef WXAGENT_CLI
    } else if (!strcmp(op, "rawcgi")) {
        op_rawcgi(line, data, dn, &code);
        ok = (code == 0);
    } else if (!strcmp(op, "pat")) {
        op_pat(line, data, dn, &code);
        ok = (code == 0);
    } else if (!strcmp(op, "revoke")) {
        op_revoke(line, data, dn, &code);
        ok = (code == 0);
    } else if (!strcmp(op, "verifyuser")) {
        op_verifyuser(line, data, dn, &code);
        ok = (code == 0);
    } else if (!strcmp(op, "oplog")) {
        op_oplog(line, data, dn, &code);
        ok = (code == 0);
    } else if (!strcmp(op, "search_contact")) {
        op_search_contact(line, data, dn, &code);
        ok = (code == 0);
    } else if (!strcmp(op, "get_contact")) {
        op_get_contact(line, data, dn, &code);
        ok = (code == 0);
    } else if (!strcmp(op, "del_contact")) {
        char wxid[256] = {0}; jstr(line, "wxid", wxid, sizeof wxid);
        if (!wxid[0]) jstr(line, "to", wxid, sizeof wxid);
        if (!wxid[0]) { code = 1; snprintf(data, dn, "{\"error\":\"missing wxid\"}"); }
        else { PbW p; pb_sk_str(p, 1, wxid); send_single_oplog(7, p.b, data, dn, &code); }
        ok = (code == 0);
    } else if (!strcmp(op, "chatroom")) {
        op_chatroom(line, data, dn, &code);
        ok = (code == 0);
    } else if (!strcmp(op, "sns_post")) {
        op_sns_post(line, data, dn, &code);
        ok = (code == 0);
    } else if (!strcmp(op, "sns_comment")) {
        op_sns_comment(line, data, dn, &code);
        ok = (code == 0);
    } else if (!strcmp(op, "sns_op")) {
        op_sns_op(line, data, dn, &code);
        ok = (code == 0);
    } else if (!strcmp(op, "sns_feed")) {
        op_sns_feed(line, data, dn, &code);
        ok = (code == 0);
    } else if (!strcmp(op, "finder_biz")) {
        op_finder_biz(line, data, dn, &code);
        ok = (code == 0);
    } else if (!strcmp(op, "friends")) {
        op_friends(line, data, dn, &code);
        ok = (code == 0);
    } else if (!strcmp(op, "sync_hook")) {
        op_sync_hook(line, data, dn, &code);
        ok = (code == 0);
    } else if (!strcmp(op, "sync_poll")) {
        op_sync_poll(line, data, dn, &code);
        ok = (code == 0);
    } else if (!strcmp(op, "dat_keys")) {
        op_dat_keys(line, data, dn, &code);
        ok = (code == 0);
#endif
    } else if (!strcmp(op, "snap")) {
        __block NSString *path = nil;
        on_main(^{
            NSWindow *w = main_win();
            if (!w) return;
            [w displayIfNeeded];
            NSView *v = w.contentView;
            NSBitmapImageRep *rep = [v bitmapImageRepForCachingDisplayInRect:v.bounds];
            [v cacheDisplayInRect:v.bounds toBitmapImageRep:rep];
            NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"wxagent.png"];
            [png writeToFile:path atomically:YES];
        });
        snprintf(data, (size_t)dn, "{\"file\":\"%s\"}", path.UTF8String ?: "");
    } else {
        ok = 0; code = 7;
        snprintf(data, (size_t)dn, "{\"error\":\"unknown op\"}");
    }

    struct timespec t1; clock_gettime(CLOCK_MONOTONIC, &t1);
    int ms = (int)((t1.tv_sec - t0.tv_sec) * 1000 + (t1.tv_nsec - t0.tv_nsec) / 1000000);
    logrow(op, ok, code, ms);
    snprintf(out, outn, "{\"id\":\"%s\",\"ok\":%s,\"code\":%d,\"data\":%s,\"ms\":%d}\n",
             id, ok ? "true" : "false", code, data, ms);
    free(data);
}

// ═══════════════════════════ socket 服务 ═══════════════════════════
static int g_srv = -1;
static char g_sockpath[512];

static void *conn_thread(void *arg) {
    long fd = (long)arg;
    char line[70000];
    size_t used = 0;
    for (;;) {
        ssize_t r = read((int)fd, line + used, sizeof(line) - used - 1);
        if (r <= 0) break;
        used += (size_t)r;
        line[used] = 0;
        char *nl;
        while ((nl = strchr(line, '\n'))) {
            *nl = 0;
            if (line[0]) {
                const int on = 520 * 1024;
                char *out = (char *)malloc((size_t)on);
                if (out) {
                    @autoreleasepool { handle(line, out, on); }
                    size_t len = strlen(out);
                    ssize_t w = 0;
                    while ((size_t)w < len) {
                        ssize_t k = write((int)fd, out + w, len - (size_t)w);
                        if (k <= 0) break;
                        w += k;
                    }
                    free(out);
                }
            }
            size_t rest = used - (size_t)(nl + 1 - line);
            memmove(line, nl + 1, rest);
            used = rest;
            line[used] = 0;
        }
    }
    close((int)fd);
    return NULL;
}

static void *accept_thread(void *arg) {
    (void)arg;
    for (;;) {
        int fd = accept(g_srv, NULL, NULL);
        if (fd < 0) { if (errno == EINTR) continue; usleep(100 * 1000); continue; }
        pthread_t th;
        if (pthread_create(&th, NULL, conn_thread, (void *)(long)fd) == 0) pthread_detach(th);
        else close(fd);
    }
    return NULL;
}

static int start_socket(void) {
    NSString *p = [NSTemporaryDirectory() stringByAppendingPathComponent:@"wxagent.sock"];
    snprintf(g_sockpath, sizeof g_sockpath, "%s", p.UTF8String);
    unlink(g_sockpath);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct sockaddr_un sa = {};
    sa.sun_family = AF_UNIX;
    snprintf(sa.sun_path, sizeof sa.sun_path, "%s", g_sockpath);
    if (bind(fd, (struct sockaddr *)&sa, sizeof sa) != 0) { close(fd); return -1; }
    chmod(g_sockpath, 0600);
    listen(fd, 16);
    g_srv = fd;
    return 0;
}

// 旧文件协议（兼容 core.py 的老路径）
static void *legacy_poller(void *arg) {
    (void)arg;
    NSString *dir = NSTemporaryDirectory();
    NSString *cp = [dir stringByAppendingPathComponent:@"wxsend.cmd"];
    NSString *op2 = [dir stringByAppendingPathComponent:@"wxsend.out"];
    for (;;) {
        @autoreleasepool {
            if ([[NSFileManager defaultManager] fileExistsAtPath:cp]) {
                NSString *req = [NSString stringWithContentsOfFile:cp encoding:NSUTF8StringEncoding error:NULL];
                [[NSFileManager defaultManager] removeItemAtPath:cp error:NULL];
                NSString *res = @"err:empty";
                if ([req hasPrefix:@"PING"]) {
                    res = [NSString stringWithFormat:@"pong pid=%d windows=%lu active=%d",
                           getpid(), (unsigned long)NSApp.windows.count, (int)NSApp.isActive];
                } else if (req.length) {
                    NSRange tab = [req rangeOfString:@"\t"];
                    if (tab.location != NSNotFound) {
                        NSString *to = [req substringToIndex:tab.location];
                        NSString *body = [req substringFromIndex:tab.location + 1];
                        char tb[32768] = {0};
                        snprintf(tb, sizeof tb, "%s", body.UTF8String);
                        char data[512] = {0};
                        int code = 0;
                        char js[40000];
                        snprintf(js, sizeof js, "{\"text\":\"%s\"}", "");
                        // 直接走发送
                        __block NSString *r2 = nil;
                        on_main(^{ r2 = keyboard_send(to, body); });
                        res = r2 ?: @"err:send";
                        (void)data; (void)code; (void)tb;
                    }
                }
                [res writeToFile:op2 atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            }
        }
        usleep(200 * 1000);
    }
    return NULL;
}

// ═══════════════════════════ 引导 ═══════════════════════════
#ifndef WXAGENT_CLI
static bool is_main_process(void) {
    NSString *exe = NSBundle.mainBundle.executablePath ?: @"";
    return [exe hasSuffix:@"/Contents/MacOS/WeChat"] || [exe hasSuffix:@"/Contents/MacOS/WeChat-wxr"];
}

static void boot(void) {
    unsetenv("DYLD_INSERT_LIBRARIES");
    g_live = true;
    g_task = mach_task_self();
    // 找 Resources/wechat.dylib 的 image
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *nm = _dyld_get_image_name(i);
        if (!nm) continue;
        if (!strstr(nm, "/Resources/wechat.dylib")) continue;
        const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(i);
        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        g_slide = (uint64_t)slide;
        snprintf(g_build, sizeof g_build, "%s",
                 [[[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] description] UTF8String] ?: "?");
        parse_macho((const uint8_t *)mh, false);
        for (int k = 0; k < g_nseg; k++) g_seg[k].va += (uint64_t)slide;
        snapshot();
        break;
    }
    if (start_socket() == 0) {
        pthread_t th;
        if (pthread_create(&th, NULL, accept_thread, NULL) == 0) pthread_detach(th);
    }
    pthread_t lp;
    if (pthread_create(&lp, NULL, legacy_poller, NULL) == 0) pthread_detach(lp);
    fprintf(stderr, "== wxagent: pid=%d sock=%s ready\n", getpid(), g_sockpath);
}

// 注入幂等保护：同一个进程里被 dlopen 多次时，后注入的副本直接休眠，
// 避免多个实例抢同一个 socket（实测第 4 次注入会把进程带走）。
// 需要新版本接管时，用 WXAGENT_TAKEOVER=1 环境变量再 dlopen。
static bool agent_alive(void) {
    @autoreleasepool {
        NSString *p = [NSTemporaryDirectory() stringByAppendingPathComponent:@"wxagent.sock"];
        if (!p) return false;
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) return false;
        struct sockaddr_un sa = {0};
        sa.sun_family = AF_UNIX;
        snprintf(sa.sun_path, sizeof sa.sun_path, "%s", p.UTF8String);
        bool alive = false;
        if (connect(fd, (struct sockaddr *)&sa, sizeof sa) == 0) {
            const char *q = "{\"id\":0,\"op\":\"ping\"}\n";
            write(fd, q, strlen(q));
            char buf[256] = {0};
            ssize_t n = read(fd, buf, sizeof buf - 1);
            alive = n > 0 && strstr(buf, "\"pid\"");
        }
        close(fd);
        return alive;
    }
}

__attribute__((constructor)) static void init_agent(void) {
    if (!is_main_process()) return;
    if (agent_alive() && !getenv("WXAGENT_TAKEOVER")) return;   // 已有实例：休眠
    dispatch_async(dispatch_get_main_queue(), ^{ boot(); });
}
#else
// ───── 静态自校验：直接对磁盘上的 thin slice 跑定位算法 ─────
// 全表枚举：__DATA_CONST.__const 里是连续的 0x30 字节 QMetaObject，
// 不依赖 superdata/vtable 反推，直接把每个槽位的 stringdata 解出来。
static bool looks_class(const char *nm) {
    size_t n = nm ? strlen(nm) : 0;
    if (n < 3 || n > 120) return false;
    for (size_t i = 0; i < n; i++) if ((unsigned char)nm[i] < 0x20 || (unsigned char)nm[i] > 0x7e) return false;
    return strstr(nm, "::") || (nm[0] >= 'A' && nm[0] <= 'Z');
}

static void dump_meta_table(bool quiet) {
    int n = 0;
    fprintf(stderr, "[dbg] rd64(0x94389a8+8)=0x%llx rd64(+16)=0x%llx nsnap=%d\n",
            (unsigned long long)rd64(0x94389a8 + 8), (unsigned long long)rd64(0x94389a8 + 16), g_nsnap);
    for (int i = 0; i < g_nseg; i++)
        fprintf(stderr, "[seg] %-16s va=0x%llx size=0x%llx\n", g_seg[i].name,
                (unsigned long long)g_seg[i].va, (unsigned long long)g_seg[i].size);
    for (int i = 0; i < g_nseg; i++) {
        Seg &s = g_seg[i];
        if (strcmp(s.name, "__const")) continue;
        for (uint64_t va = s.va; va + 0x30 <= s.va + s.size; va += 8) {
            uint64_t sd = rd64(va + 8);
            if (!sd || !in_img(sd)) continue;
            // QMetaObject 不强求 0x30 对齐，按 8 步进 + 结构自校验
            char *nm = (char *)meta_string(sd, 0);
            if (!nm) continue;
            if (!looks_class(nm) || rd32(sd + 4) != (uint32_t)strlen(nm)) { free(nm); continue; }
            uint64_t data = rd64(va + 16);
            uint32_t mc = (data && in_img(data)) ? rd32(data + 16) : 0;
            if (quiet) { /* 由调用方过滤 */ }
            printf("0x%llx\t%s\t%u\n", va, nm, mc);
            free(nm);
            n++;
        }
    }
    if (!quiet) fprintf(stderr, "== 共 %d 个 QMetaObject\n", n);
}

static void dump_methods_from(uint64_t mo);

static void dump_methods(const char *cls) {
    QtClass c = find_class(cls);
    if (!c.ok) {
        // 回落：直接在元数据表里按名字找
        for (int i = 0; i < g_nseg && !c.ok; i++) {
            Seg &s = g_seg[i];
            if (strcmp(s.name, "__const")) continue;
            for (uint64_t va = s.va; va + 0x30 <= s.va + s.size; va += 0x30) {
                uint64_t sd = rd64(va + 8);
                if (!sd || !in_img(sd)) continue;
                char *nm = (char *)meta_string(sd, 0);
                if (!nm) continue;
                bool hit = !strcmp(nm, cls);
                free(nm);
                if (hit) { c.metaobj = va; c.ok = true; break; }
            }
        }
    }
    if (!c.ok) { fprintf(stderr, "找不到类：%s\n", cls); return; }
    dump_methods_from(c.metaobj);
}

static void method_types(uint64_t data, uint64_t sdata, uint64_t e, uint32_t argc, char *out, int n) {
    out[0] = 0;
    uint32_t poff = rd32(e + 8);
    if (!poff || !argc) return;
    uint64_t p = data + (uint64_t)poff * 4;   // params 索引以 uint32 为单位
    int k = 0;
    for (uint32_t i = 0; i < argc && k < n - 2; i++) {
        uint32_t idx = rd32(p + (uint64_t)i * 4);
        if (!idx) break;
        char *t = (char *)meta_string(sdata, idx);
        if (!t) break;
        k += snprintf(out + k, n - k, "%s%s", i ? "," : "", t);
        free(t);
    }
}

static void dump_methods_from(uint64_t root) {
    uint64_t mo = root;
    int base = 0;
    while (mo) {
        uint64_t data = rd64(mo + 16);
        uint32_t count = rd32(data + 16);
        uint32_t mdoff = rd32(data + 20) * 4;
        uint64_t sdata = rd64(mo + 8);
        for (uint32_t i = 0; i < count; i++) {
            uint64_t e = data + mdoff + (uint64_t)i * 20;
            const char *nm = meta_string(sdata, rd32(e));
            int argc2 = (int)rd16p(e + 4);
            char tys[256];
            method_types(data, sdata, e, (uint32_t)argc2, tys, sizeof tys);
            if (nm) { printf("  id=%-3d %s(%s)\n", base + (int)i, nm, tys); free((void *)nm); }
        }
        base += (int)count;
        mo = rd64(mo);            // superdata
    }
}

// 静态入口：mmap + 挑 arm64 slice + 解析 + 快照 + 应用 chained fixups
static int open_thin_static(const char *path) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) { perror("open"); return -1; }
    off_t sz = lseek(fd, 0, SEEK_END); lseek(fd, 0, SEEK_SET);
    g_filelen = (uint64_t)sz;
    g_file = (uint8_t *)mmap(NULL, (size_t)sz, PROT_READ, MAP_PRIVATE, fd, 0);
    if (g_file == MAP_FAILED) { perror("mmap"); return -1; }
    uint32_t magic = *(uint32_t *)g_file;
    if (magic == 0xbebafeca || magic == 0xcafebabe) {
        uint32_t n = __builtin_bswap32(*(uint32_t *)(g_file + 4));
        uint64_t best_off = 0, best_len = 0;
        for (uint32_t i = 0; i < n && i < 8; i++) {
            uint8_t *a = g_file + 8 + i * 20;
            uint32_t cpu = __builtin_bswap32(*(uint32_t *)a);
            uint32_t off = __builtin_bswap32(*(uint32_t *)(a + 8));
            uint32_t len = __builtin_bswap32(*(uint32_t *)(a + 12));
            if (cpu == 0x0100000c && (uint64_t)off + len <= g_filelen) { best_off = off; best_len = len; break; }
        }
        if (!best_len) { fprintf(stderr, "fat: no arm64 slice\n"); return -1; }
        fprintf(stderr, "fat: arm64 slice off=0x%llx size=0x%llx\n",
                (unsigned long long)best_off, (unsigned long long)best_len);
        g_file += best_off;
        g_filelen = best_len;
    }
    parse_macho(g_file, true);
    snapshot();
    apply_fixups();
    return 0;
}

int main(int argc, char **argv) {
    if (argc >= 3 && !strcmp(argv[2], "table")) {
        if (open_thin_static(argv[1])) return 2;
        dump_meta_table(false);
        return 0;
    }
    if (argc >= 4 && !strcmp(argv[2], "findmethods")) {
        if (open_thin_static(argv[1])) return 2;
        const char *needle = argv[3];
        const char *cfilter = (argc >= 5) ? argv[4] : NULL;
        for (int si = 0; si < g_nseg; si++) {
            Seg &sg = g_seg[si];
            if (strcmp(sg.name, "__const")) continue;
            for (uint64_t va = sg.va; va + 0x30 <= sg.va + sg.size; va += 8) {
                uint64_t sd = rd64(va + 8);
                if (!sd || !in_img(sd)) continue;
                char *nm = (char *)meta_string(sd, 0);
                if (!nm) continue;
                if (!looks_class(nm) || rd32(sd + 4) != (uint32_t)strlen(nm)) { free(nm); continue; }
                if (cfilter && !strstr(nm, cfilter)) { free(nm); continue; }
                // 遍历该类（含基类）的方法，命中 needle 就打印
                uint64_t mo = va;
                int base = 0;
                while (mo) {
                    uint64_t data = rd64(mo + 16);
                    uint32_t count = rd32(data + 16);
                    uint32_t mdoff = rd32(data + 20) * 4;
                    uint64_t sdata = rd64(mo + 8);
                    if (count > 4000 || !data || !in_img(data)) break;
                    for (uint32_t i = 0; i < count; i++) {
                        uint64_t e = data + mdoff + (uint64_t)i * 20;
                        char *mn = (char *)meta_string(sdata, rd32(e));
                        if (!mn) continue;
                        if (strcasestr(mn, needle))
                            printf("%s\t%d\t%s\targc=%u\n", nm, base + (int)i, mn, rd32(e + 4));
                        free(mn);
                    }
                    base += (int)count;
                    mo = rd64(mo);
                }
                free(nm);
            }
        }
        return 0;
    }
    if (argc >= 4 && !strcmp(argv[2], "vt")) {
        if (open_thin_static(argv[1])) return 2;
        // 先按名字找到 metaobject，再在只读段里找"vtable[0]==0 且 vtable[2] 解出该 metaobject"的槽
        uint64_t mo = 0;
        for (int si = 0; si < g_nseg && !mo; si++) {
            Seg &sg = g_seg[si];
            if (strcmp(sg.name, "__const")) continue;
            for (uint64_t va = sg.va; va + 0x30 <= sg.va + sg.size; va += 8) {
                uint64_t sd = rd64(va + 8);
                if (!sd || !in_img(sd)) continue;
                char *nm = (char *)meta_string(sd, 0);
                if (!nm) continue;
                bool hit = !strcmp(nm, argv[3]);
                free(nm);
                if (hit) { mo = va; break; }
            }
        }
        if (!mo) { fprintf(stderr, "找不到类 %s\n", argv[3]); return 3; }
        for (int si = 0; si < g_nseg; si++) {
            Seg &sg = g_seg[si];
            if (!strcmp(sg.name, "__TEXT") || !strcmp(sg.name, "__text") || !strcmp(sg.name, "__LINKEDIT")) continue;
            for (uint64_t va = sg.va; va + 0x70 <= sg.va + sg.size; va += 8) {
                if (rd64(va) != 0) continue;                 // offset-to-top
                if (!in_text(rd64(va + 8)) && !in_text(rd64(va + 16)) && !in_text(rd64(va + 24))) continue;
                for (int i = 1; i <= 8; i++) {
                    uint64_t fn = rd64(va + (uint64_t)i * 8);
                    if (!fn || !in_text(fn)) continue;
                    if (decode_adrp(fn) == mo) {
                        printf("%s\tmo=0x%llx\tvt=0x%llx\tmo_idx=%d\tmeta_fn=0x%llx\n",
                               argv[3], (unsigned long long)mo, (unsigned long long)va, i,
                               (unsigned long long)fn);
                        return 0;
                    }
                }
            }
        }
        printf("%s\tmo=0x%llx\tvt=NOT_FOUND\n", argv[3], (unsigned long long)mo);
        return 4;
    }
    if (argc >= 4 && !strcmp(argv[2], "methods")) {
        if (open_thin_static(argv[1])) return 2;
        printf("类 %s：\n", argv[3]);
        dump_methods(argv[3]);
        return 0;
    }
    if (argc < 2) { fprintf(stderr, "用法: wxprobe <thin-arm64-dylib> [methods <ClassName>]\n"); return 2; }
    int fd = open(argv[1], O_RDONLY);
    if (fd < 0) { perror("open"); return 2; }
    off_t sz = lseek(fd, 0, SEEK_END);
    lseek(fd, 0, SEEK_SET);
    g_filelen = (uint64_t)sz;
    g_file = (uint8_t *)mmap(NULL, (size_t)sz, PROT_READ, MAP_PRIVATE, fd, 0);
    if (g_file == MAP_FAILED) { perror("mmap"); return 2; }
    {   // fat 包：挑 arm64 slice（微信的 wechat.dylib 是 x86_64+arm64）
        uint32_t magic = *(uint32_t *)g_file;
        if (magic == 0xbebafeca || magic == 0xcafebabe) {
            uint32_t n = __builtin_bswap32(*(uint32_t *)(g_file + 4));
            uint64_t best_off = 0, best_len = 0;
            for (uint32_t i = 0; i < n && i < 8; i++) {
                uint8_t *a = g_file + 8 + i * 20;
                uint32_t cpu = __builtin_bswap32(*(uint32_t *)a);
                uint32_t off = __builtin_bswap32(*(uint32_t *)(a + 8));
                uint32_t len = __builtin_bswap32(*(uint32_t *)(a + 12));
                if (cpu == 0x0100000c && off + len <= g_filelen) { best_off = off; best_len = len; break; }
            }
            if (!best_len) { fprintf(stderr, "fat: no arm64 slice\n"); return 3; }
            printf("fat: arm64 slice off=0x%llx size=0x%llx\n",
                   (unsigned long long)best_off, (unsigned long long)best_len);
            g_file += best_off;
            g_filelen = best_len;
        }
    }
    parse_macho(g_file, true);
    snapshot();
    apply_fixups();
    printf("segments=%d  snapshots=%d\n", g_nseg, g_nsnap);
    for (int i = 0; i < g_nseg; i++)
        printf("  %-14s va=0x%llx size=0x%llx off=0x%llx %s\n", g_seg[i].name,
               (unsigned long long)g_seg[i].va, (unsigned long long)g_seg[i].size,
               (unsigned long long)g_seg[i].off, g_seg[i].is_text ? "[text]" : "");
    const char *targets[] = {"mmui::ChatInputView", "mmui::ChatInputField", NULL};
    int bad = 0;
    for (int t = 0; targets[t]; t++) {
        QtClass c = find_class(targets[t]);
        if (!c.ok) { printf("[FAIL] %s: metaobject/vtable not found\n", targets[t]); bad = 1; continue; }
        char nm[160] = {0};
        class_name_of(c.metaobj, nm, sizeof nm);
        printf("[ OK ] %s\n", nm);
        printf("       metaobject=0x%llx vtable=0x%llx metaobj_idx=%d qt_metacall=0x%llx\n",
               (unsigned long long)c.metaobj, (unsigned long long)c.vtable,
               c.mo_idx, (unsigned long long)c.qt_metacall);
        const char *methods[] = {"Send", "OnSend", "InsertMessage", "setPlainText", NULL};
        for (int m = 0; methods[m]; m++) {
            int id = find_method(c.metaobj, methods[m]);
            if (id >= 0) printf("       method %-14s id=%d argc=%d\n", methods[m], id, method_argc(c.metaobj, methods[m]));
            else if (m < 3) printf("       method %-14s (not in this class chain)\n", methods[m]);
        }
    }
    if (!bad) {
        SendChainInfo sc = resolve_send_chain();
        printf("[ OK ] SendChain\n");
        printf("       qt_static_metacall=0x%llx send_id=%d send_case=0x%llx send_impl=0x%llx send_builder=0x%llx\n",
               (unsigned long long)sc.qt_static_metacall, sc.send_id,
               (unsigned long long)sc.send_case, (unsigned long long)sc.send_impl,
               (unsigned long long)sc.send_builder);
    }
    {
        QtClass rc = find_class("mmui::RedesignChatInputView");
        if (rc.ok) {
            int rid = find_method(rc.metaobj, "Send");
            printf("[ OK ] mmui::RedesignChatInputView  mo=0x%llx vt=0x%llx Send_id=%d\n",
                   (unsigned long long)rc.metaobj, (unsigned long long)rc.vtable, rid);
        }
        CoreSendInfo cc = resolve_core_chain();
        if (cc.ok) {
            printf("[ OK ] CoreSendChain (Route K)\n");
            printf("       CoSendTextMessage=0x%llx SendText=0x%llx closure=0x%llx\n",
                   (unsigned long long)cc.co_send_text, (unsigned long long)cc.send_text,
                   (unsigned long long)cc.send_text_closure);
            printf("       GetAccountCtx=0x%llx GetServiceHub=0x%llx GetSendMsgService=0x%llx\n",
                   (unsigned long long)cc.get_account_ctx, (unsigned long long)cc.get_service_hub,
                   (unsigned long long)cc.get_send_msg_svc);
        } else {
            printf("[WARN] CoreSendChain: %s (co_send_text=0x%llx send_text=0x%llx)\n",
                   cc.err, (unsigned long long)cc.co_send_text, (unsigned long long)cc.send_text);
        }
        CgiEngineInfo ce = resolve_cgi_engine();
        if (ce.ok) {
            printf("[ OK ] CgiEngine (Raw-PB Dispatch)\n");
            printf("       AsyncSendRequest=0x%llx SendCgiCore=0x%llx CgiTaskInit=0x%llx\n",
                   (unsigned long long)ce.async_send_req, (unsigned long long)ce.send_cgi_core,
                   (unsigned long long)ce.cgi_task_init);
            printf("       AutoBuf(w/p/l)=0x%llx/0x%llx/0x%llx AccCtxRaw=0x%llx DevId=0x%llx\n",
                   (unsigned long long)ce.autobuf_write, (unsigned long long)ce.autobuf_ptr,
                   (unsigned long long)ce.autobuf_len, (unsigned long long)ce.get_account_ctx_raw,
                   (unsigned long long)ce.get_device_id);
        } else {
            printf("[WARN] CgiEngine: %s\n", ce.err);
        }
        NewsyncHookInfo ni = resolve_newsync_hook();
        if (ni.ok) {
            printf("[ OK ] NewsyncHook (Realtime Push)\n");
            printf("       cmdid=%llu wrap=0x%llx ctor=0x%llx vt=0x%llx buf2resp=0x%llx\n",
                   (unsigned long long)ni.cmdid, (unsigned long long)ni.newsync_wrap,
                   (unsigned long long)ni.task_ctor, (unsigned long long)ni.task_vt,
                   (unsigned long long)ni.buf2resp);
        } else {
            printf("[WARN] NewsyncHook: %s\n", ni.err);
        }
        MediaInfo mi = resolve_media_info();
        if (mi.ok) {
            printf("[ OK ] MediaInfo (.dat Keys)\n");
            printf("       dat_get_xor_key=0x%llx dat_get_aes_key=0x%llx v2_hdr=0x%llx\n",
                   (unsigned long long)mi.dat_get_xor_key,
                   (unsigned long long)mi.dat_get_aes_key,
                   (unsigned long long)mi.v2_hdr_fn);
        } else {
            printf("[WARN] MediaInfo: %s (xor=0x%llx aes=0x%llx)\n",
                   mi.err, (unsigned long long)mi.dat_get_xor_key, (unsigned long long)mi.dat_get_aes_key);
        }
    }
    (void)bad;
    return bad;
}
#endif
