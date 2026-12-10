#include "PTNetRuleCore.h"

#include <ctype.h>
#include <fnmatch.h>
#include <limits.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

#define PT_NET_DISABLED_PREFIX "#!OFF "
#define PT_NET_DISABLED_MARKER "#!OFF"

/* ---- Small Dynamic String Builder ---- */

typedef struct {
    char *data;
    size_t len;
    size_t cap;
    bool oom;
} pt_strbuf_t;

static void pt_sb_init(pt_strbuf_t *sb, size_t initial_cap) {
    sb->len = 0;
    sb->cap = (initial_cap > 0) ? initial_cap : 64U;
    sb->data = (char *)malloc(sb->cap);
    sb->oom = (sb->data == NULL);
    if (sb->data != NULL) {
        sb->data[0] = '\0';
    }
}

static void pt_sb_destroy(pt_strbuf_t *sb) {
    free(sb->data);
    sb->data = NULL;
    sb->len = 0;
    sb->cap = 0;
}

static bool pt_sb_ensure(pt_strbuf_t *sb, size_t extra) {
    if (sb->oom) {
        return false;
    }
    if (extra > SIZE_MAX - sb->len - 1U) {
        sb->oom = true;
        return false;
    }
    size_t needed = sb->len + extra + 1U;
    if (needed <= sb->cap) {
        return true;
    }
    size_t new_cap = sb->cap;
    while (new_cap < needed) {
        if (new_cap > SIZE_MAX / 2U) {
            sb->oom = true;
            return false;
        }
        new_cap *= 2U;
    }
    char *grown = (char *)realloc(sb->data, new_cap);
    if (grown == NULL) {
        sb->oom = true;
        return false;
    }
    sb->data = grown;
    sb->cap = new_cap;
    return true;
}

static void pt_sb_append_n(pt_strbuf_t *sb, const char *s, size_t n) {
    if (s == NULL || n == 0 || !pt_sb_ensure(sb, n)) {
        return;
    }
    memcpy(sb->data + sb->len, s, n);
    sb->len += n;
    sb->data[sb->len] = '\0';
}

static void pt_sb_append_str(pt_strbuf_t *sb, const char *s) {
    if (s != NULL) {
        pt_sb_append_n(sb, s, strlen(s));
    }
}

static void pt_sb_append_ch(pt_strbuf_t *sb, char ch) {
    if (!pt_sb_ensure(sb, 1U)) {
        return;
    }
    sb->data[sb->len++] = ch;
    sb->data[sb->len] = '\0';
}

static char *pt_sb_steal(pt_strbuf_t *sb) {
    if (sb->oom) {
        pt_sb_destroy(sb);
        return NULL;
    }
    char *out = sb->data;
    sb->data = NULL;
    sb->len = 0;
    sb->cap = 0;
    return out;
}

/* ---- String Helpers ---- */

static bool pt_is_ws(char c) {
    return c == ' ' || c == '\t' || c == '\r' || c == '\n';
}

static bool pt_is_hws(char c) {
    return c == ' ' || c == '\t';
}

static char pt_ascii_lower(char c) {
    if (c >= 'A' && c <= 'Z') {
        return (char)(c + ('a' - 'A'));
    }
    return c;
}

static void pt_trim_span(const char *s, size_t *out_start, size_t *out_len) {
    if (s == NULL) {
        *out_start = 0;
        *out_len = 0;
        return;
    }
    size_t len = strlen(s);
    size_t start = 0;
    while (start < len && pt_is_ws(s[start])) {
        start++;
    }
    size_t end = len;
    while (end > start && pt_is_ws(s[end - 1])) {
        end--;
    }
    *out_start = start;
    *out_len = end - start;
}

static size_t pt_copy_span(const char *src, size_t len, char *out_buf, size_t out_cap) {
    if (out_buf != NULL && out_cap > 0) {
        size_t n = (len < out_cap - 1U) ? len : (out_cap - 1U);
        if (n > 0 && src != NULL) {
            memcpy(out_buf, src, n);
        }
        out_buf[n] = '\0';
    }
    return len;
}

static char *pt_dup_span(const char *s, size_t len) {
    char *out = (char *)malloc(len + 1U);
    if (out == NULL) {
        return NULL;
    }
    if (len > 0 && s != NULL) {
        memcpy(out, s, len);
    }
    out[len] = '\0';
    return out;
}

static char *pt_dup_lower_span(const char *s, size_t len) {
    char *out = (char *)malloc(len + 1U);
    if (out == NULL) {
        return NULL;
    }
    for (size_t i = 0; i < len; i++) {
        out[i] = pt_ascii_lower(s[i]);
    }
    out[len] = '\0';
    return out;
}

static const char *pt_lower_span_buf(const char *s, size_t len, char *stack_buf, size_t stack_cap, char **out_heap) {
    *out_heap = NULL;
    if (s == NULL || len == 0) {
        return NULL;
    }
    char *dst = stack_buf;
    if (len >= stack_cap) {
        dst = (char *)malloc(len + 1U);
        if (dst == NULL) {
            return NULL;
        }
        *out_heap = dst;
    }
    for (size_t i = 0; i < len; i++) {
        dst[i] = pt_ascii_lower(s[i]);
    }
    dst[len] = '\0';
    return dst;
}

static bool pt_equals_ci_span(const char *a, size_t a_len, const char *lit) {
    size_t lit_len = strlen(lit);
    if (a_len != lit_len) {
        return false;
    }
    return strncasecmp(a, lit, lit_len) == 0;
}

static bool pt_starts_with(const char *s, size_t len, const char *prefix) {
    size_t p_len = strlen(prefix);
    return len >= p_len && memcmp(s, prefix, p_len) == 0;
}

static bool pt_has_disabled_marker_span(const char *trimmed, size_t len, size_t *out_body_start, size_t *out_body_len) {
    size_t m_len = sizeof(PT_NET_DISABLED_MARKER) - 1U;
    if (len < m_len || memcmp(trimmed, PT_NET_DISABLED_MARKER, m_len) != 0) {
        return false;
    }
    if (len == m_len) {
        *out_body_start = m_len;
        *out_body_len = 0;
        return true;
    }
    if (!pt_is_hws(trimmed[m_len])) {
        return false;
    }
    size_t b_start = m_len;
    while (b_start < len && pt_is_ws(trimmed[b_start])) {
        b_start++;
    }
    size_t b_end = len;
    while (b_end > b_start && pt_is_ws(trimmed[b_end - 1])) {
        b_end--;
    }
    *out_body_start = b_start;
    *out_body_len = b_end - b_start;
    return true;
}

static bool pt_is_comment_only_span(const char *s, size_t len) {
    if (len == 0) {
        return true;
    }
    if (s[0] == '#' || s[0] == ';' || pt_starts_with(s, len, "//") || pt_starts_with(s, len, "! ") ||
        pt_starts_with(s, len, "!\t") || pt_starts_with(s, len, "![")) {
        return true;
    }
    if (len == 1 && s[0] == '!') {
        return true;
    }
    return false;
}

/* ---- Public Line Metadata Utilities ---- */

bool pt_net_rule_is_enabled(const char *raw_line) {
    size_t start = 0;
    size_t len = 0;
    pt_trim_span(raw_line, &start, &len);
    size_t dummy_s = 0;
    size_t dummy_l = 0;
    return !pt_has_disabled_marker_span(raw_line ? raw_line + start : "", len, &dummy_s, &dummy_l);
}

size_t pt_net_rule_active_body(const char *raw_line, char *out_buf, size_t out_cap) {
    size_t start = 0;
    size_t len = 0;
    pt_trim_span(raw_line, &start, &len);
    const char *trimmed = (raw_line != NULL) ? (raw_line + start) : "";
    size_t b_start = 0;
    size_t b_len = 0;
    if (pt_has_disabled_marker_span(trimmed, len, &b_start, &b_len)) {
        return pt_copy_span(trimmed + b_start, b_len, out_buf, out_cap);
    }
    return pt_copy_span(trimmed, len, out_buf, out_cap);
}

bool pt_net_rule_is_importable(const char *raw_line) {
    size_t start = 0;
    size_t len = 0;
    pt_trim_span(raw_line, &start, &len);
    if (len == 0) {
        return false;
    }
    const char *trimmed = raw_line + start;
    size_t b_start = 0;
    size_t b_len = 0;
    if (pt_has_disabled_marker_span(trimmed, len, &b_start, &b_len)) {
        return b_len > 0 && !pt_is_comment_only_span(trimmed + b_start, b_len);
    }
    return !pt_is_comment_only_span(trimmed, len);
}

size_t pt_net_rule_strip_inline_comment(const char *raw_line, char *out_buf, size_t out_cap) {
    if (raw_line == NULL) {
        return pt_copy_span("", 0, out_buf, out_cap);
    }
    size_t len = strlen(raw_line);
    bool escaped = false;
    int cls_depth = 0;
    size_t cut = len;
    for (size_t idx = 0; idx < len; idx++) {
        char ch = raw_line[idx];
        if (escaped) {
            escaped = false;
            continue;
        }
        if (ch == '\\') {
            escaped = true;
            continue;
        }
        if (cls_depth > 0) {
            if (ch == ']') {
                cls_depth--;
            }
            continue;
        }
        if (ch == '[') {
            cls_depth++;
            continue;
        }
        bool at_boundary = (idx == 0 || pt_is_hws(raw_line[idx - 1]));
        if (at_boundary) {
            if (ch == '#') {
                bool prefix_ws = true;
                for (size_t p = 0; p < idx; p++) {
                    if (!pt_is_hws(raw_line[p])) {
                        prefix_ws = false;
                        break;
                    }
                }
                if (prefix_ws) {
                    size_t bs = 0;
                    size_t bl = 0;
                    if (pt_has_disabled_marker_span(raw_line + idx, len - idx, &bs, &bl)) {
                        continue;
                    }
                }
                cut = idx;
                break;
            }
            if (ch == '/' && idx + 1U < len && raw_line[idx + 1U] == '/') {
                cut = idx;
                break;
            }
        }
    }
    size_t t_start = 0;
    while (t_start < cut && pt_is_ws(raw_line[t_start])) {
        t_start++;
    }
    size_t t_end = cut;
    while (t_end > t_start && pt_is_ws(raw_line[t_end - 1])) {
        t_end--;
    }
    return pt_copy_span(raw_line + t_start, t_end - t_start, out_buf, out_cap);
}

/* ---- Token & Pattern Parsing Helpers ---- */

typedef struct {
    bool is_allow;
    bool sets_mitm;
    pt_net_rule_action_t action;
} pt_parsed_action_t;

static bool pt_parse_action_token_span(const char *tok, size_t len, pt_parsed_action_t *io_act) {
    while (len > 0 && pt_is_ws(*tok)) {
        tok++;
        len--;
    }
    while (len > 0 && pt_is_ws(tok[len - 1])) {
        len--;
    }
    if (len == 0) {
        return false;
    }
    if (pt_equals_ci_span(tok, len, "DIRECT") || pt_equals_ci_span(tok, len, "ALLOW")) {
        io_act->is_allow = true;
        if (!io_act->sets_mitm) {
            io_act->action = PT_NET_ACTION_ALLOW;
        }
        return true;
    }
    if (pt_equals_ci_span(tok, len, "MITM") || pt_equals_ci_span(tok, len, "DECRYPT")) {
        io_act->sets_mitm = true;
        io_act->is_allow = false;
        io_act->action = PT_NET_ACTION_MITM_DECRYPT;
        return true;
    }
    if (pt_equals_ci_span(tok, len, "NO-MITM") || pt_equals_ci_span(tok, len, "PASSTHROUGH") ||
        pt_equals_ci_span(tok, len, "BYPASS-MITM")) {
        io_act->sets_mitm = true;
        io_act->is_allow = false;
        io_act->action = PT_NET_ACTION_MITM_BYPASS;
        return true;
    }
    if (pt_equals_ci_span(tok, len, "MOCK-200") || pt_equals_ci_span(tok, len, "MOCK200") ||
        pt_equals_ci_span(tok, len, "REJECT-DICT") || pt_equals_ci_span(tok, len, "REJECT-200") ||
        pt_equals_ci_span(tok, len, "REJECT-EMPTY")) {
        if (!io_act->sets_mitm) {
            io_act->action = PT_NET_ACTION_BLOCK_MOCK200;
        }
        return true;
    }
    if (pt_equals_ci_span(tok, len, "REJECT-DROP") || pt_equals_ci_span(tok, len, "REJECT-ERROR") ||
        pt_equals_ci_span(tok, len, "REJECT-NO-DROP") || pt_equals_ci_span(tok, len, "FAIL")) {
        if (!io_act->sets_mitm) {
            io_act->action = PT_NET_ACTION_BLOCK_FAIL;
        }
        return true;
    }
    if (pt_equals_ci_span(tok, len, "REJECT") || pt_equals_ci_span(tok, len, "BLOCK") ||
        pt_equals_ci_span(tok, len, "PROXY") || pt_equals_ci_span(tok, len, "REJECT-TINYGIF")) {
        if (!io_act->sets_mitm) {
            io_act->action = PT_NET_ACTION_BLOCK_DEFAULT;
        }
        return true;
    }
    if (pt_equals_ci_span(tok, len, "NO-RESOLVE") || pt_equals_ci_span(tok, len, "PRE-MATCH") ||
        pt_equals_ci_span(tok, len, "EXTENDED-MATCHING")) {
        return true;
    }
    return false;
}

