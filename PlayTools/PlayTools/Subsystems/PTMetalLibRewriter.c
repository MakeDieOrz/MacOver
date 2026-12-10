//
//  PTMetalLibRewriter.c
//  PlayTools
//
//  Pure-C MTLB + LLVM AIR bitcode constexpr sampler filter rewriter.
//

#include "PTMetalLibRewriter.h"

#include <CommonCrypto/CommonDigest.h>
#include <stdlib.h>
#include <string.h>

#define PT_MTLB_MAX_SIZE (64U * 1024U * 1024U)
#define PT_MTLB_MAX_ENTRIES 16384U
#define PT_BC_MAX_ABBREVS 64U
#define PT_BC_MAX_OPS 32U
#define PT_BC_MAX_BLOCKINFO_IDS 16U
#define PT_BC_MAX_RECORD_VALS 128U
#define PT_BC_MAX_TARGETS 256U
#define PT_BC_MAX_CONST_INTS 4096U

enum { PT_BC_END_BLOCK = 0U, PT_BC_ENTER_SUBBLOCK = 1U, PT_BC_DEFINE_ABBREV = 2U, PT_BC_UNABBREV_RECORD = 3U };

enum {
    PT_BC_BLOCKINFO_ID = 0U,
    PT_BC_MODULE_BLOCK_ID = 8U,
    PT_BC_CONSTANTS_BLOCK_ID = 11U,
    PT_BC_VALUE_SYMTAB_BLOCK_ID = 14U,
    PT_BC_STRTAB_BLOCK_ID = 23U
};

enum {
    PT_BC_ENC_LIT = 0U,
    PT_BC_ENC_FIXED = 1U,
    PT_BC_ENC_VBR = 2U,
    PT_BC_ENC_ARRAY = 3U,
    PT_BC_ENC_CHAR6 = 4U,
    PT_BC_ENC_BLOB = 5U
};

typedef struct {
    uint8_t kind;
    uint32_t param;
} pt_bc_op_t;

typedef struct {
    pt_bc_op_t ops[PT_BC_MAX_OPS];
    uint32_t num_ops;
} pt_bc_abbrev_t;

typedef struct {
    uint32_t block_id;
    pt_bc_abbrev_t abbrevs[PT_BC_MAX_ABBREVS];
    uint32_t count;
} pt_bc_blockinfo_entry_t;

typedef struct {
    pt_bc_blockinfo_entry_t entries[PT_BC_MAX_BLOCKINFO_IDS];
    uint32_t count;
} pt_bc_blockinfo_table_t;

typedef struct {
    const uint8_t *buf;
    size_t total_bits;
    size_t bitpos;
} pt_bc_reader_t;

typedef struct {
    size_t bitpos;
    size_t bit_len;
    uint8_t enc_kind;
    uint32_t enc_width;
    uint64_t raw_u64;
} pt_bc_scalar_loc_t;

typedef struct {
    uint32_t val_idx;
    pt_bc_scalar_loc_t loc;
} pt_bc_const_int_t;

typedef struct {
    uint32_t gv_val_idx;
    uint32_t init_id;
} pt_bc_legacy_gv_t;

typedef struct {
    const uint8_t *strtab;
    size_t strtab_len;
    bool has_strtab;
    uint32_t value_idx;
    uint32_t target_inits[PT_BC_MAX_TARGETS];
    uint32_t target_init_count;
    pt_bc_legacy_gv_t legacy_gvs[PT_BC_MAX_TARGETS];
    uint32_t legacy_gv_count;
    pt_bc_const_int_t const_ints[PT_BC_MAX_CONST_INTS];
    uint32_t const_int_count;
    pt_bc_blockinfo_table_t blockinfo;
    bool error;
} pt_bc_scan_ctx_t;

typedef struct {
    uint64_t bc_sub;
    uint64_t bc_len;
    bool has_hash;
    size_t hash_off;
    bool modified;
    uint32_t leader_idx;
    bool has_digest;
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
} pt_mtlb_entry_t;

static inline uint16_t pt_read_le16(const uint8_t *p) {
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8U));
}

static inline uint32_t pt_read_le32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8U) | ((uint32_t)p[2] << 16U) | ((uint32_t)p[3] << 24U);
}

static inline uint64_t pt_read_le64(const uint8_t *p) {
    return (uint64_t)pt_read_le32(p) | ((uint64_t)pt_read_le32(p + 4U) << 32U);
}

static inline bool pt_bc_read_bits(pt_bc_reader_t *r, uint32_t width, uint64_t *out) {
    if (width == 0U) {
        *out = 0ULL;
        return true;
    }
    if (width > 64U || r->bitpos > r->total_bits || (size_t)width > r->total_bits - r->bitpos) {
        return false;
    }
#if defined(__LITTLE_ENDIAN__) || (defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__)
    size_t byte_off = r->bitpos >> 3U;
    uint32_t bit_off = (uint32_t)(r->bitpos & 7U);
    size_t total_bytes = r->total_bits >> 3U;
    if (byte_off + 8U <= total_bytes) {
        uint64_t lo = 0ULL;
        memcpy(&lo, r->buf + byte_off, sizeof(lo));
        uint64_t val = lo >> bit_off;
        if (bit_off + width <= 64U) {
            if (width < 64U) {
                val &= (UINT64_C(1) << width) - 1ULL;
            }
            r->bitpos += (size_t)width;
            *out = val;
            return true;
        }
        if (byte_off + 9U <= total_bytes) {
            uint64_t hi = (uint64_t)r->buf[byte_off + 8U];
            val |= (hi << (64U - bit_off));
            if (width < 64U) {
                val &= (UINT64_C(1) << width) - 1ULL;
            }
            r->bitpos += (size_t)width;
            *out = val;
            return true;
        }
    }
#endif
    uint64_t val = 0ULL;
    for (uint32_t i = 0U; i < width; i++) {
        size_t pos = r->bitpos + (size_t)i;
        uint64_t bit = (uint64_t)((r->buf[pos >> 3U] >> (pos & 7U)) & 1U);
        val |= bit << i;
    }
    r->bitpos += (size_t)width;
    *out = val;
    return true;
}

