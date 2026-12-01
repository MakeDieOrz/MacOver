#ifndef PT_NET_RULE_CORE_H
#define PT_NET_RULE_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum pt_net_rule_action {
    PT_NET_ACTION_PASS = 0,
    PT_NET_ACTION_ALLOW = 1,
    PT_NET_ACTION_BLOCK_DEFAULT = 2,
    PT_NET_ACTION_BLOCK_MOCK200 = 3,
    PT_NET_ACTION_BLOCK_FAIL = 4,
    PT_NET_ACTION_MITM_DECRYPT = 5,
    PT_NET_ACTION_MITM_BYPASS = 6
} pt_net_rule_action_t;

typedef enum pt_net_rule_kind {
    PT_NET_KIND_DOMAIN = 0,
    PT_NET_KIND_SUFFIX = 1,
    PT_NET_KIND_KEYWORD = 2,
    PT_NET_KIND_URL = 3,
    PT_NET_KIND_REGEX = 4
} pt_net_rule_kind_t;

typedef struct pt_net_rule_meta {
    bool is_enabled;
    bool is_allow;
    pt_net_rule_action_t action;
    pt_net_rule_kind_t kind;
    char body[1024];
} pt_net_rule_meta_t;

typedef struct pt_net_eval_result {
    pt_net_rule_action_t action;
    int32_t matched_index;
    const char *matched_rule;
} pt_net_eval_result_t;

typedef struct pt_net_regex_ops {
    void *(*compile)(const char *pattern, void *ctx);
    bool (*matches)(void *compiled, const char *text, void *ctx);
    void (*release)(void *compiled, void *ctx);
    void *ctx;
} pt_net_regex_ops_t;

typedef struct pt_net_rule_set pt_net_rule_set_t;

bool pt_net_rule_is_enabled(const char *raw_line);
bool pt_net_rule_is_importable(const char *raw_line);
size_t pt_net_rule_active_body(const char *raw_line, char *out_buf, size_t out_cap);
size_t pt_net_rule_strip_inline_comment(const char *raw_line, char *out_buf, size_t out_cap);
bool pt_net_rule_classify_line(const char *raw_line, pt_net_rule_meta_t *out_meta);
size_t pt_net_rule_normalize_allow(const char *raw_line, char *out_buf, size_t out_cap);
size_t pt_net_rule_normalize_plain_host(const char *raw_host, bool exact_only, char *out_buf, size_t out_cap);

pt_net_rule_set_t *pt_net_rule_set_compile(const char *const *raw_lines, size_t count,
                                           const pt_net_regex_ops_t *regex_ops);
void pt_net_rule_set_destroy(pt_net_rule_set_t *set);

bool pt_net_rule_set_has_host_block_rules(const pt_net_rule_set_t *set);
bool pt_net_rule_set_has_hostless_allow(const pt_net_rule_set_t *set);
size_t pt_net_rule_set_host_block_count(const pt_net_rule_set_t *set);
size_t pt_net_rule_set_url_block_count(const pt_net_rule_set_t *set);
size_t pt_net_rule_set_regex_block_count(const pt_net_rule_set_t *set);

bool pt_net_rule_set_eval_url(const pt_net_rule_set_t *set, const char *host, const char *url_string,
                              pt_net_eval_result_t *out_result);

bool pt_net_rule_set_eval_host_tunnel(const pt_net_rule_set_t *set, const char *host, pt_net_eval_result_t *out_result);

bool pt_net_rule_set_eval_mitm_scope(const pt_net_rule_set_t *set, const char *host, const char *url_or_null,
                                     bool legacy_mitm_all_hosts, const char *const *legacy_patterns,
                                     size_t legacy_count, pt_net_eval_result_t *out_result);

#ifdef __cplusplus
}
#endif

#endif /* PT_NET_RULE_CORE_H */