size_t pt_net_rule_normalize_plain_host(const char *raw_host, bool exact_only, char *out_buf, size_t out_cap) {
    if (raw_host == NULL) {
        return pt_copy_span("", 0, out_buf, out_cap);
    }
    size_t start = 0;
    size_t len = 0;
    pt_trim_span(raw_host, &start, &len);
    char *tmp = pt_dup_lower_span(raw_host + start, len);
    if (tmp == NULL) {
        return pt_copy_span("", 0, out_buf, out_cap);
    }
    size_t t_len = len;
    while (t_len > 0 && tmp[t_len - 1] == '^') {
        tmp[--t_len] = '\0';
    }
    if (t_len > 0 && tmp[0] != '[') {
        char *colon = strchr(tmp, ':');
        if (colon != NULL) {
            *colon = '\0';
            t_len = (size_t)(colon - tmp);
        }
    }
    size_t written = 0;
    if (t_len == 0) {
        written = pt_copy_span("", 0, out_buf, out_cap);
    } else if (exact_only) {
        const char *h = (tmp[0] == '.') ? (tmp + 1) : tmp;
        size_t h_len = strlen(h);
        if (h_len == 0) {
            written = pt_copy_span("", 0, out_buf, out_cap);
        } else {
            pt_strbuf_t sb;
            pt_sb_init(&sb, h_len + 2U);
            pt_sb_append_ch(&sb, '=');
            pt_sb_append_n(&sb, h, h_len);
            written = sb.oom ? 0 : pt_copy_span(sb.data, sb.len, out_buf, out_cap);
            pt_sb_destroy(&sb);
        }
    } else if (t_len >= 2U && tmp[0] == '*' && tmp[1] == '.') {
        written = pt_copy_span(tmp + 1, t_len - 1U, out_buf, out_cap);
    } else {
        written = pt_copy_span(tmp, t_len, out_buf, out_cap);
    }
    free(tmp);
    return written;
}

static char *pt_normalize_plain_host_alloc(const char *raw_host, bool exact_only) {
    size_t raw_len = (raw_host != NULL) ? strlen(raw_host) : 0;
    size_t cap = raw_len + 4U;
    char *buf = (char *)malloc(cap);
    if (buf == NULL) {
        return NULL;
    }
    size_t out_len = pt_net_rule_normalize_plain_host(raw_host, exact_only, buf, cap);
    if (out_len == 0) {
        free(buf);
        return NULL;
    }
    return buf;
}

/* ---- Classification & Normalization ---- */

bool pt_net_rule_classify_line(const char *raw_line, pt_net_rule_meta_t *out_meta) {
    if (out_meta == NULL) {
        return false;
    }
    memset(out_meta, 0, sizeof(*out_meta));
    out_meta->action = PT_NET_ACTION_BLOCK_DEFAULT;
    out_meta->kind = PT_NET_KIND_DOMAIN;

    if (raw_line == NULL) {
        out_meta->is_enabled = true;
        return false;
    }

    out_meta->is_enabled = pt_net_rule_is_enabled(raw_line);
    pt_net_rule_active_body(raw_line, out_meta->body, sizeof(out_meta->body));

    char expr_buf[1024];
    pt_net_rule_strip_inline_comment(out_meta->body, expr_buf, sizeof(expr_buf));
    const char *expr = expr_buf;
    size_t expr_len = strlen(expr);

    bool is_allow = false;
    if (pt_starts_with(expr, expr_len, "@@")) {
        size_t s = 2;
        while (s < expr_len && pt_is_hws(expr[s])) {
            s++;
        }
        if (s < expr_len) {
            is_allow = true;
            expr += s;
            expr_len -= s;
        }
    } else if (expr_len > 0 && expr[0] == '!' && !pt_starts_with(expr, expr_len, "! ") &&
               !pt_starts_with(expr, expr_len, "!\t") && !pt_starts_with(expr, expr_len, "![")) {
        size_t s = 1;
        while (s < expr_len && pt_is_hws(expr[s])) {
            s++;
        }
        if (s < expr_len) {
            is_allow = true;
            expr += s;
            expr_len -= s;
        }
    }

    pt_parsed_action_t pact = {.is_allow = is_allow,
                               .sets_mitm = false,
                               .action = is_allow ? PT_NET_ACTION_ALLOW : PT_NET_ACTION_BLOCK_DEFAULT};

    const char *first_comma = (expr_len > 0) ? (const char *)memchr(expr, ',', expr_len) : NULL;
    if (first_comma != NULL) {
        size_t k_start = 0;
        size_t k_len = (size_t)(first_comma - expr);
        while (k_start < k_len && pt_is_hws(expr[k_start])) {
            k_start++;
        }
        while (k_len > k_start && pt_is_hws(expr[k_len - 1])) {
            k_len--;
        }
        const char *k_ptr = expr + k_start;
        size_t kind_len = k_len - k_start;

        bool is_regex_kind =
            pt_equals_ci_span(k_ptr, kind_len, "URL-REGEX") || pt_equals_ci_span(k_ptr, kind_len, "REGEX");
        bool is_domain_exact =
            pt_equals_ci_span(k_ptr, kind_len, "DOMAIN") || pt_equals_ci_span(k_ptr, kind_len, "HOST");
        bool is_domain_suffix =
            pt_equals_ci_span(k_ptr, kind_len, "DOMAIN-SUFFIX") || pt_equals_ci_span(k_ptr, kind_len, "HOST-SUFFIX");
        bool is_domain_keyword =
            pt_equals_ci_span(k_ptr, kind_len, "DOMAIN-KEYWORD") || pt_equals_ci_span(k_ptr, kind_len, "HOST-KEYWORD");

        if (is_regex_kind || is_domain_exact || is_domain_suffix || is_domain_keyword) {
            const char *p = first_comma + 1;
            const char *end = expr + expr_len;
            const char *seg_start = p;
            int idx = 0;
            while (p <= end) {
                if (p == end || *p == ',') {
                    if (idx >= 1) {
                        pt_parse_action_token_span(seg_start, (size_t)(p - seg_start), &pact);
                    }
                    idx++;
                    seg_start = p + 1;
                }
                p++;
            }
            if (is_regex_kind) {
                out_meta->kind = PT_NET_KIND_REGEX;
            } else if (is_domain_suffix) {
                out_meta->kind = PT_NET_KIND_SUFFIX;
            } else if (is_domain_keyword) {
                out_meta->kind = PT_NET_KIND_KEYWORD;
            } else {
                out_meta->kind = PT_NET_KIND_DOMAIN;
            }
        } else {
            /* Plain rule with optional trailing ,ACTION */
            const char *p = first_comma + 1;
            const char *end = expr + expr_len;
            const char *seg_start = p;
            while (p <= end) {
                if (p == end || *p == ',') {
                    pt_parse_action_token_span(seg_start, (size_t)(p - seg_start), &pact);
                    seg_start = p + 1;
                }
                p++;
            }
            if (expr_len > 0 && expr[0] != '^' && memchr(expr, '/', (size_t)(first_comma - expr)) != NULL) {
                out_meta->kind = PT_NET_KIND_URL;
            } else if (pt_starts_with(expr, (size_t)(first_comma - expr), "*.") ||
                       (first_comma > expr && expr[0] == '.')) {
                out_meta->kind = PT_NET_KIND_SUFFIX;
            } else {
                out_meta->kind = PT_NET_KIND_DOMAIN;
            }
        }
    } else if ((expr_len > 0 && expr[0] == '^') || (expr_len > 2 && expr[0] == '/' && expr[expr_len - 1] == '/')) {
        out_meta->kind = PT_NET_KIND_REGEX;
    } else if (expr_len > 0 && memchr(expr, '/', expr_len) != NULL) {
        out_meta->kind = PT_NET_KIND_URL;
    } else if (pt_starts_with(expr, expr_len, "*.") || (expr_len > 0 && expr[0] == '.')) {
        out_meta->kind = PT_NET_KIND_SUFFIX;
    } else {
        out_meta->kind = PT_NET_KIND_DOMAIN;
    }

    out_meta->is_allow = pact.is_allow;
    out_meta->action = pact.action;
    return true;
}

size_t pt_net_rule_normalize_allow(const char *raw_line, char *out_buf, size_t out_cap) {
    if (raw_line == NULL) {
        return pt_copy_span("@@", 2, out_buf, out_cap);
    }
    pt_net_rule_meta_t meta;
    pt_net_rule_classify_line(raw_line, &meta);
    if (meta.is_allow) {
        return pt_copy_span(raw_line, strlen(raw_line), out_buf, out_cap);
    }
    pt_strbuf_t sb;
    pt_sb_init(&sb, strlen(meta.body) + 16U);
    if (!meta.is_enabled) {
        pt_sb_append_str(&sb, PT_NET_DISABLED_PREFIX);
    }
    pt_sb_append_str(&sb, "@@");
    pt_sb_append_str(&sb, meta.body);
    size_t written = sb.oom ? 0 : pt_copy_span(sb.data, sb.len, out_buf, out_cap);
    pt_sb_destroy(&sb);
    return written;
}

/* ---- Regex Escaping & Adblock Compiler ---- */

static void pt_append_escaped_regex_ch(pt_strbuf_t *sb, char ch, bool star_wildcard, bool wildcard_no_slash,
                                       bool caret_sep) {
    if (ch == '*' && star_wildcard) {
        pt_sb_append_str(sb, wildcard_no_slash ? "[^/?#:]*" : ".*");
        return;
    }
    if (ch == '^' && caret_sep) {
        pt_sb_append_str(sb, "(?:$|[/?#&])");
        return;
    }
    switch (ch) {
    case '\\':
    case '^':
    case '$':
    case '.':
    case '|':
    case '?':
    case '*':
    case '+':
    case '(':
    case ')':
    case '[':
    case ']':
    case '{':
    case '}':
        pt_sb_append_ch(sb, '\\');
        pt_sb_append_ch(sb, ch);
        break;
    default:
        pt_sb_append_ch(sb, ch);
        break;
    }
}