static inline bool pt_bc_read_vbr(pt_bc_reader_t *r, uint32_t width, uint64_t *out) {
    if (width < 2U || width > 32U) {
        return false;
    }
    uint64_t mask = (UINT64_C(1) << (width - 1U)) - 1ULL;
    uint64_t cont = UINT64_C(1) << (width - 1U);
    uint64_t piece = 0ULL;
    if (!pt_bc_read_bits(r, width, &piece)) {
        return false;
    }
    if ((piece & cont) == 0ULL) {
        *out = piece;
        return true;
    }
    uint64_t val = piece & mask;
    uint32_t shift = width - 1U;
    for (uint32_t iter = 1U; iter < 16U; iter++) {
        if (!pt_bc_read_bits(r, width, &piece)) {
            return false;
        }
        if (shift < 64U) {
            val |= (piece & mask) << shift;
        }
        if ((piece & cont) == 0ULL) {
            *out = val;
            return true;
        }
        shift += (width - 1U);
    }
    return false;
}

static bool pt_bc_align32(pt_bc_reader_t *r) {
    size_t rem = r->bitpos & 31U;
    if (rem != 0U) {
        size_t pad = 32U - rem;
        if (r->bitpos > r->total_bits || pad > r->total_bits - r->bitpos) {
            return false;
        }
        r->bitpos += pad;
    }
    return true;
}

static uint8_t pt_bc_decode_char6(uint64_t v) {
    static const char kTbl[] = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._";
    if (v < 64ULL) {
        return (uint8_t)kTbl[v];
    }
    return (uint8_t)'?';
}

static pt_bc_blockinfo_entry_t *pt_bc_get_or_create_blockinfo(pt_bc_blockinfo_table_t *tbl, uint32_t bid, bool create) {
    for (uint32_t i = 0U; i < tbl->count; i++) {
        if (tbl->entries[i].block_id == bid) {
            return &tbl->entries[i];
        }
    }
    if (!create || tbl->count >= PT_BC_MAX_BLOCKINFO_IDS) {
        return NULL;
    }
    pt_bc_blockinfo_entry_t *e = &tbl->entries[tbl->count++];
    e->block_id = bid;
    e->count = 0U;
    return e;
}

static bool pt_bc_read_abbrev_def(pt_bc_reader_t *r, pt_bc_abbrev_t *out) {
    uint64_t num_ops = 0ULL;
    if (!pt_bc_read_vbr(r, 5U, &num_ops) || num_ops == 0ULL || num_ops > PT_BC_MAX_OPS) {
        return false;
    }
    out->num_ops = (uint32_t)num_ops;
    for (uint32_t i = 0U; i < out->num_ops; i++) {
        uint64_t is_lit = 0ULL;
        if (!pt_bc_read_bits(r, 1U, &is_lit)) {
            return false;
        }
        if (is_lit != 0ULL) {
            uint64_t lit = 0ULL;
            if (!pt_bc_read_vbr(r, 8U, &lit)) {
                return false;
            }
            out->ops[i].kind = PT_BC_ENC_LIT;
            out->ops[i].param = (uint32_t)lit;
        } else {
            uint64_t enc = 0ULL;
            if (!pt_bc_read_bits(r, 3U, &enc)) {
                return false;
            }
            if (enc == PT_BC_ENC_FIXED || enc == PT_BC_ENC_VBR) {
                uint64_t w = 0ULL;
                if (!pt_bc_read_vbr(r, 5U, &w)) {
                    return false;
                }
                out->ops[i].kind = (uint8_t)enc;
                out->ops[i].param = (uint32_t)w;
            } else if (enc == PT_BC_ENC_ARRAY || enc == PT_BC_ENC_CHAR6 || enc == PT_BC_ENC_BLOB) {
                out->ops[i].kind = (uint8_t)enc;
                out->ops[i].param = 0U;
            } else {
                return false;
            }
        }
    }
    return true;
}

static bool pt_bc_read_scalar_op(pt_bc_reader_t *r, const pt_bc_op_t *op, uint64_t *out_val,
                                 pt_bc_scalar_loc_t *out_loc) {
    size_t start = r->bitpos;
    if (op->kind == PT_BC_ENC_LIT) {
        *out_val = op->param;
        if (out_loc != NULL) {
            out_loc->bitpos = start;
            out_loc->bit_len = 0U;
            out_loc->enc_kind = PT_BC_ENC_LIT;
            out_loc->enc_width = 0U;
            out_loc->raw_u64 = *out_val;
        }
        return true;
    }
    if (op->kind == PT_BC_ENC_FIXED) {
        if (!pt_bc_read_bits(r, op->param, out_val)) {
            return false;
        }
        if (out_loc != NULL) {
            out_loc->bitpos = start;
            out_loc->bit_len = r->bitpos - start;
            out_loc->enc_kind = PT_BC_ENC_FIXED;
            out_loc->enc_width = op->param;
            out_loc->raw_u64 = *out_val;
        }
        return true;
    }
    if (op->kind == PT_BC_ENC_VBR) {
        if (!pt_bc_read_vbr(r, op->param, out_val)) {
            return false;
        }
        if (out_loc != NULL) {
            out_loc->bitpos = start;
            out_loc->bit_len = r->bitpos - start;
            out_loc->enc_kind = PT_BC_ENC_VBR;
            out_loc->enc_width = op->param;
            out_loc->raw_u64 = *out_val;
        }
        return true;
    }
    if (op->kind == PT_BC_ENC_CHAR6) {
        uint64_t ch_idx = 0ULL;
        if (!pt_bc_read_bits(r, 6U, &ch_idx)) {
            return false;
        }
        *out_val = pt_bc_decode_char6(ch_idx);
        if (out_loc != NULL) {
            out_loc->bitpos = start;
            out_loc->bit_len = r->bitpos - start;
            out_loc->enc_kind = PT_BC_ENC_CHAR6;
            out_loc->enc_width = 6U;
            out_loc->raw_u64 = *out_val;
        }
        return true;
    }
    return false;
}

static bool pt_is_air_sampler_state_name(const char *name, size_t len) {
    static const char kPrefix[] = "__air_sampler_state";
    const size_t plen = sizeof(kPrefix) - 1U;
    if (name == NULL || len < plen) {
        return false;
    }
    if (memcmp(name, kPrefix, plen) != 0) {
        return false;
    }
    return (len == plen || name[plen] == '.');
}

static void pt_bc_record_target_init(pt_bc_scan_ctx_t *ctx, uint32_t init_id) {
    if (init_id == 0U || ctx->target_init_count >= PT_BC_MAX_TARGETS) {
        return;
    }
    uint32_t val_id = init_id - 1U;
    for (uint32_t i = 0U; i < ctx->target_init_count; i++) {
        if (ctx->target_inits[i] == val_id) {
            return;
        }
    }
    ctx->target_inits[ctx->target_init_count++] = val_id;
}

static bool pt_bc_decode_record(pt_bc_reader_t *r, const pt_bc_abbrev_t *ab, bool is_unabbrev, uint32_t *out_rc,
                                uint64_t *vals, pt_bc_scalar_loc_t *locs, uint32_t *out_nvals, const uint8_t **out_blob,
                                size_t *out_blob_len) {
    *out_nvals = 0U;
    *out_blob = NULL;
    *out_blob_len = 0U;
    if (is_unabbrev) {
        uint64_t rc = 0ULL;
        uint64_t n = 0ULL;
        if (!pt_bc_read_vbr(r, 6U, &rc) || !pt_bc_read_vbr(r, 6U, &n)) {
            return false;
        }
        *out_rc = (uint32_t)rc;
        for (uint64_t i = 0ULL; i < n; i++) {
            size_t p0 = r->bitpos;
            uint64_t v = 0ULL;
            if (!pt_bc_read_vbr(r, 6U, &v)) {
                return false;
            }
            if (*out_nvals < PT_BC_MAX_RECORD_VALS) {
                uint32_t idx = (*out_nvals)++;
                vals[idx] = v;
                if (locs != NULL) {
                    locs[idx].bitpos = p0;
                    locs[idx].bit_len = r->bitpos - p0;
                    locs[idx].enc_kind = PT_BC_ENC_VBR;
                    locs[idx].enc_width = 6U;
                    locs[idx].raw_u64 = v;
                }
            }
        }
        return true;
    }

    uint64_t rc_and_vals[PT_BC_MAX_RECORD_VALS + 1U];
    pt_bc_scalar_loc_t rc_and_locs[PT_BC_MAX_RECORD_VALS + 1U];
    uint32_t total = 0U;

    for (uint32_t i = 0U; i < ab->num_ops; i++) {
        const pt_bc_op_t *op = &ab->ops[i];
        if (op->kind == PT_BC_ENC_ARRAY) {
            if (i + 1U >= ab->num_ops) {
                return false;
            }
            const pt_bc_op_t *elem_op = &ab->ops[i + 1U];
            uint64_t cnt = 0ULL;
            if (!pt_bc_read_vbr(r, 6U, &cnt) || cnt > (64U * 1024U * 1024U)) {
                return false;
            }
            for (uint64_t j = 0ULL; j < cnt; j++) {
                uint64_t ev = 0ULL;
                pt_bc_scalar_loc_t eloc;
                if (!pt_bc_read_scalar_op(r, elem_op, &ev, &eloc)) {
                    return false;
                }
                if (total < PT_BC_MAX_RECORD_VALS + 1U) {
                    rc_and_vals[total] = ev;
                    if (locs != NULL) {
                        rc_and_locs[total] = eloc;
                    }
                    total++;
                }
            }
            i++;
        } else if (op->kind == PT_BC_ENC_BLOB) {
            uint64_t blob_n = 0ULL;
            if (!pt_bc_read_vbr(r, 6U, &blob_n) || !pt_bc_align32(r)) {
                return false;
            }
            size_t byte_off = r->bitpos >> 3U;
            if (blob_n > (uint64_t)(r->total_bits >> 3U) || byte_off > (r->total_bits >> 3U) - (size_t)blob_n) {
                return false;
            }
            *out_blob = r->buf + byte_off;
            *out_blob_len = (size_t)blob_n;
            r->bitpos += (size_t)blob_n * 8U;
            if (!pt_bc_align32(r)) {
                return false;
            }
        } else {
            uint64_t sv = 0ULL;
            pt_bc_scalar_loc_t sloc;
            if (!pt_bc_read_scalar_op(r, op, &sv, &sloc)) {
                return false;
            }
            if (total < PT_BC_MAX_RECORD_VALS + 1U) {
                rc_and_vals[total] = sv;
                if (locs != NULL) {
                    rc_and_locs[total] = sloc;
                }
                total++;
            }
        }
    }

    if (total == 0U) {
        return false;
    }
    *out_rc = (uint32_t)rc_and_vals[0];
    *out_nvals = total - 1U;
    for (uint32_t i = 0U; i < *out_nvals; i++) {
        vals[i] = rc_and_vals[i + 1U];
        if (locs != NULL) {
            locs[i] = rc_and_locs[i + 1U];
        }
    }
    return true;
}

static bool pt_bc_skip_block(pt_bc_reader_t *r, size_t block_end) {
    if (block_end < r->bitpos || block_end > r->total_bits) {
        return false;
    }
    r->bitpos = block_end;
    return true;
}

static bool pt_bc_parse_strtab_block(pt_bc_reader_t *r, uint32_t abbrev_w, size_t block_end, pt_bc_scan_ctx_t *ctx) {
    pt_bc_abbrev_t local_abbrevs[PT_BC_MAX_ABBREVS];
    uint32_t local_count = 0U;
    pt_bc_blockinfo_entry_t *bi = pt_bc_get_or_create_blockinfo(&ctx->blockinfo, PT_BC_STRTAB_BLOCK_ID, false);
    if (bi != NULL) {
        for (uint32_t i = 0U; i < bi->count && local_count < PT_BC_MAX_ABBREVS; i++) {
            local_abbrevs[local_count++] = bi->abbrevs[i];
        }
    }

    while (r->bitpos < block_end) {
        uint64_t code = 0ULL;
        if (!pt_bc_read_bits(r, abbrev_w, &code)) {
            return false;
        }
        if (code == PT_BC_END_BLOCK) {
            return pt_bc_align32(r);
        }
        if (code == PT_BC_ENTER_SUBBLOCK) {
            uint64_t sub_id = 0ULL;
            uint64_t new_w = 0ULL;
            uint64_t len_words = 0ULL;
            if (!pt_bc_read_vbr(r, 8U, &sub_id) || !pt_bc_read_vbr(r, 4U, &new_w) || !pt_bc_align32(r) ||
                !pt_bc_read_bits(r, 32U, &len_words)) {
                return false;
            }
            (void)sub_id;
            (void)new_w;
            if (len_words > (block_end - r->bitpos) / 32U ||
                !pt_bc_skip_block(r, r->bitpos + (size_t)len_words * 32U)) {
                return false;
            }
            continue;
        }
        if (code == PT_BC_DEFINE_ABBREV) {
            if (local_count >= PT_BC_MAX_ABBREVS || !pt_bc_read_abbrev_def(r, &local_abbrevs[local_count])) {
                return false;
            }
            local_count++;
            continue;
        }

        bool is_unabbrev = (code == PT_BC_UNABBREV_RECORD);
        const pt_bc_abbrev_t *ab = NULL;
        if (!is_unabbrev) {
            uint64_t idx = code - 4ULL;
            if (idx >= local_count) {
                return false;
            }
            ab = &local_abbrevs[idx];
        }
        uint32_t rc = 0U;
        uint64_t vals[PT_BC_MAX_RECORD_VALS];
        uint32_t nvals = 0U;
        const uint8_t *blob = NULL;
        size_t blob_len = 0U;
        if (!pt_bc_decode_record(r, ab, is_unabbrev, &rc, vals, NULL, &nvals, &blob, &blob_len)) {
            return false;
        }
        if (rc == 1U && blob != NULL && blob_len > 0U && !ctx->has_strtab) {
            ctx->strtab = blob;
            ctx->strtab_len = blob_len;
            ctx->has_strtab = true;
        }
    }
    return false;
}