static bool pt_is_valid_scheme_regex_char(unsigned char ch) {
    return (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '^' || ch == '+' ||
           ch == '-' || ch == '?' || ch == '(' || ch == ')' || ch == ':' || ch == '|' || ch == '[' || ch == ']';
}

static void pt_compile_adblock_anchor(const char *after_pipes, const pt_net_regex_ops_t *regex_ops, void **out_regex,
                                      char **out_pure_host, char **out_authority_host) {
    *out_regex = NULL;
    *out_pure_host = NULL;
    *out_authority_host = NULL;

    size_t start = 0;
    size_t len = 0;
    pt_trim_span(after_pipes, &start, &len);
    if (len == 0) {
        return;
    }
    char *s = pt_dup_span(after_pipes + start, len);
    if (s == NULL) {
        return;
    }

    char *last_dollar = strrchr(s, '$');
    if (last_dollar != NULL && last_dollar[1] != '\0') {
        const char *opt = last_dollar + 1;
        bool all_opt = true;
        bool has_alpha = false;
        for (size_t i = 0; opt[i] != '\0'; i++) {
            unsigned char ch = (unsigned char)opt[i];
            if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')) {
                has_alpha = true;
            } else if (!((ch >= '0' && ch <= '9') || ch == ',' || ch == '~' || ch == '=' || ch == '-')) {
                all_opt = false;
                break;
            }
        }
        if (all_opt && has_alpha) {
            *last_dollar = '\0';
        }
    }
    if (s[0] == '\0') {
        free(s);
        return;
    }

    char *sep = strpbrk(s, "/?");
    if (sep == NULL) {
        *out_pure_host = pt_normalize_plain_host_alloc(s, false);
        free(s);
        return;
    }

    size_t auth_len = (size_t)(sep - s);
    char *auth_raw = pt_dup_span(s, auth_len);
    char *path_part = pt_dup_span(sep, strlen(sep));
    free(s);
    if (auth_raw == NULL || path_part == NULL) {
        free(auth_raw);
        free(path_part);
        return;
    }

    while (auth_len > 0 && auth_raw[auth_len - 1] == '^') {
        auth_raw[--auth_len] = '\0';
    }
    *out_authority_host = pt_normalize_plain_host_alloc(auth_raw, false);

    char *auth_lower = pt_dup_lower_span(auth_raw, auth_len);
    free(auth_raw);
    if (auth_lower == NULL) {
        free(path_part);
        free(*out_authority_host);
        *out_authority_host = NULL;
        return;
    }

    char *explicit_port = NULL;
    if (auth_lower[0] != '[') {
        char *colon = strchr(auth_lower, ':');
        if (colon != NULL && colon[1] != '\0') {
            bool all_digits = true;
            for (const char *d = colon + 1; *d != '\0'; d++) {
                if (*d < '0' || *d > '9') {
                    all_digits = false;
                    break;
                }
            }
            if (all_digits) {
                explicit_port = pt_dup_span(colon + 1, strlen(colon + 1));
                *colon = '\0';
            }
        }
    }

    if (regex_ops == NULL || regex_ops->compile == NULL) {
        free(auth_lower);
        free(explicit_port);
        free(path_part);
        return;
    }

    pt_strbuf_t pat;
    pt_sb_init(&pat, 128U);
    pt_sb_append_str(&pat, "^[a-z][a-z0-9+.-]*://(?:[^/?#:]*\\.)?");
    const char *host_body = auth_lower;
    if (strncmp(host_body, "*.", 2) == 0) {
        host_body += 2;
    } else if (host_body[0] == '.') {
        host_body += 1;
    }
    for (size_t i = 0; host_body[i] != '\0'; i++) {
        pt_append_escaped_regex_ch(&pat, host_body[i], true, true, false);
    }
    if (explicit_port != NULL) {
        pt_sb_append_ch(&pat, ':');
        pt_sb_append_str(&pat, explicit_port);
    } else {
        pt_sb_append_str(&pat, "(?::\\d+)?");
    }

    size_t p_len = strlen(path_part);
    bool end_anchor = false;
    if (p_len > 0 && path_part[p_len - 1] == '$') {
        end_anchor = true;
        path_part[--p_len] = '\0';
    }
    for (size_t i = 0; i < p_len; i++) {
        pt_append_escaped_regex_ch(&pat, path_part[i], true, false, true);
    }
    if (end_anchor) {
        pt_sb_append_ch(&pat, '$');
    }

    char *pat_str = pt_sb_steal(&pat);
    if (pat_str != NULL) {
        *out_regex = regex_ops->compile(pat_str, regex_ops->ctx);
        free(pat_str);
    }
    free(auth_lower);
    free(explicit_port);
    free(path_part);
}

static char *pt_extract_host_pattern_from_allow_url(const char *rule, bool *io_hostless) {
    if (rule == NULL || rule[0] == '\0' || rule[0] == '/' || strncmp(rule, "*/", 2) == 0 || rule[0] == '?') {
        *io_hostless = true;
        return NULL;
    }
    const char *rest = rule;
    bool anchored_host = false;
    const char *first_slash = strchr(rule, '/');
    const char *scheme = strstr(rule, "://");
    if (scheme != NULL && (first_slash == NULL || scheme < first_slash)) {
        rest = scheme + 3;
        anchored_host = true;
    } else if (strncmp(rule, "||", 2) == 0 || strncmp(rule, "//", 2) == 0) {
        rest = rule + 2;
        anchored_host = true;
    }

    const char *slash = strchr(rest, '/');
    size_t auth_len = (slash != NULL) ? (size_t)(slash - rest) : strlen(rest);
    char *auth = pt_dup_span(rest, auth_len);
    if (auth == NULL) {
        *io_hostless = true;
        return NULL;
    }
    while (auth_len > 0 && auth[auth_len - 1] == '^') {
        auth[--auth_len] = '\0';
    }
    char *at = strrchr(auth, '@');
    if (at != NULL) {
        size_t tail_len = strlen(at + 1);
        memmove(auth, at + 1, tail_len + 1U);
        auth_len = tail_len;
    }
    if (auth[0] != '[') {
        char *colon = strchr(auth, ':');
        if (colon != NULL) {
            *colon = '\0';
            auth_len = (size_t)(colon - auth);
        }
    }
    bool has_non_star = false;
    for (size_t i = 0; i < auth_len; i++) {
        if (auth[i] != '*') {
            has_non_star = true;
            break;
        }
    }
    if (auth_len == 0 || !has_non_star) {
        free(auth);
        *io_hostless = true;
        return NULL;
    }
    if (!anchored_host && auth[0] != '*') {
        char *prefixed = (char *)malloc(auth_len + 2U);
        if (prefixed != NULL) {
            prefixed[0] = '*';
            memcpy(prefixed + 1, auth, auth_len + 1U);
        }
        free(auth);
        return prefixed;
    }
    return auth;
}

static void *pt_build_dns_exempt_regex(const char *pattern, const pt_net_regex_ops_t *regex_ops, bool *io_hostless) {
    if (pattern == NULL || pattern[0] == '\0' || pattern[0] == '/' || strncmp(pattern, "^/", 2) == 0) {
        *io_hostless = true;
        return NULL;
    }
    size_t len = strlen(pattern);
    size_t scan_start = 0;
    bool has_scheme = false;
    const char *scheme = strstr(pattern, "://");
    if (scheme != NULL) {
        size_t scheme_loc = (size_t)(scheme - pattern);
        bool safe_before = (scheme_loc > 0);
        bool esc = false;
        int p_depth = 0;
        int c_depth = 0;
        for (size_t idx = 0; idx < scheme_loc; idx++) {
            unsigned char ch = (unsigned char)pattern[idx];
            if (esc) {
                esc = false;
                if (ch != '+' && ch != '-') {
                    safe_before = false;
                    break;
                }
                continue;
            }
            if (ch == '\\') {
                esc = true;
                continue;
            }
            if (c_depth > 0) {
                if (ch == ']') {
                    c_depth--;
                }
                if (!pt_is_valid_scheme_regex_char(ch)) {
                    safe_before = false;
                    break;
                }
                continue;
            }
            if (ch == '[') {
                c_depth++;
                continue;
            }
            if (ch == '(') {
                p_depth++;
                continue;
            }
            if (ch == ')') {
                if (p_depth == 0) {
                    safe_before = false;
                    break;
                }
                p_depth--;
                continue;
            }
            if ((ch == '|' && p_depth == 0) || !pt_is_valid_scheme_regex_char(ch)) {
                safe_before = false;
                break;
            }
        }
        if (safe_before && !esc && p_depth == 0 && c_depth == 0) {
            has_scheme = true;
            scan_start = scheme_loc + 3U;
        } else {
            *io_hostless = true;
            return NULL;
        }
    }

    bool esc = false;
    int p_depth = 0;
    int c_depth = 0;
    size_t cut_pos = SIZE_MAX;
    bool unsafe_auth = false;
    for (size_t idx = scan_start; idx < len; idx++) {
        char ch = pattern[idx];
        if (esc) {
            esc = false;
            continue;
        }
        if (ch == '\\') {
            esc = true;
            continue;
        }
        if (c_depth > 0) {
            if (ch == ':') {
                unsafe_auth = true;
            }
            if (ch == ']') {
                c_depth--;
            }
            continue;
        }
        if (ch == '[') {
            c_depth++;
            continue;
        }
        if (ch == '(') {
            p_depth++;
            continue;
        }
        if (ch == ')') {
            if (p_depth == 0) {
                unsafe_auth = true;
                break;
            }
            p_depth--;
            continue;
        }
        if (ch == '@') {
            unsafe_auth = true;
            break;
        }
        if (ch == '/') {
            if (p_depth == 0) {
                cut_pos = idx;
                break;
            } else {
                unsafe_auth = true;
                break;
            }
        }
    }
    if (unsafe_auth || esc || p_depth != 0 || c_depth != 0) {
        *io_hostless = true;
        return NULL;
    }

    size_t auth_end = (cut_pos != SIZE_MAX) ? cut_pos : len;
    if (auth_end <= scan_start) {
        *io_hostless = true;
        return NULL;
    }

    const char *auth = pattern + scan_start;
    size_t a_len = auth_end - scan_start;
    pt_strbuf_t clean_host;
    pt_sb_init(&clean_host, a_len + 16U);
    bool stripped_trailing_port = false;
    int g_depth = 0;
    int cls_depth = 0;
    size_t idx = 0;

    while (idx < a_len) {
        char ch = auth[idx];
        bool is_port_colon = false;
        size_t after_colon_idx = idx;

        if (ch == '\\') {
            if (idx + 1U >= a_len) {
                pt_sb_destroy(&clean_host);
                *io_hostless = true;
                return NULL;
            }
            char next = auth[idx + 1U];
            if (cls_depth == 0 && next == ':') {
                is_port_colon = true;
                after_colon_idx = idx + 2U;
            } else {
                pt_sb_append_ch(&clean_host, '\\');
                pt_sb_append_ch(&clean_host, next);
                idx += 2U;
                continue;
            }
        } else if (cls_depth > 0) {
            if (ch == ']') {
                cls_depth--;
            }
            pt_sb_append_ch(&clean_host, ch);
            idx++;
            continue;
        } else if (ch == '[') {
            cls_depth++;
            pt_sb_append_ch(&clean_host, '[');
            idx++;
            continue;
        } else if (ch == '(') {
            g_depth++;
            pt_sb_append_ch(&clean_host, '(');
            idx++;
            if (idx < a_len && auth[idx] == '?') {
                pt_sb_append_ch(&clean_host, '?');
                idx++;
                if (idx >= a_len) {
                    pt_sb_destroy(&clean_host);
                    *io_hostless = true;
                    return NULL;
                }
                char qch = auth[idx];
                if (qch == '=' || qch == '!' || qch == '<') {
                    pt_sb_destroy(&clean_host);
                    *io_hostless = true;
                    return NULL;
                }
                while (idx < a_len) {
                    char fch = auth[idx];
                    if ((fch >= 'a' && fch <= 'z') || (fch >= 'A' && fch <= 'Z') || fch == '-') {
                        pt_sb_append_ch(&clean_host, fch);
                        idx++;
                    } else {
                        break;
                    }
                }
                if (idx < a_len && auth[idx] == ':') {
                    pt_sb_append_ch(&clean_host, ':');
                    idx++;
                }
            }
            continue;
        } else if (ch == ')') {
            if (g_depth > 0) {
                g_depth--;
            }
            pt_sb_append_ch(&clean_host, ')');
            idx++;
            continue;
        } else if (ch == ':') {
            is_port_colon = true;
            after_colon_idx = idx + 1U;
        }

        if (is_port_colon) {
            int base_depth = g_depth;
            idx = after_colon_idx;
            bool port_esc = false;
            int port_cls_depth = 0;
            while (idx < a_len) {
                char pch = auth[idx];
                if (port_esc) {
                    port_esc = false;
                    idx++;
                    continue;
                }
                if (pch == '\\') {
                    port_esc = true;
                    idx++;
                    continue;
                }
                if (port_cls_depth > 0) {
                    if (pch == ']') {
                        port_cls_depth--;
                    }
                    idx++;
                    continue;
                }
                if (pch == '[') {
                    port_cls_depth++;
                    idx++;
                    continue;
                }
                if (pch == '(') {
                    g_depth++;
                    idx++;
                    continue;
                }
                if (pch == ')') {
                    if (g_depth == base_depth) {
                        break;
                    }
                    g_depth--;
                    idx++;
                    continue;
                }
                if (g_depth == base_depth && (pch == '|' || pch == '$')) {
                    break;
                }
                idx++;
            }
            if (base_depth == 0 && (idx == a_len || (idx < a_len && auth[idx] == '$'))) {
                stripped_trailing_port = true;
            }
            continue;
        }

        pt_sb_append_ch(&clean_host, ch);
        idx++;
    }

    if (clean_host.len == 0 || clean_host.oom) {
        pt_sb_destroy(&clean_host);
        *io_hostless = true;
        return NULL;
    }

    if (regex_ops == NULL || regex_ops->compile == NULL || regex_ops->matches == NULL) {
        pt_sb_destroy(&clean_host);
        *io_hostless = true;
        return NULL;
    }

    bool right_bounded = (cut_pos != SIZE_MAX || stripped_trailing_port);
    pt_strbuf_t compiled_pat;
    pt_sb_init(&compiled_pat, clean_host.len + 48U);
    if (has_scheme) {
        pt_sb_append_str(&compiled_pat, "^(?:https?://)?");
        pt_sb_append_n(&compiled_pat, clean_host.data, clean_host.len);
        if (right_bounded) {
            pt_sb_append_str(&compiled_pat, "(?:$|[:/])");
        }
    } else {
        pt_sb_append_n(&compiled_pat, clean_host.data, clean_host.len);
        if (right_bounded) {
            pt_sb_append_str(&compiled_pat, "(?:$|[:/])");
        }
    }
    pt_sb_destroy(&clean_host);

    char *pat_str = pt_sb_steal(&compiled_pat);
    if (pat_str == NULL) {
        *io_hostless = true;
        return NULL;
    }
    void *host_re = regex_ops->compile(pat_str, regex_ops->ctx);
    free(pat_str);
    if (host_re == NULL) {
        *io_hostless = true;
        return NULL;
    }

    static const char *const kCanaries[3] = {"https://__playtools_canary_host__.invalid/",
                                             "http://__playtools_canary_host__.invalid/",
                                             "__playtools_canary_host__.invalid/"};
    for (size_t i = 0; i < 3; i++) {
        if (regex_ops->matches(host_re, kCanaries[i], regex_ops->ctx)) {
            if (regex_ops->release != NULL) {
                regex_ops->release(host_re, regex_ops->ctx);
            }
            *io_hostless = true;
            return NULL;
        }
    }
    return host_re;
}