static bool pt_bc_parse_blockinfo_block(pt_bc_reader_t *r, uint32_t abbrev_w, size_t block_end, pt_bc_scan_ctx_t *ctx) {
    uint32_t cur_bid = 0U;
    bool has_cur_bid = false;
    while (r->bitpos < block_end) {
        uint64_t code = 0ULL;
        if (!pt_bc_read_bits(r, abbrev_w, &code)) {
            return false;
        }
        if (code == PT_BC_END_BLOCK) {
            return pt_bc_align32(r);
        }
        if (code == PT_BC_DEFINE_ABBREV) {
            pt_bc_abbrev_t ab;
            if (!pt_bc_read_abbrev_def(r, &ab)) {
                return false;
            }
            if (has_cur_bid) {
                pt_bc_blockinfo_entry_t *e = pt_bc_get_or_create_blockinfo(&ctx->blockinfo, cur_bid, true);
                if (e != NULL && e->count < PT_BC_MAX_ABBREVS) {
                    e->abbrevs[e->count++] = ab;
                }
            }
            continue;
        }
        if (code == PT_BC_UNABBREV_RECORD) {
            uint32_t rc = 0U;
            uint64_t vals[PT_BC_MAX_RECORD_VALS];
            uint32_t nvals = 0U;
            const uint8_t *blob = NULL;
            size_t blob_len = 0U;
            if (!pt_bc_decode_record(r, NULL, true, &rc, vals, NULL, &nvals, &blob, &blob_len)) {
                return false;
            }
            if (rc == 1U && nvals >= 1U) {
                cur_bid = (uint32_t)vals[0];
                has_cur_bid = true;
            }
            continue;
        }
        return false;
    }
    return false;
}

static bool pt_bc_parse_constants_block(pt_bc_reader_t *r, uint32_t abbrev_w, size_t block_end, pt_bc_scan_ctx_t *ctx) {
    pt_bc_abbrev_t local_abbrevs[PT_BC_MAX_ABBREVS];
    uint32_t local_count = 0U;
    pt_bc_blockinfo_entry_t *bi = pt_bc_get_or_create_blockinfo(&ctx->blockinfo, PT_BC_CONSTANTS_BLOCK_ID, false);
    if (bi != NULL) {
        for (uint32_t i = 0U; i < bi->count && local_count < PT_BC_MAX_ABBREVS; i++) {
            local_abbrevs[local_count++] = bi->abbrevs[i];
        }
    }

    while (r->bitpos < block_end) {
        uint64_t code = 0ULL;
        if (!pt_bc_read_bits(r, abbrev_w, &code)) {
            return false;
        }
        if (code == PT_BC_END_BLOCK) {
            return pt_bc_align32(r);
        }
        if (code == PT_BC_ENTER_SUBBLOCK) {
            uint64_t sub_id = 0ULL;
            uint64_t new_w = 0ULL;
            uint64_t len_words = 0ULL;
            if (!pt_bc_read_vbr(r, 8U, &sub_id) || !pt_bc_read_vbr(r, 4U, &new_w) || !pt_bc_align32(r) ||
                !pt_bc_read_bits(r, 32U, &len_words)) {
                return false;
            }
            (void)sub_id;
            (void)new_w;
            if (len_words > (block_end - r->bitpos) / 32U ||
                !pt_bc_skip_block(r, r->bitpos + (size_t)len_words * 32U)) {
                return false;
            }
            continue;
        }
        if (code == PT_BC_DEFINE_ABBREV) {
            if (local_count >= PT_BC_MAX_ABBREVS || !pt_bc_read_abbrev_def(r, &local_abbrevs[local_count])) {
                return false;
            }
            local_count++;
            continue;
        }

        bool is_unabbrev = (code == PT_BC_UNABBREV_RECORD);
        const pt_bc_abbrev_t *ab = NULL;
        if (!is_unabbrev) {
            uint64_t idx = code - 4ULL;
            if (idx >= local_count) {
                return false;
            }
            ab = &local_abbrevs[idx];
        }
        uint32_t rc = 0U;
        uint64_t vals[PT_BC_MAX_RECORD_VALS];
        pt_bc_scalar_loc_t locs[PT_BC_MAX_RECORD_VALS];
        uint32_t nvals = 0U;
        const uint8_t *blob = NULL;
        size_t blob_len = 0U;
        if (!pt_bc_decode_record(r, ab, is_unabbrev, &rc, vals, locs, &nvals, &blob, &blob_len)) {
            return false;
        }
        if (rc != 1U) { /* Everything except CST_CODE_SETTYPE emits one value slot. */
            if (rc == 4U && nvals >= 1U && ctx->const_int_count < PT_BC_MAX_CONST_INTS &&
                (locs[0].enc_kind == PT_BC_ENC_VBR || locs[0].enc_kind == PT_BC_ENC_FIXED)) {
                ctx->const_ints[ctx->const_int_count].val_idx = ctx->value_idx;
                ctx->const_ints[ctx->const_int_count].loc = locs[0];
                ctx->const_int_count++;
            }
            ctx->value_idx++;
        }
    }
    return false;
}

static bool pt_bc_parse_value_symtab_block(pt_bc_reader_t *r, uint32_t abbrev_w, size_t block_end,
                                           pt_bc_scan_ctx_t *ctx) {
    pt_bc_abbrev_t local_abbrevs[PT_BC_MAX_ABBREVS];
    uint32_t local_count = 0U;
    pt_bc_blockinfo_entry_t *bi = pt_bc_get_or_create_blockinfo(&ctx->blockinfo, PT_BC_VALUE_SYMTAB_BLOCK_ID, false);
    if (bi != NULL) {
        for (uint32_t i = 0U; i < bi->count && local_count < PT_BC_MAX_ABBREVS; i++) {
            local_abbrevs[local_count++] = bi->abbrevs[i];
        }
    }

    while (r->bitpos < block_end) {
        uint64_t code = 0ULL;
        if (!pt_bc_read_bits(r, abbrev_w, &code)) {
            return false;
        }
        if (code == PT_BC_END_BLOCK) {
            return pt_bc_align32(r);
        }
        if (code == PT_BC_DEFINE_ABBREV) {
            if (local_count >= PT_BC_MAX_ABBREVS || !pt_bc_read_abbrev_def(r, &local_abbrevs[local_count])) {
                return false;
            }
            local_count++;
            continue;
        }
        if (code == PT_BC_ENTER_SUBBLOCK) {
            return false;
        }

        bool is_unabbrev = (code == PT_BC_UNABBREV_RECORD);
        const pt_bc_abbrev_t *ab = NULL;
        if (!is_unabbrev) {
            uint64_t idx = code - 4ULL;
            if (idx >= local_count) {
                return false;
            }
            ab = &local_abbrevs[idx];
        }
        uint32_t rc = 0U;
        uint64_t vals[PT_BC_MAX_RECORD_VALS];
        uint32_t nvals = 0U;
        const uint8_t *blob = NULL;
        size_t blob_len = 0U;
        if (!pt_bc_decode_record(r, ab, is_unabbrev, &rc, vals, NULL, &nvals, &blob, &blob_len)) {
            return false;
        }
        if (rc == 1U && nvals >= 2U) {
            uint32_t sym_vid = (uint32_t)vals[0];
            uint32_t name_len = nvals - 1U;
            char name_buf[64];
            if (name_len < sizeof(name_buf)) {
                for (uint32_t j = 0U; j < name_len; j++) {
                    name_buf[j] = (char)(vals[1U + j] & 0xffU);
                }
                if (pt_is_air_sampler_state_name(name_buf, name_len)) {
                    for (uint32_t g = 0U; g < ctx->legacy_gv_count; g++) {
                        if (ctx->legacy_gvs[g].gv_val_idx == sym_vid) {
                            pt_bc_record_target_init(ctx, ctx->legacy_gvs[g].init_id);
                        }
                    }
                }
            }
        }
    }
    return false;
}

static bool pt_bc_parse_module_block(pt_bc_reader_t *r, uint32_t abbrev_w, size_t block_end, pt_bc_scan_ctx_t *ctx) {
    pt_bc_abbrev_t local_abbrevs[PT_BC_MAX_ABBREVS];
    uint32_t local_count = 0U;
    pt_bc_blockinfo_entry_t *bi = pt_bc_get_or_create_blockinfo(&ctx->blockinfo, PT_BC_MODULE_BLOCK_ID, false);
    if (bi != NULL) {
        for (uint32_t i = 0U; i < bi->count && local_count < PT_BC_MAX_ABBREVS; i++) {
            local_abbrevs[local_count++] = bi->abbrevs[i];
        }
    }

    while (r->bitpos < block_end) {
        uint64_t code = 0ULL;
        if (!pt_bc_read_bits(r, abbrev_w, &code)) {
            return false;
        }
        if (code == PT_BC_END_BLOCK) {
            return pt_bc_align32(r);
        }
        if (code == PT_BC_ENTER_SUBBLOCK) {
            uint64_t sub_id = 0ULL;
            uint64_t new_w = 0ULL;
            uint64_t len_words = 0ULL;
            if (!pt_bc_read_vbr(r, 8U, &sub_id) || !pt_bc_read_vbr(r, 4U, &new_w) || !pt_bc_align32(r) ||
                !pt_bc_read_bits(r, 32U, &len_words)) {
                return false;
            }
            if (len_words > (block_end - r->bitpos) / 32U || new_w < 2U || new_w > 32U) {
                return false;
            }
            size_t sub_end = r->bitpos + (size_t)len_words * 32U;
            bool ok = true;
            if (sub_id == PT_BC_BLOCKINFO_ID) {
                ok = pt_bc_parse_blockinfo_block(r, (uint32_t)new_w, sub_end, ctx);
            } else if (sub_id == PT_BC_CONSTANTS_BLOCK_ID) {
                ok = pt_bc_parse_constants_block(r, (uint32_t)new_w, sub_end, ctx);
            } else if (sub_id == PT_BC_VALUE_SYMTAB_BLOCK_ID && !ctx->has_strtab) {
                ok = pt_bc_parse_value_symtab_block(r, (uint32_t)new_w, sub_end, ctx);
            } else {
                ok = pt_bc_skip_block(r, sub_end);
            }
            if (!ok) {
                return false;
            }
            r->bitpos = sub_end;
            continue;
        }
        if (code == PT_BC_DEFINE_ABBREV) {
            if (local_count >= PT_BC_MAX_ABBREVS || !pt_bc_read_abbrev_def(r, &local_abbrevs[local_count])) {
                return false;
            }
            local_count++;
            continue;
        }

        bool is_unabbrev = (code == PT_BC_UNABBREV_RECORD);
        const pt_bc_abbrev_t *ab = NULL;
        if (!is_unabbrev) {
            uint64_t idx = code - 4ULL;
            if (idx >= local_count) {
                return false;
            }
            ab = &local_abbrevs[idx];
        }
        uint32_t rc = 0U;
        uint64_t vals[PT_BC_MAX_RECORD_VALS];
        uint32_t nvals = 0U;
        const uint8_t *blob = NULL;
        size_t blob_len = 0U;
        if (!pt_bc_decode_record(r, ab, is_unabbrev, &rc, vals, NULL, &nvals, &blob, &blob_len)) {
            return false;
        }

        if (rc == 7U) { /* MODULE_CODE_GLOBALVAR */
            if (ctx->has_strtab) {
                if (nvals >= 5U) {
                    uint64_t off = vals[0];
                    uint64_t len = vals[1];
                    uint64_t is_const = vals[3] & 1ULL;
                    uint32_t init_id = (uint32_t)vals[4];
                    if (is_const != 0ULL && init_id != 0U && off <= ctx->strtab_len && len <= ctx->strtab_len - off &&
                        pt_is_air_sampler_state_name((const char *)(ctx->strtab + off), (size_t)len)) {
                        pt_bc_record_target_init(ctx, init_id);
                    }
                }
            } else if (nvals >= 3U && (vals[1] & 1ULL) != 0ULL && vals[2] != 0ULL &&
                       ctx->legacy_gv_count < PT_BC_MAX_TARGETS) {
                ctx->legacy_gvs[ctx->legacy_gv_count].gv_val_idx = ctx->value_idx;
                ctx->legacy_gvs[ctx->legacy_gv_count].init_id = (uint32_t)vals[2];
                ctx->legacy_gv_count++;
            }
            ctx->value_idx++;
        } else if (rc == 8U || rc == 9U || rc == 14U || rc == 24U) {
            ctx->value_idx++;
        }
    }
    return false;
}