/* ---- Compiled Rule Set Structures & Hash Map ---- */

typedef struct {
    char *key;
    uint32_t hash;
    int32_t order_idx;
    int32_t raw_index;
    pt_net_rule_action_t action;
    bool occupied;
} pt_host_slot_t;

typedef struct {
    pt_host_slot_t *slots;
    size_t cap;
    size_t count;
} pt_host_map_t;

typedef enum {
    PT_WC_ASCII_GLOB = 0,
    PT_WC_PREFIX = 1,   /* <lit>* (single trailing '*') */
    PT_WC_SUFFIX = 2,   /* *<lit> (single leading '*') */
    PT_WC_CONTAINS = 3, /* *<lit>* (leading and trailing '*') */
    PT_WC_FNMATCH = 4,  /* contains '[' or '\\' */
} pt_wildcard_kind_t;

typedef struct {
    char *pattern;
    size_t pattern_len;
    int32_t order_idx;
    int32_t raw_index;
    pt_net_rule_action_t action;
    pt_wildcard_kind_t wc_kind;
} pt_pattern_entry_t;

typedef struct {
    pt_pattern_entry_t *items;
    size_t count;
    size_t cap;
} pt_pattern_vec_t;

typedef struct {
    void *compiled;
    int32_t raw_index;
    pt_net_rule_action_t action;
} pt_regex_entry_t;

typedef struct {
    size_t *indices;
    size_t count;
    size_t cap;
} pt_index_vec_t;

typedef struct {
    char *key;
    uint32_t hash;
    pt_index_vec_t bucket;
    bool occupied;
} pt_regex_host_slot_t;

typedef struct {
    pt_regex_host_slot_t *slots;
    size_t cap;
    size_t count;
} pt_regex_host_map_t;

typedef struct {
    pt_regex_entry_t *items;
    size_t count;
    size_t cap;
    pt_regex_host_map_t host_map;
    pt_index_vec_t unanchored;
} pt_regex_vec_t;

typedef struct {
    pt_host_map_t exact;
    pt_host_map_t suffix;
    pt_pattern_vec_t wildcards;
} pt_host_bucket_t;

struct pt_net_rule_set {
    char **raw_rules;
    size_t raw_count;

    pt_net_regex_ops_t regex_ops;
    bool has_regex_ops;

    /* Block rules */
    pt_host_bucket_t block_hosts;
    size_t block_host_input_count;
    pt_regex_vec_t block_regexes;
    pt_pattern_vec_t block_literal_urls;
    pt_pattern_vec_t block_wildcard_urls;
    size_t block_url_input_count;

    /* Allow rules */
    pt_host_bucket_t allow_hosts;
    pt_regex_vec_t allow_regexes;
    pt_pattern_vec_t allow_literal_urls;
    pt_pattern_vec_t allow_wildcard_urls;

    /* DNS exempt allow rules */
    bool has_hostless_allow;
    pt_host_bucket_t dns_exempt_hosts;
    pt_regex_vec_t dns_exempt_regexes;

    /* MITM scope rules */
    pt_host_bucket_t mitm_decrypt_hosts;
    pt_regex_vec_t mitm_decrypt_regexes;
    pt_regex_vec_t mitm_decrypt_host_regexes;
    pt_pattern_vec_t mitm_decrypt_literal_urls;
    pt_pattern_vec_t mitm_decrypt_wildcard_urls;

    pt_host_bucket_t mitm_bypass_hosts;
    pt_regex_vec_t mitm_bypass_regexes;
    pt_regex_vec_t mitm_bypass_host_regexes;
    pt_pattern_vec_t mitm_bypass_literal_urls;
    pt_pattern_vec_t mitm_bypass_wildcard_urls;
};

static uint32_t pt_fnv1a(const char *s) {
    uint32_t h = 2166136261U;
    for (const unsigned char *p = (const unsigned char *)s; *p != '\0'; p++) {
        h ^= (uint32_t)(*p);
        h *= 16777619U;
    }
    return h;
}

static void pt_host_map_destroy(pt_host_map_t *m) {
    if (m->slots != NULL) {
        for (size_t i = 0; i < m->cap; i++) {
            if (m->slots[i].occupied) {
                free(m->slots[i].key);
            }
        }
        free(m->slots);
        m->slots = NULL;
    }
    m->cap = 0;
    m->count = 0;
}

static bool pt_host_map_rehash(pt_host_map_t *m, size_t new_cap) {
    pt_host_slot_t *new_slots = (pt_host_slot_t *)calloc(new_cap, sizeof(pt_host_slot_t));
    if (new_slots == NULL) {
        return false;
    }
    size_t mask = new_cap - 1U;
    for (size_t i = 0; i < m->cap; i++) {
        if (!m->slots[i].occupied) {
            continue;
        }
        size_t pos = (size_t)m->slots[i].hash & mask;
        while (new_slots[pos].occupied) {
            pos = (pos + 1U) & mask;
        }
        new_slots[pos] = m->slots[i];
    }
    free(m->slots);
    m->slots = new_slots;
    m->cap = new_cap;
    return true;
}

static void pt_host_map_put_if_absent(pt_host_map_t *m, const char *key, int32_t order_idx, int32_t raw_index,
                                      pt_net_rule_action_t action) {
    if (key == NULL || key[0] == '\0') {
        return;
    }
    if (m->cap == 0) {
        if (!pt_host_map_rehash(m, 32U)) {
            return;
        }
    } else if ((m->count + 1U) * 10U >= m->cap * 7U) {
        if (m->cap > SIZE_MAX / 2U || !pt_host_map_rehash(m, m->cap * 2U)) {
            return;
        }
    }
    uint32_t hash = pt_fnv1a(key);
    size_t mask = m->cap - 1U;
    size_t pos = (size_t)hash & mask;
    while (m->slots[pos].occupied) {
        if (m->slots[pos].hash == hash && strcmp(m->slots[pos].key, key) == 0) {
            return;
        }
        pos = (pos + 1U) & mask;
    }
    char *copy = pt_dup_span(key, strlen(key));
    if (copy == NULL) {
        return;
    }
    m->slots[pos].key = copy;
    m->slots[pos].hash = hash;
    m->slots[pos].order_idx = order_idx;
    m->slots[pos].raw_index = raw_index;
    m->slots[pos].action = action;
    m->slots[pos].occupied = true;
    m->count++;
}

static const pt_host_slot_t *pt_host_map_get(const pt_host_map_t *m, const char *key) {
    if (m == NULL || m->slots == NULL || m->cap == 0 || key == NULL || key[0] == '\0') {
        return NULL;
    }
    uint32_t hash = pt_fnv1a(key);
    size_t mask = m->cap - 1U;
    size_t pos = (size_t)hash & mask;
    while (m->slots[pos].occupied) {
        if (m->slots[pos].hash == hash && strcmp(m->slots[pos].key, key) == 0) {
            return &m->slots[pos];
        }
        pos = (pos + 1U) & mask;
    }
    return NULL;
}

static pt_wildcard_kind_t pt_classify_wildcard_pattern(const char *pat, size_t len) {
    bool has_q = false;
    size_t star_count = 0U;
    for (size_t i = 0; i < len; i++) {
        char c = pat[i];
        if (c == '[' || c == '\\') {
            return PT_WC_FNMATCH;
        }
        if (c == '?') {
            has_q = true;
        } else if (c == '*') {
            star_count++;
        }
    }
    if (has_q) {
        return PT_WC_ASCII_GLOB;
    }
    if (star_count == 1U && len >= 1U) {
        if (pat[len - 1U] == '*') {
            return PT_WC_PREFIX;
        }
        if (pat[0] == '*') {
            return PT_WC_SUFFIX;
        }
    } else if (star_count == 2U && len >= 2U && pat[0] == '*' && pat[len - 1U] == '*') {
        return PT_WC_CONTAINS;
    }
    return PT_WC_ASCII_GLOB;
}

static bool pt_glob_match_ascii(const char *pat, const char *str) {
    const char *p = pat;
    const char *s = str;
    const char *star_p = NULL;
    const char *star_s = NULL;
    while (*s != '\0') {
        if (*p == '*') {
            while (*p == '*') {
                p++;
            }
            if (*p == '\0') {
                return true;
            }
            star_p = p;
            star_s = s;
        } else if (*p == '?' || *p == *s) {
            p++;
            s++;
        } else if (star_p != NULL) {
            p = star_p;
            s = ++star_s;
        } else {
            return false;
        }
    }
    while (*p == '*') {
        p++;
    }
    return (*p == '\0');
}

static inline bool pt_wildcard_entry_matches(const pt_pattern_entry_t *e, const char *text, size_t text_len) {
    switch (e->wc_kind) {
    case PT_WC_PREFIX: {
        size_t n = e->pattern_len - 1U;
        return text_len >= n && memcmp(text, e->pattern, n) == 0;
    }
    case PT_WC_SUFFIX: {
        size_t n = e->pattern_len - 1U;
        return text_len >= n && memcmp(text + text_len - n, e->pattern + 1, n) == 0;
    }
    case PT_WC_CONTAINS: {
        size_t n = e->pattern_len - 2U;
        return n == 0U || (text_len >= n && memmem(text, text_len, e->pattern + 1, n) != NULL);
    }
    case PT_WC_ASCII_GLOB:
        return pt_glob_match_ascii(e->pattern, text);
    case PT_WC_FNMATCH:
    default:
        return fnmatch(e->pattern, text, 0) == 0;
    }
}

static void pt_pattern_vec_push(pt_pattern_vec_t *v, const char *pat, int32_t order_idx, int32_t raw_index,
                                pt_net_rule_action_t action) {
    if (pat == NULL || pat[0] == '\0') {
        return;
    }
    if (v->count == v->cap) {
        size_t new_cap = (v->cap == 0) ? 16U : (v->cap * 2U);
        pt_pattern_entry_t *grown = (pt_pattern_entry_t *)realloc(v->items, new_cap * sizeof(pt_pattern_entry_t));
        if (grown == NULL) {
            return;
        }
        v->items = grown;
        v->cap = new_cap;
    }
    size_t pat_len = strlen(pat);
    char *copy = pt_dup_span(pat, pat_len);
    if (copy == NULL) {
        return;
    }
    v->items[v->count].pattern = copy;
    v->items[v->count].pattern_len = pat_len;
    v->items[v->count].order_idx = order_idx;
    v->items[v->count].raw_index = raw_index;
    v->items[v->count].action = action;
    v->items[v->count].wc_kind = pt_classify_wildcard_pattern(copy, pat_len);
    v->count++;
}

static void pt_pattern_vec_destroy(pt_pattern_vec_t *v) {
    for (size_t i = 0; i < v->count; i++) {
        free(v->items[i].pattern);
    }
    free(v->items);
    v->items = NULL;
    v->count = 0;
    v->cap = 0;
}

static void pt_index_vec_push(pt_index_vec_t *v, size_t index_val) {
    if (v->count == v->cap) {
        size_t new_cap = (v->cap == 0) ? 4U : (v->cap * 2U);
        size_t *grown = (size_t *)realloc(v->indices, new_cap * sizeof(size_t));
        if (grown == NULL) {
            return;
        }
        v->indices = grown;
        v->cap = new_cap;
    }
    v->indices[v->count++] = index_val;
}

static void pt_index_vec_destroy(pt_index_vec_t *v) {
    free(v->indices);
    v->indices = NULL;
    v->count = 0;
    v->cap = 0;
}

static void pt_regex_host_map_destroy(pt_regex_host_map_t *m) {
    if (m->slots != NULL) {
        for (size_t i = 0; i < m->cap; i++) {
            if (m->slots[i].occupied) {
                free(m->slots[i].key);
                pt_index_vec_destroy(&m->slots[i].bucket);
            }
        }
        free(m->slots);
        m->slots = NULL;
    }
    m->cap = 0;
    m->count = 0;
}

static bool pt_regex_host_map_rehash(pt_regex_host_map_t *m, size_t new_cap) {
    pt_regex_host_slot_t *new_slots = (pt_regex_host_slot_t *)calloc(new_cap, sizeof(pt_regex_host_slot_t));
    if (new_slots == NULL) {
        return false;
    }
    size_t mask = new_cap - 1U;
    for (size_t i = 0; i < m->cap; i++) {
        if (!m->slots[i].occupied) {
            continue;
        }
        size_t pos = (size_t)m->slots[i].hash & mask;
        while (new_slots[pos].occupied) {
            pos = (pos + 1U) & mask;
        }
        new_slots[pos] = m->slots[i];
    }
    free(m->slots);
    m->slots = new_slots;
    m->cap = new_cap;
    return true;
}

static bool pt_regex_host_map_append(pt_regex_host_map_t *m, const char *key, size_t item_idx) {
    if (key == NULL || key[0] == '\0') {
        return false;
    }
    if (m->cap == 0) {
        if (!pt_regex_host_map_rehash(m, 32U)) {
            return false;
        }
    } else if ((m->count + 1U) * 10U >= m->cap * 7U) {
        if (m->cap > SIZE_MAX / 2U || !pt_regex_host_map_rehash(m, m->cap * 2U)) {
            return false;
        }
    }
    uint32_t hash = pt_fnv1a(key);
    size_t mask = m->cap - 1U;
    size_t pos = (size_t)hash & mask;
    while (m->slots[pos].occupied) {
        if (m->slots[pos].hash == hash && strcmp(m->slots[pos].key, key) == 0) {
            pt_index_vec_push(&m->slots[pos].bucket, item_idx);
            return true;
        }
        pos = (pos + 1U) & mask;
    }
    char *copy = pt_dup_span(key, strlen(key));
    if (copy == NULL) {
        return false;
    }
    m->slots[pos].key = copy;
    m->slots[pos].hash = hash;
    m->slots[pos].bucket.indices = NULL;
    m->slots[pos].bucket.count = 0;
    m->slots[pos].bucket.cap = 0;
    m->slots[pos].occupied = true;
    m->count++;
    pt_index_vec_push(&m->slots[pos].bucket, item_idx);
    return true;
}

static const pt_index_vec_t *pt_regex_host_map_get(const pt_regex_host_map_t *m, const char *key) {
    if (m == NULL || m->slots == NULL || m->cap == 0 || key == NULL || key[0] == '\0') {
        return NULL;
    }
    uint32_t hash = pt_fnv1a(key);
    size_t mask = m->cap - 1U;
    size_t pos = (size_t)hash & mask;
    while (m->slots[pos].occupied) {
        if (m->slots[pos].hash == hash && strcmp(m->slots[pos].key, key) == 0) {
            return &m->slots[pos].bucket;
        }
        pos = (pos + 1U) & mask;
    }
    return NULL;
}

static void pt_regex_vec_push_anchored(pt_regex_vec_t *v, void *compiled, int32_t raw_index,
                                       pt_net_rule_action_t action, const char *authority_host) {
    if (compiled == NULL) {
        return;
    }
    if (v->count == v->cap) {
        size_t new_cap = (v->cap == 0) ? 16U : (v->cap * 2U);
        pt_regex_entry_t *grown = (pt_regex_entry_t *)realloc(v->items, new_cap * sizeof(pt_regex_entry_t));
        if (grown == NULL) {
            return;
        }
        v->items = grown;
        v->cap = new_cap;
    }
    size_t item_idx = v->count;
    v->items[item_idx].compiled = compiled;
    v->items[item_idx].raw_index = raw_index;
    v->items[item_idx].action = action;
    v->count++;

    bool indexed = false;
    if (authority_host != NULL && authority_host[0] != '\0') {
        const char *h = authority_host;
        if (h[0] == '=' || h[0] == '.') {
            h++;
        } else if (h[0] == '*' && h[1] == '.') {
            h += 2;
        }
        if (h[0] != '\0' && strchr(h, '*') == NULL && strchr(h, '[') == NULL) {
            char norm_buf[512];
            char *norm_heap = NULL;
            const char *lower = pt_lower_span_buf(h, strlen(h), norm_buf, sizeof(norm_buf), &norm_heap);
            if (lower != NULL) {
                indexed = pt_regex_host_map_append(&v->host_map, lower, item_idx);
            }
            free(norm_heap);
        }
    }
    if (!indexed) {
        pt_index_vec_push(&v->unanchored, item_idx);
    }
}

static void pt_regex_vec_push(pt_regex_vec_t *v, void *compiled, int32_t raw_index, pt_net_rule_action_t action) {
    pt_regex_vec_push_anchored(v, compiled, raw_index, action, NULL);
}

static void pt_regex_vec_destroy(pt_regex_vec_t *v, const pt_net_regex_ops_t *ops) {
    if (ops != NULL && ops->release != NULL) {
        for (size_t i = 0; i < v->count; i++) {
            ops->release(v->items[i].compiled, ops->ctx);
        }
    }
    free(v->items);
    v->items = NULL;
    v->count = 0;
    v->cap = 0;
    pt_regex_host_map_destroy(&v->host_map);
    pt_index_vec_destroy(&v->unanchored);
}

static void pt_host_bucket_insert(pt_host_bucket_t *b, const char *rule, int32_t order_idx, int32_t raw_index,
                                  pt_net_rule_action_t action) {
    if (rule == NULL || rule[0] == '\0') {
        return;
    }
    char *lower = pt_dup_lower_span(rule, strlen(rule));
    if (lower == NULL) {
        return;
    }
    if (lower[0] == '=') {
        if (lower[1] != '\0') {
            pt_host_map_put_if_absent(&b->exact, lower + 1, order_idx, raw_index, action);
        }
    } else if (strchr(lower, '*') != NULL) {
        pt_pattern_vec_push(&b->wildcards, lower, order_idx, raw_index, action);
    } else {
        const char *key = (lower[0] == '.') ? (lower + 1) : lower;
        if (key[0] != '\0') {
            pt_host_map_put_if_absent(&b->suffix, key, order_idx, raw_index, action);
        }
    }
    free(lower);
}

static void pt_host_bucket_destroy(pt_host_bucket_t *b) {
    pt_host_map_destroy(&b->exact);
    pt_host_map_destroy(&b->suffix);
    pt_pattern_vec_destroy(&b->wildcards);
}

static bool pt_host_bucket_lookup(const pt_host_bucket_t *b, const char *lower_host, int32_t *out_raw_index,
                                  pt_net_rule_action_t *out_action) {
    if (b == NULL || lower_host == NULL || lower_host[0] == '\0') {
        return false;
    }
    bool found = false;
    int32_t best_order = INT32_MAX;
    int32_t best_raw = -1;
    pt_net_rule_action_t best_act = PT_NET_ACTION_PASS;

    const pt_host_slot_t *exact = pt_host_map_get(&b->exact, lower_host);
    if (exact != NULL) {
        found = true;
        best_order = exact->order_idx;
        best_raw = exact->raw_index;
        best_act = exact->action;
    }

    if (b->suffix.count > 0) {
        const char *cand = lower_host;
        while (cand != NULL && cand[0] != '\0') {
            const pt_host_slot_t *hit = pt_host_map_get(&b->suffix, cand);
            if (hit != NULL && (!found || hit->order_idx < best_order)) {
                found = true;
                best_order = hit->order_idx;
                best_raw = hit->raw_index;
                best_act = hit->action;
            }
            const char *dot = strchr(cand, '.');
            if (dot == NULL || dot[1] == '\0') {
                break;
            }
            cand = dot + 1;
        }
    }

    if (b->wildcards.count > 0) {
        size_t host_len = strlen(lower_host);
        for (size_t i = 0; i < b->wildcards.count; i++) {
            const pt_pattern_entry_t *w = &b->wildcards.items[i];
            if (found && w->order_idx >= best_order) {
                break;
            }
            if (pt_wildcard_entry_matches(w, lower_host, host_len)) {
                found = true;
                best_raw = w->raw_index;
                best_act = w->action;
                break;
            }
        }
    }

    if (found) {
        if (out_raw_index != NULL) {
            *out_raw_index = best_raw;
        }
        if (out_action != NULL) {
            *out_action = best_act;
        }
    }
    return found;
}

static bool pt_url_rules_lookup(const pt_pattern_vec_t *literals, const pt_pattern_vec_t *wildcards,
                                const char *lower_url, const char *lower_path, int32_t *out_raw_index,
                                pt_net_rule_action_t *out_action) {
    bool found = false;
    int32_t best_order = INT32_MAX;
    int32_t best_raw = -1;
    pt_net_rule_action_t best_act = PT_NET_ACTION_PASS;

    bool has_path = (lower_path != NULL && lower_path[0] != '\0');
    size_t url_len = (lower_url != NULL) ? strlen(lower_url) : 0U;
    size_t path_len = has_path ? strlen(lower_path) : 0U;
    for (size_t i = 0; i < literals->count; i++) {
        const pt_pattern_entry_t *e = &literals->items[i];
        bool matched = false;
        if (lower_url != NULL) {
            matched = (url_len >= e->pattern_len && memmem(lower_url, url_len, e->pattern, e->pattern_len) != NULL);
        } else if (has_path) {
            matched = (path_len >= e->pattern_len && memmem(lower_path, path_len, e->pattern, e->pattern_len) != NULL);
        }
        if (matched) {
            found = true;
            best_order = e->order_idx;
            best_raw = e->raw_index;
            best_act = e->action;
            break;
        }
    }
    for (size_t i = 0; i < wildcards->count; i++) {
        const pt_pattern_entry_t *e = &wildcards->items[i];
        if (found && e->order_idx >= best_order) {
            break;
        }
        bool allow_path_wc = (has_path && !(e->wc_kind == PT_WC_PREFIX && e->pattern_len > 1U && e->pattern[0] != '/'));
        if ((lower_url != NULL && pt_wildcard_entry_matches(e, lower_url, url_len)) ||
            (allow_path_wc && pt_wildcard_entry_matches(e, lower_path, path_len))) {
            found = true;
            best_raw = e->raw_index;
            best_act = e->action;
            break;
        }
    }
    if (found) {
        if (out_raw_index != NULL) {
            *out_raw_index = best_raw;
        }
        if (out_action != NULL) {
            *out_action = best_act;
        }
    }
    return found;
}

static const char *pt_set_raw_rule(const pt_net_rule_set_t *set, int32_t raw_index) {
    if (set == NULL || raw_index < 0 || (size_t)raw_index >= set->raw_count) {
        return NULL;
    }
    return set->raw_rules[(size_t)raw_index];
}

/* ---- Rule Routing During Compilation ---- */

static void pt_route_host_rule(pt_net_rule_set_t *set, const pt_parsed_action_t *pact, const char *host_tok,
                               int32_t raw_idx, int32_t *io_block_order, int32_t *io_allow_order,
                               int32_t *io_mitm_dec_order, int32_t *io_mitm_byp_order) {
    if (host_tok == NULL || host_tok[0] == '\0') {
        return;
    }
    if (pact->sets_mitm) {
        if (pact->action == PT_NET_ACTION_MITM_BYPASS) {
            pt_host_bucket_insert(&set->mitm_bypass_hosts, host_tok, (*io_mitm_byp_order)++, raw_idx, pact->action);
        } else {
            pt_host_bucket_insert(&set->mitm_decrypt_hosts, host_tok, (*io_mitm_dec_order)++, raw_idx, pact->action);
        }
    } else if (pact->is_allow) {
        pt_host_bucket_insert(&set->allow_hosts, host_tok, (*io_allow_order)++, raw_idx, PT_NET_ACTION_ALLOW);
    } else {
        pt_host_bucket_insert(&set->block_hosts, host_tok, (*io_block_order)++, raw_idx, pact->action);
        set->block_host_input_count++;
    }
}