static uint32_t pt_bc_vbr_chunks(uint64_t val, uint32_t width) {
    if (width < 2U) {
        return 0U;
    }
    uint32_t payload = width - 1U;
    uint32_t chunks = 1U;
    uint64_t v = val >> payload;
    while (v != 0ULL) {
        chunks++;
        v >>= payload;
    }
    return chunks;
}

static bool pt_bc_write_vbr_in_place(uint8_t *buf, size_t bitpos, uint32_t width, uint64_t val, size_t expected_bits) {
    uint32_t chunks = (uint32_t)(expected_bits / (size_t)width);
    if (width < 2U || width > 32U || chunks == 0U || (size_t)chunks * (size_t)width != expected_bits ||
        pt_bc_vbr_chunks(val, width) > chunks) {
        return false;
    }
    uint64_t mask = (UINT64_C(1) << (width - 1U)) - 1ULL;
    uint64_t cont = UINT64_C(1) << (width - 1U);
    for (uint32_t c = 0U; c < chunks; c++) {
        uint64_t piece = val & mask;
        val >>= (width - 1U);
        if (c + 1U < chunks) {
            piece |= cont;
        }
        for (uint32_t i = 0U; i < width; i++) {
            size_t pos = bitpos + (size_t)i;
            if (((piece >> i) & 1ULL) != 0ULL) {
                buf[pos >> 3U] |= (uint8_t)(1U << (pos & 7U));
            } else {
                buf[pos >> 3U] &= (uint8_t)~(1U << (pos & 7U));
            }
        }
        bitpos += (size_t)width;
    }
    return val == 0ULL;
}

static bool pt_bc_write_fixed_in_place(uint8_t *buf, size_t bitpos, uint32_t width, uint64_t val,
                                       size_t expected_bits) {
    if (width == 0U || width > 64U || (size_t)width != expected_bits) {
        return false;
    }
    if (width < 64U && val >= (UINT64_C(1) << width)) {
        return false;
    }
    for (uint32_t i = 0U; i < width; i++) {
        size_t pos = bitpos + (size_t)i;
        if (((val >> i) & 1ULL) != 0ULL) {
            buf[pos >> 3U] |= (uint8_t)(1U << (pos & 7U));
        } else {
            buf[pos >> 3U] &= (uint8_t)~(1U << (pos & 7U));
        }
    }
    return true;
}

static bool pt_patch_air_sampler_constant(uint64_t old_u64, uint64_t *out_u64) {
    // AIR constexpr sampler bitmask (confirmed against metalfe-32023.922.4):
    // bit 9  (0x0200): mag_filter::linear
    // bit 11 (0x0800): min_filter::linear
    // bits 13..14 (0x6000): mip_filter (0=none, 0x2000=nearest, 0x4000=linear)
    uint64_t patched = old_u64 & ~(UINT64_C(0x0200) | UINT64_C(0x0800));
    if ((patched & UINT64_C(0x6000)) == UINT64_C(0x4000)) {
        patched = (patched & ~UINT64_C(0x6000)) | UINT64_C(0x2000);
    }
    if (patched == old_u64) {
        return false;
    }
    *out_u64 = patched;
    return true;
}

static bool pt_bc_can_write_vbr_in_place(uint32_t width, uint64_t val, size_t expected_bits) {
    uint32_t chunks = (uint32_t)(expected_bits / (size_t)width);
    return (width >= 2U && width <= 32U && chunks != 0U && (size_t)chunks * (size_t)width == expected_bits &&
            pt_bc_vbr_chunks(val, width) <= chunks);
}

static bool pt_bc_can_write_fixed_in_place(uint32_t width, uint64_t val, size_t expected_bits) {
    if (width == 0U || width > 64U || (size_t)width != expected_bits) {
        return false;
    }
    if (width < 64U && val >= (UINT64_C(1) << width)) {
        return false;
    }
    return true;
}

static void pt_bc_scan_ctx_reset(pt_bc_scan_ctx_t *ctx) {
    ctx->strtab = NULL;
    ctx->strtab_len = 0U;
    ctx->has_strtab = false;
    ctx->value_idx = 0U;
    ctx->target_init_count = 0U;
    ctx->legacy_gv_count = 0U;
    ctx->const_int_count = 0U;
    ctx->blockinfo.count = 0U;
    ctx->error = false;
}

static inline bool pt_bc_read_top_subblock(pt_bc_reader_t *r, uint32_t *out_sub_id, uint32_t *out_new_w,
                                           size_t *out_sub_end) {
    if ((r->bitpos & 31U) == 0U && r->bitpos <= r->total_bits && r->total_bits - r->bitpos >= 64U) {
        const uint8_t *p = r->buf + (r->bitpos >> 3U);
        uint32_t w0 = pt_read_le32(p);
        if ((w0 & 0x00002203U) == PT_BC_ENTER_SUBBLOCK) {
            uint32_t sub_id = (w0 >> 2U) & 0x7fU;
            uint32_t new_w = (w0 >> 10U) & 0x7U;
            uint32_t len_words = pt_read_le32(p + 4U);
            r->bitpos += 64U;
            if (len_words > (r->total_bits - r->bitpos) / 32U || new_w < 2U || new_w > 32U) {
                return false;
            }
            *out_sub_id = sub_id;
            *out_new_w = new_w;
            *out_sub_end = r->bitpos + (size_t)len_words * 32U;
            return true;
        }
    }
    uint64_t code = 0ULL;
    uint64_t sub_id = 0ULL;
    uint64_t new_w = 0ULL;
    uint64_t len_words = 0ULL;
    if (!pt_bc_read_bits(r, 2U, &code) || code != PT_BC_ENTER_SUBBLOCK || !pt_bc_read_vbr(r, 8U, &sub_id) ||
        !pt_bc_read_vbr(r, 4U, &new_w) || !pt_bc_align32(r) || !pt_bc_read_bits(r, 32U, &len_words) ||
        len_words > (r->total_bits - r->bitpos) / 32U || new_w < 2U || new_w > 32U) {
        return false;
    }
    *out_sub_id = (uint32_t)sub_id;
    *out_new_w = (uint32_t)new_w;
    *out_sub_end = r->bitpos + (size_t)len_words * 32U;
    return true;
}