static void pt_route_url_rule(pt_net_rule_set_t *set, const pt_parsed_action_t *pact, const char *lower_url,
                              int32_t raw_idx, int32_t *io_url_order, int32_t *io_allow_url_order,
                              int32_t *io_dns_order, int32_t *io_mitm_dec_url_order, int32_t *io_mitm_byp_url_order) {
    if (lower_url == NULL || lower_url[0] == '\0') {
        return;
    }
    bool is_wild = (strchr(lower_url, '*') != NULL);
    if (pact->sets_mitm) {
        if (pact->action == PT_NET_ACTION_MITM_BYPASS) {
            pt_pattern_vec_push(is_wild ? &set->mitm_bypass_wildcard_urls : &set->mitm_bypass_literal_urls, lower_url,
                                (*io_mitm_byp_url_order)++, raw_idx, pact->action);
        } else {
            pt_pattern_vec_push(is_wild ? &set->mitm_decrypt_wildcard_urls : &set->mitm_decrypt_literal_urls, lower_url,
                                (*io_mitm_dec_url_order)++, raw_idx, pact->action);
        }
        return;
    }
    if (pact->is_allow) {
        pt_pattern_vec_push(is_wild ? &set->allow_wildcard_urls : &set->allow_literal_urls, lower_url,
                            (*io_allow_url_order)++, raw_idx, PT_NET_ACTION_ALLOW);
        char *host_pat = pt_extract_host_pattern_from_allow_url(lower_url, &set->has_hostless_allow);
        if (host_pat != NULL) {
            pt_host_bucket_insert(&set->dns_exempt_hosts, host_pat, (*io_dns_order)++, raw_idx, PT_NET_ACTION_ALLOW);
            free(host_pat);
        }
    } else {
        pt_pattern_vec_push(is_wild ? &set->block_wildcard_urls : &set->block_literal_urls, lower_url,
                            (*io_url_order)++, raw_idx, pact->action);
        set->block_url_input_count++;
    }
}

static void pt_route_regex_rule(pt_net_rule_set_t *set, const pt_parsed_action_t *pact, void *compiled_re,
                                const char *pattern_for_dns, int32_t raw_idx, int32_t *io_dns_order) {
    if (compiled_re == NULL) {
        return;
    }
    if (pact->sets_mitm) {
        bool dummy_hostless = false;
        void *host_re =
            pt_build_dns_exempt_regex(pattern_for_dns, set->has_regex_ops ? &set->regex_ops : NULL, &dummy_hostless);
        if (pact->action == PT_NET_ACTION_MITM_BYPASS) {
            pt_regex_vec_push(&set->mitm_bypass_regexes, compiled_re, raw_idx, pact->action);
            if (host_re != NULL) {
                pt_regex_vec_push(&set->mitm_bypass_host_regexes, host_re, raw_idx, pact->action);
            }
        } else {
            pt_regex_vec_push(&set->mitm_decrypt_regexes, compiled_re, raw_idx, pact->action);
            if (host_re != NULL) {
                pt_regex_vec_push(&set->mitm_decrypt_host_regexes, host_re, raw_idx, pact->action);
            }
        }
        return;
    }
    if (pact->is_allow) {
        pt_regex_vec_push(&set->allow_regexes, compiled_re, raw_idx, PT_NET_ACTION_ALLOW);
        if (pattern_for_dns != NULL) {
            void *host_re = pt_build_dns_exempt_regex(pattern_for_dns, set->has_regex_ops ? &set->regex_ops : NULL,
                                                      &set->has_hostless_allow);
            if (host_re != NULL) {
                pt_regex_vec_push(&set->dns_exempt_regexes, host_re, raw_idx, PT_NET_ACTION_ALLOW);
            }
        }
        (void)io_dns_order;
    } else {
        pt_regex_vec_push(&set->block_regexes, compiled_re, raw_idx, pact->action);
    }
}

/* ---- Compile / Destroy ---- */

pt_net_rule_set_t *pt_net_rule_set_compile(const char *const *raw_lines, size_t count,
                                           const pt_net_regex_ops_t *regex_ops) {
    pt_net_rule_set_t *set = (pt_net_rule_set_t *)calloc(1U, sizeof(pt_net_rule_set_t));
    if (set == NULL) {
        return NULL;
    }
    if (regex_ops != NULL) {
        set->regex_ops = *regex_ops;
        set->has_regex_ops = true;
    }
    if (raw_lines == NULL || count == 0) {
        return set;
    }
    if (count > (size_t)INT32_MAX) {
        count = (size_t)INT32_MAX;
    }
    set->raw_rules = (char **)calloc(count, sizeof(char *));
    if (set->raw_rules == NULL) {
        pt_net_rule_set_destroy(set);
        return NULL;
    }
    set->raw_count = count;

    int32_t block_host_order = 0;
    int32_t allow_host_order = 0;
    int32_t mitm_dec_host_order = 0;
    int32_t mitm_byp_host_order = 0;
    int32_t block_url_order = 0;
    int32_t allow_url_order = 0;
    int32_t dns_host_order = 0;
    int32_t mitm_dec_url_order = 0;
    int32_t mitm_byp_url_order = 0;

    for (size_t i = 0; i < count; i++) {
        const char *raw = raw_lines[i];
        if (raw == NULL) {
            continue;
        }
        size_t r_start = 0;
        size_t r_len = 0;
        pt_trim_span(raw, &r_start, &r_len);
        set->raw_rules[i] = pt_dup_span(raw + r_start, r_len);
        if (!pt_net_rule_is_importable(raw) || !pt_net_rule_is_enabled(raw)) {
            continue;
        }

        size_t strip_cap = r_len + 4U;
        char *stripped = (char *)malloc(strip_cap);
        if (stripped == NULL) {
            continue;
        }
        size_t stripped_len = pt_net_rule_strip_inline_comment(raw, stripped, strip_cap);
        if (stripped_len == 0) {
            free(stripped);
            continue;
        }

        const char *trimmed = stripped;
        size_t t_len = stripped_len;
        bool is_allow = false;
        if (pt_starts_with(trimmed, t_len, "@@")) {
            is_allow = true;
            trimmed += 2;
            t_len -= 2;
        } else if (trimmed[0] == '!') {
            is_allow = true;
            trimmed += 1;
            t_len -= 1;
        }
        while (t_len > 0 && pt_is_hws(*trimmed)) {
            trimmed++;
            t_len--;
        }
        while (t_len > 0 && pt_is_hws(trimmed[t_len - 1])) {
            t_len--;
        }
        if (t_len == 0) {
            free(stripped);
            continue;
        }

        pt_parsed_action_t pact = {.is_allow = is_allow,
                                   .sets_mitm = false,
                                   .action = is_allow ? PT_NET_ACTION_ALLOW : PT_NET_ACTION_BLOCK_DEFAULT};
        int32_t raw_idx = (int32_t)i;
        bool handled = false;

        const char *first_comma = (const char *)memchr(trimmed, ',', t_len);
        if (first_comma != NULL) {
            size_t kind_len = (size_t)(first_comma - trimmed);
            const char *kind_ptr = trimmed;
            while (kind_len > 0 && pt_is_hws(kind_ptr[kind_len - 1])) {
                kind_len--;
            }

            bool is_regex_kind =
                pt_equals_ci_span(kind_ptr, kind_len, "URL-REGEX") || pt_equals_ci_span(kind_ptr, kind_len, "REGEX");
            bool is_domain_exact =
                pt_equals_ci_span(kind_ptr, kind_len, "DOMAIN") || pt_equals_ci_span(kind_ptr, kind_len, "HOST");
            bool is_domain_suffix = pt_equals_ci_span(kind_ptr, kind_len, "DOMAIN-SUFFIX") ||
                                    pt_equals_ci_span(kind_ptr, kind_len, "HOST-SUFFIX");
            bool is_domain_keyword = pt_equals_ci_span(kind_ptr, kind_len, "DOMAIN-KEYWORD") ||
                                     pt_equals_ci_span(kind_ptr, kind_len, "HOST-KEYWORD");

            const char *rest_start = first_comma + 1;
            size_t rest_len = (size_t)((trimmed + t_len) - rest_start);
            while (rest_len > 0 && pt_is_hws(*rest_start)) {
                rest_start++;
                rest_len--;
            }

            if (is_regex_kind) {
                char *rest_copy = pt_dup_span(rest_start, rest_len);
                if (rest_copy != NULL) {
                    size_t rc_len = rest_len;
                    while (true) {
                        char *lc = strrchr(rest_copy, ',');
                        if (lc == NULL) {
                            break;
                        }
                        if (pt_parse_action_token_span(lc + 1, strlen(lc + 1), &pact)) {
                            *lc = '\0';
                            rc_len = (size_t)(lc - rest_copy);
                            while (rc_len > 0 && pt_is_hws(rest_copy[rc_len - 1])) {
                                rest_copy[--rc_len] = '\0';
                            }
                        } else {
                            break;
                        }
                    }
                    if (rc_len > 0 && set->has_regex_ops && set->regex_ops.compile != NULL) {
                        void *re = set->regex_ops.compile(rest_copy, set->regex_ops.ctx);
                        if (re != NULL) {
                            pt_route_regex_rule(set, &pact, re, rest_copy, raw_idx, &dns_host_order);
                            handled = true;
                        }
                    }
                    free(rest_copy);
                }
            } else if (is_domain_exact || is_domain_suffix || is_domain_keyword) {
                char *rest_copy = pt_dup_span(rest_start, rest_len);
                if (rest_copy != NULL) {
                    char *val = rest_copy;
                    char *comma_iter = strchr(rest_copy, ',');
                    if (comma_iter != NULL) {
                        *comma_iter = '\0';
                        const char *tok = comma_iter + 1;
                        while (tok != NULL) {
                            const char *next_c = strchr(tok, ',');
                            size_t tok_len = (next_c != NULL) ? (size_t)(next_c - tok) : strlen(tok);
                            pt_parse_action_token_span(tok, tok_len, &pact);
                            tok = (next_c != NULL) ? (next_c + 1) : NULL;
                        }
                    }
                    size_t v_start = 0;
                    size_t v_len = 0;
                    pt_trim_span(val, &v_start, &v_len);
                    if (v_len > 0) {
                        char *val_trim = pt_dup_span(val + v_start, v_len);
                        char *host_tok = NULL;
                        if (val_trim != NULL) {
                            if (is_domain_exact) {
                                host_tok = pt_normalize_plain_host_alloc(val_trim, true);
                            } else if (is_domain_suffix) {
                                char *norm = pt_normalize_plain_host_alloc(val_trim, false);
                                if (norm != NULL) {
                                    if (strchr(norm, '*') != NULL || norm[0] == '.') {
                                        host_tok = norm;
                                    } else {
                                        size_t n_len = strlen(norm);
                                        host_tok = (char *)malloc(n_len + 2U);
                                        if (host_tok != NULL) {
                                            host_tok[0] = '.';
                                            memcpy(host_tok + 1, norm, n_len + 1U);
                                        }
                                        free(norm);
                                    }
                                }
                            } else {
                                char *low = pt_dup_lower_span(val_trim, v_len);
                                if (low != NULL) {
                                    host_tok = (char *)malloc(v_len + 3U);
                                    if (host_tok != NULL) {
                                        host_tok[0] = '*';
                                        memcpy(host_tok + 1, low, v_len);
                                        host_tok[v_len + 1U] = '*';
                                        host_tok[v_len + 2U] = '\0';
                                    }
                                    free(low);
                                }
                            }
                            free(val_trim);
                        }
                        if (host_tok != NULL && host_tok[0] != '\0') {
                            pt_route_host_rule(set, &pact, host_tok, raw_idx, &block_host_order, &allow_host_order,
                                               &mitm_dec_host_order, &mitm_byp_host_order);
                            handled = true;
                        }
                        free(host_tok);
                    }
                    free(rest_copy);
                }
            }
        }

        if (handled) {
            free(stripped);
            continue;
        }

        /* Optional trailing ,ACTION on non-prefixed rules (when no '/' follows the stripped suffix) */
        char *mutable_expr = pt_dup_span(trimmed, t_len);
        if (mutable_expr == NULL) {
            free(stripped);
            continue;
        }
        size_t m_len = t_len;
        if (memchr(mutable_expr, ',', m_len) != NULL) {
            while (true) {
                char *lc = strrchr(mutable_expr, ',');
                if (lc == NULL || memchr(lc + 1, '/', strlen(lc + 1)) != NULL) {
                    break;
                }
                if (pt_parse_action_token_span(lc + 1, strlen(lc + 1), &pact)) {
                    *lc = '\0';
                    m_len = (size_t)(lc - mutable_expr);
                    while (m_len > 0 && pt_is_hws(mutable_expr[m_len - 1])) {
                        mutable_expr[--m_len] = '\0';
                    }
                } else {
                    break;
                }
            }
        }
        if (m_len == 0) {
            free(mutable_expr);
            free(stripped);
            continue;
        }

        if (pt_starts_with(mutable_expr, m_len, "||")) {
            void *re = NULL;
            char *pure_host = NULL;
            char *auth_host = NULL;
            pt_compile_adblock_anchor(mutable_expr + 2, set->has_regex_ops ? &set->regex_ops : NULL, &re, &pure_host,
                                      &auth_host);
            if (pure_host != NULL && pure_host[0] != '\0') {
                pt_route_host_rule(set, &pact, pure_host, raw_idx, &block_host_order, &allow_host_order,
                                   &mitm_dec_host_order, &mitm_byp_host_order);
                free(pure_host);
                free(auth_host);
                free(mutable_expr);
                free(stripped);
                continue;
            }
            free(pure_host);
            if (re != NULL) {
                if (pact.sets_mitm) {
                    if (pact.action == PT_NET_ACTION_MITM_BYPASS) {
                        pt_regex_vec_push_anchored(&set->mitm_bypass_regexes, re, raw_idx, pact.action, auth_host);
                    } else {
                        pt_regex_vec_push_anchored(&set->mitm_decrypt_regexes, re, raw_idx, pact.action, auth_host);
                    }
                    if (auth_host != NULL && auth_host[0] != '\0') {
                        if (pact.action == PT_NET_ACTION_MITM_BYPASS) {
                            pt_host_bucket_insert(&set->mitm_bypass_hosts, auth_host, mitm_byp_host_order++, raw_idx,
                                                  pact.action);
                        } else {
                            pt_host_bucket_insert(&set->mitm_decrypt_hosts, auth_host, mitm_dec_host_order++, raw_idx,
                                                  pact.action);
                        }
                    }
                } else if (pact.is_allow) {
                    pt_regex_vec_push_anchored(&set->allow_regexes, re, raw_idx, PT_NET_ACTION_ALLOW, auth_host);
                    bool auth_has_non_star = false;
                    if (auth_host != NULL) {
                        for (const char *c = auth_host; *c != '\0'; c++) {
                            if (*c != '*') {
                                auth_has_non_star = true;
                                break;
                            }
                        }
                    }
                    if (auth_has_non_star) {
                        pt_host_bucket_insert(&set->dns_exempt_hosts, auth_host, dns_host_order++, raw_idx,
                                              PT_NET_ACTION_ALLOW);
                    } else {
                        set->has_hostless_allow = true;
                    }
                } else {
                    pt_regex_vec_push_anchored(&set->block_regexes, re, raw_idx, pact.action, auth_host);
                }
                free(auth_host);
                free(mutable_expr);
                free(stripped);
                continue;
            }
            free(auth_host);
        }

        if (mutable_expr[0] == '^' || (m_len > 2 && mutable_expr[0] == '/' && mutable_expr[m_len - 1] == '/')) {
            char *pat =
                (mutable_expr[0] == '^') ? pt_dup_span(mutable_expr, m_len) : pt_dup_span(mutable_expr + 1, m_len - 2U);
            if (pat != NULL && set->has_regex_ops && set->regex_ops.compile != NULL) {
                void *re = set->regex_ops.compile(pat, set->regex_ops.ctx);
                if (re != NULL) {
                    pt_route_regex_rule(set, &pact, re, pat, raw_idx, &dns_host_order);
                    free(pat);
                    free(mutable_expr);
                    free(stripped);
                    continue;
                }
            }
            free(pat);
        }

        if (mutable_expr[0] == '|') {
            const char *body_start = mutable_expr + 1;
            size_t body_len = m_len - 1U;
            bool end_anchor = false;
            if (body_len > 1U && body_start[body_len - 1U] == '|') {
                end_anchor = true;
                body_len--;
            }
            if (body_len > 0 && set->has_regex_ops && set->regex_ops.compile != NULL) {
                pt_strbuf_t pat;
                pt_sb_init(&pat, body_len * 2U + 4U);
                pt_sb_append_ch(&pat, '^');
                for (size_t idx = 0; idx < body_len; idx++) {
                    pt_append_escaped_regex_ch(&pat, body_start[idx], true, false, true);
                }
                if (end_anchor) {
                    pt_sb_append_ch(&pat, '$');
                }
                char *pat_str = pt_sb_steal(&pat);
                if (pat_str != NULL) {
                    void *re = set->regex_ops.compile(pat_str, set->regex_ops.ctx);
                    free(pat_str);
                    if (re != NULL) {
                        char *low_body = pt_dup_lower_span(body_start, body_len);
                        if (pact.sets_mitm) {
                            pt_route_regex_rule(set, &pact, re, NULL, raw_idx, &dns_host_order);
                            if (low_body != NULL) {
                                bool dummy_hl = false;
                                char *h_pat = pt_extract_host_pattern_from_allow_url(low_body, &dummy_hl);
                                if (h_pat != NULL) {
                                    pt_host_bucket_insert(
                                        (pact.action == PT_NET_ACTION_MITM_BYPASS) ? &set->mitm_bypass_hosts
                                                                                   : &set->mitm_decrypt_hosts,
                                        h_pat,
                                        (pact.action == PT_NET_ACTION_MITM_BYPASS) ? mitm_byp_host_order++
                                                                                   : mitm_dec_host_order++,
                                        raw_idx, pact.action);
                                    free(h_pat);
                                }
                            }
                        } else if (pact.is_allow) {
                            pt_regex_vec_push(&set->allow_regexes, re, raw_idx, PT_NET_ACTION_ALLOW);
                            if (low_body != NULL) {
                                char *h_pat =
                                    pt_extract_host_pattern_from_allow_url(low_body, &set->has_hostless_allow);
                                if (h_pat != NULL) {
                                    pt_host_bucket_insert(&set->dns_exempt_hosts, h_pat, dns_host_order++, raw_idx,
                                                          PT_NET_ACTION_ALLOW);
                                    free(h_pat);
                                }
                            }
                        } else {
                            pt_regex_vec_push(&set->block_regexes, re, raw_idx, pact.action);
                        }
                        free(low_body);
                        free(mutable_expr);
                        free(stripped);
                        continue;
                    }
                }
            }
        }

        char *lower_expr = pt_dup_lower_span(mutable_expr, m_len);
        if (lower_expr != NULL) {
            if (strchr(lower_expr, '/') != NULL) {
                pt_route_url_rule(set, &pact, lower_expr, raw_idx, &block_url_order, &allow_url_order, &dns_host_order,
                                  &mitm_dec_url_order, &mitm_byp_url_order);
            } else {
                char *norm_host = pt_normalize_plain_host_alloc(lower_expr, false);
                if (norm_host != NULL && norm_host[0] != '\0') {
                    pt_route_host_rule(set, &pact, norm_host, raw_idx, &block_host_order, &allow_host_order,
                                       &mitm_dec_host_order, &mitm_byp_host_order);
                }
                free(norm_host);
            }
            free(lower_expr);
        }

        free(mutable_expr);
        free(stripped);
    }

    return set;
}

void pt_net_rule_set_destroy(pt_net_rule_set_t *set) {
    if (set == NULL) {
        return;
    }
    const pt_net_regex_ops_t *ops = set->has_regex_ops ? &set->regex_ops : NULL;

    pt_host_bucket_destroy(&set->block_hosts);
    pt_regex_vec_destroy(&set->block_regexes, ops);
    pt_pattern_vec_destroy(&set->block_literal_urls);
    pt_pattern_vec_destroy(&set->block_wildcard_urls);

    pt_host_bucket_destroy(&set->allow_hosts);
    pt_regex_vec_destroy(&set->allow_regexes, ops);
    pt_pattern_vec_destroy(&set->allow_literal_urls);
    pt_pattern_vec_destroy(&set->allow_wildcard_urls);

    pt_host_bucket_destroy(&set->dns_exempt_hosts);
    pt_regex_vec_destroy(&set->dns_exempt_regexes, ops);

    pt_host_bucket_destroy(&set->mitm_decrypt_hosts);
    pt_regex_vec_destroy(&set->mitm_decrypt_regexes, ops);
    pt_regex_vec_destroy(&set->mitm_decrypt_host_regexes, ops);
    pt_pattern_vec_destroy(&set->mitm_decrypt_literal_urls);
    pt_pattern_vec_destroy(&set->mitm_decrypt_wildcard_urls);

    pt_host_bucket_destroy(&set->mitm_bypass_hosts);
    pt_regex_vec_destroy(&set->mitm_bypass_regexes, ops);
    pt_regex_vec_destroy(&set->mitm_bypass_host_regexes, ops);
    pt_pattern_vec_destroy(&set->mitm_bypass_literal_urls);
    pt_pattern_vec_destroy(&set->mitm_bypass_wildcard_urls);

    if (set->raw_rules != NULL) {
        for (size_t i = 0; i < set->raw_count; i++) {
            free(set->raw_rules[i]);
        }
        free(set->raw_rules);
    }
    free(set);
}

bool pt_net_rule_set_has_host_block_rules(const pt_net_rule_set_t *set) {
    return set != NULL && set->block_host_input_count > 0;
}

bool pt_net_rule_set_has_hostless_allow(const pt_net_rule_set_t *set) {
    return set != NULL && set->has_hostless_allow;
}

size_t pt_net_rule_set_host_block_count(const pt_net_rule_set_t *set) {
    return (set != NULL) ? set->block_host_input_count : 0;
}

size_t pt_net_rule_set_url_block_count(const pt_net_rule_set_t *set) {
    return (set != NULL) ? set->block_url_input_count : 0;
}

size_t pt_net_rule_set_regex_block_count(const pt_net_rule_set_t *set) {
    return (set != NULL) ? set->block_regexes.count : 0;
}

/* ---- URL & Evaluation Helpers ---- */

static void pt_set_result(const pt_net_rule_set_t *set, pt_net_rule_action_t action, int32_t raw_index,
                          pt_net_eval_result_t *out_result) {
    if (out_result == NULL) {
        return;
    }
    out_result->action = action;
    out_result->matched_index = raw_index;
    out_result->matched_rule = pt_set_raw_rule(set, raw_index);
}

static const char *pt_extract_lower_url_path_buf(const char *lower_url, char *stack_buf, size_t stack_cap,
                                                 char **out_heap) {
    *out_heap = NULL;
    if (lower_url == NULL || lower_url[0] == '\0') {
        return NULL;
    }
    const char *p = lower_url;
    const char *first_slash = strchr(p, '/');
    const char *scheme = strstr(p, "://");
    const char *path_start = NULL;

    if (scheme != NULL && (first_slash == NULL || scheme < first_slash)) {
        const char *auth = scheme + 3;
        while (*auth != '\0' && *auth != '/' && *auth != '?' && *auth != '#') {
            auth++;
        }
        if (*auth == '/') {
            path_start = auth;
        }
    } else if (p[0] == '/') {
        path_start = p;
    }
    if (path_start == NULL) {
        return NULL;
    }
    const char *end = path_start;
    while (*end != '\0' && *end != '?' && *end != '#') {
        end++;
    }
    size_t path_len = (size_t)(end - path_start);
    char *dst = stack_buf;
    if (path_len >= stack_cap) {
        dst = (char *)malloc(path_len + 1U);
        if (dst == NULL) {
            return NULL;
        }
        *out_heap = dst;
    }
    if (path_len > 0) {
        memcpy(dst, path_start, path_len);
    }
    dst[path_len] = '\0';
    return dst;
}