static bool pt_rewrite_bitcode_slice_cow(const uint8_t *in_bytes, size_t in_len, size_t slice_off, size_t slice_len,
                                         pt_bc_scan_ctx_t **inout_ctx, uint8_t **inout_buf) {
    if (in_bytes == NULL || inout_ctx == NULL || inout_buf == NULL || slice_len < 8U || slice_off > in_len ||
        slice_len > in_len - slice_off) {
        return false;
    }
    const uint8_t *ro_slice = (*inout_buf != NULL) ? (*inout_buf + slice_off) : (in_bytes + slice_off);
    size_t stream_off = 0U;
    size_t stream_len = slice_len;
    if (pt_read_le32(ro_slice) == 0x0B17C0DEU) {
        if (slice_len < 20U) {
            return false;
        }
        uint32_t off = pt_read_le32(ro_slice + 8U);
        uint32_t sz = pt_read_le32(ro_slice + 12U);
        if (off < 20U || (size_t)off > slice_len || (size_t)sz > slice_len - (size_t)off) {
            return false;
        }
        stream_off = (size_t)off;
        stream_len = (size_t)sz;
    }
    if (stream_len < 8U || pt_read_le32(ro_slice + stream_off) != 0xDEC04342U) {
        return false;
    }

    const uint8_t *ro_stream = ro_slice + stream_off;
    size_t total_bits = stream_len * 8U;

    // Pass 1: locate STRTAB_BLOCK at top-level.
    bool saw_strtab = false;
    size_t strtab_start = 0U;
    size_t strtab_end = 0U;
    uint32_t strtab_w = 0U;
    pt_bc_reader_t r1 = {ro_stream, total_bits, 32U};
    while (r1.bitpos < r1.total_bits) {
        uint32_t sub_id = 0U;
        uint32_t new_w = 0U;
        size_t sub_end = 0U;
        if (!pt_bc_read_top_subblock(&r1, &sub_id, &new_w, &sub_end)) {
            return false;
        }
        if (sub_id == PT_BC_STRTAB_BLOCK_ID) {
            saw_strtab = true;
            strtab_start = r1.bitpos;
            strtab_end = sub_end;
            strtab_w = new_w;
            break;
        }
        r1.bitpos = sub_end;
    }

    if (*inout_ctx == NULL) {
        *inout_ctx = (pt_bc_scan_ctx_t *)malloc(sizeof(pt_bc_scan_ctx_t));
        if (*inout_ctx == NULL) {
            return false;
        }
    }
    pt_bc_scan_ctx_t *ctx = *inout_ctx;
    pt_bc_scan_ctx_reset(ctx);

    if (saw_strtab) {
        pt_bc_reader_t rs = {ro_stream, total_bits, strtab_start};
        if (!pt_bc_parse_strtab_block(&rs, strtab_w, strtab_end, ctx)) {
            return false;
        }
        if (ctx->has_strtab && memmem(ctx->strtab, ctx->strtab_len, "__air_sampler_state", 19U) == NULL) {
            return false;
        }
    }

    // Pass 2: walk MODULE_BLOCK to map @__air_sampler_state* initializers and CST_CODE_INTEGER locations.
    pt_bc_reader_t r2 = {ro_stream, total_bits, 32U};
    while (r2.bitpos < r2.total_bits) {
        uint32_t sub_id = 0U;
        uint32_t new_w = 0U;
        size_t sub_end = 0U;
        if (!pt_bc_read_top_subblock(&r2, &sub_id, &new_w, &sub_end)) {
            return false;
        }
        if (sub_id == PT_BC_MODULE_BLOCK_ID) {
            if (!pt_bc_parse_module_block(&r2, new_w, sub_end, ctx)) {
                return false;
            }
        }
        r2.bitpos = sub_end;
    }

    if (ctx->target_init_count == 0U || ctx->const_int_count == 0U) {
        return false;
    }

    bool slice_modified = false;
    for (uint32_t c = 0U; c < ctx->const_int_count; c++) {
        uint32_t vid = ctx->const_ints[c].val_idx;
        bool is_target = false;
        for (uint32_t t = 0U; t < ctx->target_init_count; t++) {
            if (ctx->target_inits[t] == vid) {
                is_target = true;
                break;
            }
        }
        if (!is_target) {
            continue;
        }
        const pt_bc_scalar_loc_t *loc = &ctx->const_ints[c].loc;
        uint64_t raw_old = loc->raw_u64;
        uint64_t u64_old = ((raw_old & 1ULL) != 0ULL) ? (0ULL - (raw_old >> 1U)) : (raw_old >> 1U);
        uint64_t u64_new = 0ULL;
        if (!pt_patch_air_sampler_constant(u64_old, &u64_new)) {
            continue;
        }
        bool neg = (u64_new & (UINT64_C(1) << 63U)) != 0ULL;
        uint64_t mag = neg ? (0ULL - u64_new) : u64_new;
        if (mag >= (UINT64_C(1) << 63U)) {
            continue;
        }
        uint64_t raw_new = (mag << 1U) | (neg ? 1ULL : 0ULL);
        bool can_write = false;
        if (loc->enc_kind == PT_BC_ENC_VBR) {
            can_write = pt_bc_can_write_vbr_in_place(loc->enc_width, raw_new, loc->bit_len);
        } else if (loc->enc_kind == PT_BC_ENC_FIXED) {
            can_write = pt_bc_can_write_fixed_in_place(loc->enc_width, raw_new, loc->bit_len);
        }
        if (!can_write) {
            continue;
        }
        if (*inout_buf == NULL) {
            *inout_buf = (uint8_t *)malloc(in_len);
            if (*inout_buf == NULL) {
                return false;
            }
            memcpy(*inout_buf, in_bytes, in_len);
        }
        uint8_t *rw_stream = *inout_buf + slice_off + stream_off;
        bool wrote = false;
        if (loc->enc_kind == PT_BC_ENC_VBR) {
            wrote = pt_bc_write_vbr_in_place(rw_stream, loc->bitpos, loc->enc_width, raw_new, loc->bit_len);
        } else if (loc->enc_kind == PT_BC_ENC_FIXED) {
            wrote = pt_bc_write_fixed_in_place(rw_stream, loc->bitpos, loc->enc_width, raw_new, loc->bit_len);
        }
        if (wrote) {
            slice_modified = true;
        }
    }
    return slice_modified;
}

static inline size_t pt_mtlb_slice_hash(uint64_t bc_sub, uint64_t bc_len, size_t ht_mask) {
    uint64_t h = (bc_sub * UINT64_C(0x9E3779B97F4A7C15)) ^ (bc_len * UINT64_C(0xBF58476D1CE4E5B9));
    h ^= (h >> 30U);
    return (size_t)h & ht_mask;
}

bool pt_metallib_rewrite_constexpr_samplers_nearest(const uint8_t *in_bytes, size_t in_len, uint8_t **out_bytes,
                                                    size_t *out_len) {
    if (out_bytes != NULL) {
        *out_bytes = NULL;
    }
    if (out_len != NULL) {
        *out_len = 0U;
    }
    if (in_bytes == NULL || out_bytes == NULL || out_len == NULL || in_len < 88U || in_len > PT_MTLB_MAX_SIZE ||
        memcmp(in_bytes, "MTLB", 4) != 0) {
        return false;
    }

    uint64_t fl_off = pt_read_le64(in_bytes + 24U);
    uint64_t fl_size = pt_read_le64(in_bytes + 32U);
    uint64_t bc_off = pt_read_le64(in_bytes + 72U);
    uint64_t bc_size = pt_read_le64(in_bytes + 80U);
    if (fl_off < 88ULL || fl_off > (uint64_t)in_len - 4ULL || fl_size < 4ULL || bc_off > (uint64_t)in_len ||
        bc_size > (uint64_t)in_len - bc_off) {
        return false;
    }

    uint64_t entries_start = fl_off + 4ULL;
    if (fl_off + 4ULL > (uint64_t)in_len) {
        return false;
    }
    uint64_t max_fl_avail = (uint64_t)in_len - entries_start;
    uint64_t entries_end = entries_start + (fl_size <= max_fl_avail ? fl_size : max_fl_avail);
    uint32_t entry_count = pt_read_le32(in_bytes + fl_off);
    if (entry_count == 0U || entry_count > PT_MTLB_MAX_ENTRIES) {
        return false;
    }

    pt_mtlb_entry_t *entries = (pt_mtlb_entry_t *)calloc(entry_count, sizeof(pt_mtlb_entry_t));
    if (entries == NULL) {
        return false;
    }

    uint32_t valid_entries = 0U;
    uint64_t pos = entries_start;
    for (uint32_t e = 0U; e < entry_count && pos + 4ULL <= entries_end; e++) {
        uint32_t entry_size = pt_read_le32(in_bytes + pos);
        if (entry_size < 4U || (uint64_t)entry_size > entries_end - pos) {
            break;
        }
        uint64_t tag_pos = pos + 4ULL;
        uint64_t entry_end = pos + (uint64_t)entry_size;
        pt_mtlb_entry_t cur;
        memset(&cur, 0, sizeof(cur));
        cur.bc_len = bc_size;
        bool has_mdsz = false;
        while (tag_pos + 4ULL <= entry_end) {
            if (memcmp(in_bytes + tag_pos, "ENDT", 4) == 0) {
                break;
            }
            if (tag_pos + 6ULL > entry_end) {
                break;
            }
            uint16_t tag_len = pt_read_le16(in_bytes + tag_pos + 4ULL);
            if (tag_pos + 6ULL + (uint64_t)tag_len > entry_end) {
                break;
            }
            if (memcmp(in_bytes + tag_pos, "HASH", 4) == 0 && tag_len == CC_SHA256_DIGEST_LENGTH) {
                cur.has_hash = true;
                cur.hash_off = (size_t)(tag_pos + 6ULL);
            } else if (memcmp(in_bytes + tag_pos, "OFFT", 4) == 0 && tag_len >= 24U) {
                cur.bc_sub = pt_read_le64(in_bytes + tag_pos + 6ULL + 16ULL);
            } else if (memcmp(in_bytes + tag_pos, "MDSZ", 4) == 0 && tag_len >= 8U) {
                cur.bc_len = pt_read_le64(in_bytes + tag_pos + 6ULL);
                has_mdsz = true;
            }
            tag_pos += 6ULL + (uint64_t)tag_len;
        }
        if (has_mdsz && cur.bc_len > 0ULL && cur.bc_sub <= bc_size && cur.bc_len <= bc_size - cur.bc_sub) {
            cur.leader_idx = valid_entries;
            entries[valid_entries++] = cur;
        }
        pos = entry_end;
    }

    if (valid_entries == 0U) {
        free(entries);
        return false;
    }

    size_t ht_cap = 64U;
    while (ht_cap < (size_t)valid_entries * 2U) {
        ht_cap <<= 1U;
    }
    uint32_t *ht = (uint32_t *)calloc(ht_cap, sizeof(uint32_t));
    if (ht == NULL) {
        free(entries);
        return false;
    }
    size_t ht_mask = ht_cap - 1U;

    pt_bc_scan_ctx_t *scan_ctx = NULL;
    uint8_t *buf = NULL;
    bool any_modified = false;
    for (uint32_t i = 0U; i < valid_entries; i++) {
        size_t slot = pt_mtlb_slice_hash(entries[i].bc_sub, entries[i].bc_len, ht_mask);
        bool already_processed = false;
        while (ht[slot] != 0U) {
            uint32_t prev = ht[slot] - 1U;
            if (entries[prev].bc_sub == entries[i].bc_sub && entries[prev].bc_len == entries[i].bc_len) {
                entries[i].modified = entries[prev].modified;
                entries[i].leader_idx = prev;
                already_processed = true;
                break;
            }
            slot = (slot + 1U) & ht_mask;
        }
        if (already_processed) {
            continue;
        }
        ht[slot] = i + 1U;
        size_t slice_off = (size_t)(bc_off + entries[i].bc_sub);
        if (pt_rewrite_bitcode_slice_cow(in_bytes, in_len, slice_off, (size_t)entries[i].bc_len, &scan_ctx, &buf)) {
            entries[i].modified = true;
            any_modified = true;
        }
    }

    free(scan_ctx);
    free(ht);

    if (!any_modified || buf == NULL) {
        free(buf);
        free(entries);
        return false;
    }

    for (uint32_t i = 0U; i < valid_entries; i++) {
        if (entries[i].modified && entries[i].has_hash && entries[i].hash_off + CC_SHA256_DIGEST_LENGTH <= in_len) {
            uint32_t leader = entries[i].leader_idx;
            if (!entries[leader].has_digest) {
                const uint8_t *slice = buf + (size_t)(bc_off + entries[leader].bc_sub);
                CC_SHA256(slice, (CC_LONG)entries[leader].bc_len, entries[leader].digest);
                entries[leader].has_digest = true;
            }
            memcpy(buf + entries[i].hash_off, entries[leader].digest, CC_SHA256_DIGEST_LENGTH);
        }
    }

    free(entries);
    *out_bytes = buf;
    *out_len = in_len;
    return true;
}