static bool pt_eval_regex_vec(const pt_net_rule_set_t *set, const pt_regex_vec_t *v, const char *lower_host,
                              const char *text, int32_t *out_raw_index, pt_net_rule_action_t *out_action) {
    if (set == NULL || v == NULL || v->count == 0 || !set->has_regex_ops || set->regex_ops.matches == NULL ||
        text == NULL || text[0] == '\0') {
        return false;
    }
    if (v->host_map.count == 0 || lower_host == NULL || lower_host[0] == '\0') {
        for (size_t i = 0; i < v->count; i++) {
            if (set->regex_ops.matches(v->items[i].compiled, text, set->regex_ops.ctx)) {
                if (out_raw_index != NULL) {
                    *out_raw_index = v->items[i].raw_index;
                }
                if (out_action != NULL) {
                    *out_action = v->items[i].action;
                }
                return true;
            }
        }
        return false;
    }

    char host_buf[256];
    const char *host_cand = lower_host;
    if (lower_host[0] != '[') {
        const char *colon = strchr(lower_host, ':');
        if (colon != NULL) {
            size_t h_len = (size_t)(colon - lower_host);
            if (h_len > 0 && h_len < sizeof(host_buf)) {
                memcpy(host_buf, lower_host, h_len);
                host_buf[h_len] = '\0';
                host_cand = host_buf;
            }
        }
    }

    size_t best_idx = SIZE_MAX;
    for (size_t i = 0; i < v->unanchored.count; i++) {
        size_t idx = v->unanchored.indices[i];
        if (set->regex_ops.matches(v->items[idx].compiled, text, set->regex_ops.ctx)) {
            best_idx = idx;
            break;
        }
    }

    while (host_cand != NULL && host_cand[0] != '\0') {
        const pt_index_vec_t *bucket = pt_regex_host_map_get(&v->host_map, host_cand);
        if (bucket != NULL) {
            for (size_t i = 0; i < bucket->count; i++) {
                size_t idx = bucket->indices[i];
                if (idx >= best_idx) {
                    break;
                }
                if (set->regex_ops.matches(v->items[idx].compiled, text, set->regex_ops.ctx)) {
                    best_idx = idx;
                    break;
                }
            }
        }
        const char *dot = strchr(host_cand, '.');
        if (dot == NULL || dot[1] == '\0') {
            break;
        }
        host_cand = dot + 1;
    }

    if (best_idx != SIZE_MAX) {
        if (out_raw_index != NULL) {
            *out_raw_index = v->items[best_idx].raw_index;
        }
        if (out_action != NULL) {
            *out_action = v->items[best_idx].action;
        }
        return true;
    }
    return false;
}

static bool pt_eval_host_probes_regex_vec(const pt_net_rule_set_t *set, const pt_regex_vec_t *v, const char *lower_host,
                                          const char *host_str, int32_t *out_raw_index) {
    if (set == NULL || v->count == 0 || !set->has_regex_ops || set->regex_ops.matches == NULL || host_str == NULL ||
        host_str[0] == '\0') {
        return false;
    }
    size_t h_len = strlen(host_str);
    pt_strbuf_t probe;
    pt_sb_init(&probe, h_len + 16U);

    static const char *const kPrefixes[3] = {"https://", "http://", ""};
    for (size_t p = 0; p < 3; p++) {
        probe.len = 0;
        pt_sb_append_str(&probe, kPrefixes[p]);
        pt_sb_append_n(&probe, host_str, h_len);
        pt_sb_append_ch(&probe, '/');
        if (!probe.oom && pt_eval_regex_vec(set, v, lower_host, probe.data, out_raw_index, NULL)) {
            pt_sb_destroy(&probe);
            return true;
        }
    }
    pt_sb_destroy(&probe);
    return false;
}

bool pt_net_rule_set_eval_url(const pt_net_rule_set_t *set, const char *host, const char *url_string,
                              pt_net_eval_result_t *out_result) {
    pt_set_result(set, PT_NET_ACTION_PASS, -1, out_result);
    if (set == NULL) {
        return false;
    }

    size_t h_start = 0;
    size_t h_len = 0;
    pt_trim_span(host, &h_start, &h_len);
    char host_stack[512];
    char url_stack[512];
    char path_stack[512];
    char *host_heap = NULL;
    char *url_heap = NULL;
    char *path_heap = NULL;
    const char *lower_host =
        (h_len > 0) ? pt_lower_span_buf(host + h_start, h_len, host_stack, sizeof(host_stack), &host_heap) : NULL;
    const char *lower_url =
        (url_string != NULL && url_string[0] != '\0')
            ? pt_lower_span_buf(url_string, strlen(url_string), url_stack, sizeof(url_stack), &url_heap)
            : NULL;
    const char *lower_path = pt_extract_lower_url_path_buf(lower_url, path_stack, sizeof(path_stack), &path_heap);

    int32_t matched_raw = -1;
    pt_net_rule_action_t matched_act = PT_NET_ACTION_PASS;

    if (lower_host != NULL && pt_host_bucket_lookup(&set->allow_hosts, lower_host, &matched_raw, NULL)) {
        pt_set_result(set, PT_NET_ACTION_ALLOW, matched_raw, out_result);
        goto done_hit;
    }
    if (pt_eval_regex_vec(set, &set->allow_regexes, lower_host, url_string, &matched_raw, NULL)) {
        pt_set_result(set, PT_NET_ACTION_ALLOW, matched_raw, out_result);
        goto done_hit;
    }
    if (pt_url_rules_lookup(&set->allow_literal_urls, &set->allow_wildcard_urls, lower_url, lower_path, &matched_raw,
                            NULL)) {
        pt_set_result(set, PT_NET_ACTION_ALLOW, matched_raw, out_result);
        goto done_hit;
    }

    if (lower_host != NULL && pt_host_bucket_lookup(&set->block_hosts, lower_host, &matched_raw, &matched_act)) {
        pt_set_result(set, matched_act, matched_raw, out_result);
        goto done_hit;
    }
    if (pt_eval_regex_vec(set, &set->block_regexes, lower_host, url_string, &matched_raw, &matched_act)) {
        pt_set_result(set, matched_act, matched_raw, out_result);
        goto done_hit;
    }
    if (pt_url_rules_lookup(&set->block_literal_urls, &set->block_wildcard_urls, lower_url, lower_path, &matched_raw,
                            &matched_act)) {
        pt_set_result(set, matched_act, matched_raw, out_result);
        goto done_hit;
    }

    free(host_heap);
    free(url_heap);
    free(path_heap);
    return false;

done_hit:
    free(host_heap);
    free(url_heap);
    free(path_heap);
    return true;
}

bool pt_net_rule_set_eval_host_tunnel(const pt_net_rule_set_t *set, const char *host,
                                      pt_net_eval_result_t *out_result) {
    pt_set_result(set, PT_NET_ACTION_PASS, -1, out_result);
    if (set == NULL || set->block_host_input_count == 0 || set->has_hostless_allow) {
        return false;
    }
    size_t h_start = 0;
    size_t h_len = 0;
    pt_trim_span(host, &h_start, &h_len);
    if (h_len == 0) {
        return false;
    }
    char host_stack[512];
    char *host_heap = NULL;
    const char *lower_host = pt_lower_span_buf(host + h_start, h_len, host_stack, sizeof(host_stack), &host_heap);
    if (lower_host == NULL) {
        return false;
    }

    int32_t block_raw = -1;
    pt_net_rule_action_t block_act = PT_NET_ACTION_PASS;
    if (!pt_host_bucket_lookup(&set->block_hosts, lower_host, &block_raw, &block_act)) {
        free(host_heap);
        return false;
    }

    int32_t allow_raw = -1;
    if (pt_host_bucket_lookup(&set->allow_hosts, lower_host, &allow_raw, NULL) ||
        pt_host_bucket_lookup(&set->dns_exempt_hosts, lower_host, &allow_raw, NULL) ||
        pt_eval_host_probes_regex_vec(set, &set->dns_exempt_regexes, lower_host, host + h_start, &allow_raw)) {
        pt_set_result(set, PT_NET_ACTION_ALLOW, allow_raw, out_result);
        free(host_heap);
        return true;
    }

    pt_set_result(set, block_act, block_raw, out_result);
    free(host_heap);
    return true;
}

static bool pt_match_legacy_mitm_patterns(const char *lower_host, const char *const *legacy_patterns,
                                          size_t legacy_count) {
    if (lower_host == NULL || lower_host[0] == '\0' || legacy_patterns == NULL || legacy_count == 0) {
        return false;
    }
    size_t host_len = strlen(lower_host);
    for (size_t i = 0; i < legacy_count; i++) {
        char *pat = pt_normalize_plain_host_alloc(legacy_patterns[i], false);
        if (pat == NULL) {
            continue;
        }
        bool hit = false;
        if (strchr(pat, '*') != NULL) {
            if (strpbrk(pat, "[\\") == NULL) {
                hit = pt_glob_match_ascii(pat, lower_host);
            } else {
                hit = (fnmatch(pat, lower_host, 0) == 0);
            }
        } else {
            const char *clean = (pat[0] == '.') ? (pat + 1) : pat;
            size_t c_len = strlen(clean);
            if (c_len > 0) {
                if (strcmp(lower_host, clean) == 0) {
                    hit = true;
                } else if (host_len > c_len && lower_host[host_len - c_len - 1U] == '.' &&
                           strcmp(lower_host + (host_len - c_len), clean) == 0) {
                    hit = true;
                }
            }
        }
        free(pat);
        if (hit) {
            return true;
        }
    }
    return false;
}

bool pt_net_rule_set_eval_mitm_scope(const pt_net_rule_set_t *set, const char *host, const char *url_or_null,
                                     bool legacy_mitm_all_hosts, const char *const *legacy_patterns,
                                     size_t legacy_count, pt_net_eval_result_t *out_result) {
    pt_set_result(set, PT_NET_ACTION_MITM_BYPASS, -1, out_result);

    size_t h_start = 0;
    size_t h_len = 0;
    pt_trim_span(host, &h_start, &h_len);
    char host_stack[512];
    char url_stack[512];
    char path_stack[512];
    char *host_heap = NULL;
    char *url_heap = NULL;
    char *path_heap = NULL;
    const char *lower_host =
        (h_len > 0) ? pt_lower_span_buf(host + h_start, h_len, host_stack, sizeof(host_stack), &host_heap) : NULL;
    const char *lower_url =
        (url_or_null != NULL && url_or_null[0] != '\0')
            ? pt_lower_span_buf(url_or_null, strlen(url_or_null), url_stack, sizeof(url_stack), &url_heap)
            : NULL;
    const char *lower_path = pt_extract_lower_url_path_buf(lower_url, path_stack, sizeof(path_stack), &path_heap);
    int32_t matched_raw = -1;

    if (set != NULL) {
        /* 1. Explicit NO-MITM / PASSTHROUGH takes precedence */
        if ((lower_host != NULL && pt_host_bucket_lookup(&set->mitm_bypass_hosts, lower_host, &matched_raw, NULL)) ||
            (lower_url != NULL &&
             (pt_eval_regex_vec(set, &set->mitm_bypass_regexes, lower_host, url_or_null, &matched_raw, NULL) ||
              pt_url_rules_lookup(&set->mitm_bypass_literal_urls, &set->mitm_bypass_wildcard_urls, lower_url,
                                  lower_path, &matched_raw, NULL))) ||
            (lower_url == NULL && lower_host != NULL &&
             pt_eval_host_probes_regex_vec(set, &set->mitm_bypass_host_regexes, lower_host, host + h_start,
                                           &matched_raw))) {
            pt_set_result(set, PT_NET_ACTION_MITM_BYPASS, matched_raw, out_result);
            free(host_heap);
            free(url_heap);
            free(path_heap);
            return false;
        }

        /* 2. Explicit MITM / DECRYPT */
        if ((lower_host != NULL && pt_host_bucket_lookup(&set->mitm_decrypt_hosts, lower_host, &matched_raw, NULL)) ||
            (lower_url != NULL &&
             (pt_eval_regex_vec(set, &set->mitm_decrypt_regexes, lower_host, url_or_null, &matched_raw, NULL) ||
              pt_url_rules_lookup(&set->mitm_decrypt_literal_urls, &set->mitm_decrypt_wildcard_urls, lower_url,
                                  lower_path, &matched_raw, NULL))) ||
            (lower_url == NULL && lower_host != NULL &&
             pt_eval_host_probes_regex_vec(set, &set->mitm_decrypt_host_regexes, lower_host, host + h_start,
                                           &matched_raw))) {
            pt_set_result(set, PT_NET_ACTION_MITM_DECRYPT, matched_raw, out_result);
            free(host_heap);
            free(url_heap);
            free(path_heap);
            return true;
        }
    }

    /* 3. Legacy mitmAllHosts / mitmHostPatterns fallback */
    bool decrypt = legacy_mitm_all_hosts || pt_match_legacy_mitm_patterns(lower_host, legacy_patterns, legacy_count);
    pt_set_result(set, decrypt ? PT_NET_ACTION_MITM_DECRYPT : PT_NET_ACTION_MITM_BYPASS, -1, out_result);
    free(host_heap);
    free(url_heap);
    free(path_heap);
    return decrypt;
}
