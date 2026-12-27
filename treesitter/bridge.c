#include "api.h"
#include <string.h>
#include <stdlib.h>
#include <ctype.h>

// ── Grammar declarations ──
extern const TSLanguage *tree_sitter_swift(void);
extern const TSLanguage *tree_sitter_python(void);
extern const TSLanguage *tree_sitter_javascript(void);
extern const TSLanguage *tree_sitter_ruby(void);
extern const TSLanguage *tree_sitter_rust(void);
extern const TSLanguage *tree_sitter_go(void);
extern const TSLanguage *tree_sitter_html(void);
extern const TSLanguage *tree_sitter_css(void);
extern const TSLanguage *tree_sitter_json(void);
extern const TSLanguage *tree_sitter_bash(void);
extern const TSLanguage *tree_sitter_c(void);
extern const TSLanguage *tree_sitter_php(void);
extern const TSLanguage *tree_sitter_markdown(void);
extern const TSLanguage *tree_sitter_markdown_inline(void);

// ── Opaque wrappers for Swift interop ──
// Swift can't import incomplete C types like TSLanguage, TSParser, TSTree.
// These wrappers use void* so Swift sees clean OpaquePointer values.

void *ts_bridge_parser_new(void) {
    return (void *)ts_parser_new();
}

void ts_bridge_parser_delete(void *parser) {
    ts_parser_delete((TSParser *)parser);
}

bool ts_bridge_parser_set_language(void *parser, void *language) {
    return ts_parser_set_language((TSParser *)parser, (const TSLanguage *)language);
}

void *ts_bridge_parser_parse_string(void *parser, const void *old_tree, const char *string, uint32_t length) {
    return (void *)ts_parser_parse_string((TSParser *)parser, (const TSTree *)old_tree, string, length);
}

void ts_bridge_tree_delete(void *tree) {
    ts_tree_delete((TSTree *)tree);
}

void *ts_bridge_tree_root_node(void *tree) {
    TSNode *node = malloc(sizeof(TSNode));
    *node = ts_tree_root_node((const TSTree *)tree);
    return (void *)node;
}

void ts_bridge_node_free(void *node) {
    free(node);
}

uint32_t ts_bridge_node_child_count(void *node) {
    return ts_node_child_count(*(TSNode *)node);
}

void *ts_bridge_node_child(void *node, uint32_t index) {
    TSNode *child = malloc(sizeof(TSNode));
    *child = ts_node_child(*(TSNode *)node, index);
    return (void *)child;
}

const char *ts_bridge_node_type(void *node) {
    return ts_node_type(*(TSNode *)node);
}

uint32_t ts_bridge_node_start_byte(void *node) {
    return ts_node_start_byte(*(TSNode *)node);
}

uint32_t ts_bridge_node_end_byte(void *node) {
    return ts_node_end_byte(*(TSNode *)node);
}

// ── Query wrappers ──

void *ts_bridge_query_new(void *language, const char *source, uint32_t source_len,
                           uint32_t *error_offset, uint32_t *error_type) {
    return (void *)ts_query_new((const TSLanguage *)language, source, source_len,
                                error_offset, (TSQueryError *)error_type);
}

void ts_bridge_query_delete(void *query) {
    ts_query_delete((TSQuery *)query);
}

uint32_t ts_bridge_query_capture_count(void *query) {
    return ts_query_capture_count((const TSQuery *)query);
}

// ── Predicate-aware query cursor ──
// tree-sitter's core `ts_query_cursor_next_capture` does NOT evaluate the
// `#match?` / `#eq?` / `#any-of?` text predicates that a highlights.scm may
// attach to a pattern.  Those predicates are returned verbatim to the host
// (via `ts_query_predicates_for_pattern`) and must be applied by us, or every
// guarded pattern fires unconditionally — e.g. `((identifier) @keyword
// (#match? @keyword "^(private|protected|public)$"))` would colour *every*
// identifier as a keyword.  This wrapper walks matches instead of raw captures
// and drains only the captures of matches whose predicates all pass.

typedef struct {
    TSQueryCursor *cursor;
    const TSQuery *query;
    const char *source;
    uint32_t source_len;
    TSNode *pending_nodes;
    uint32_t *pending_capture_ids;
    uint32_t pending_count;
    uint32_t pending_pos;
    uint32_t pending_capacity;
} BridgeCursor;

// ── Minimal regex matcher ──
// Hand-written so we don't depend on <regex.h> (which breaks the SwiftPM
// Darwin module import on recent SDKs). Supports the small subset our
// highlights.scm queries actually use: ^ $ anchors, literals, [..] classes
// (ranges, negation, \d \w \s \D \W \S escapes), (..|..) groups, * + ?
// quantifiers. Unanchored patterns search the whole token; ^/$ pin to the
// token boundaries.

typedef struct { const char *t; uint32_t n; } RxTxt;

static bool rx_here(RxTxt *t, uint32_t tp, const char *p, uint32_t plen, uint32_t pp, uint32_t *out_tp);
static bool rx_group(RxTxt *t, uint32_t tp, const char *p, uint32_t plen, uint32_t pp, uint32_t *out_tp);
static bool rx_slice(RxTxt *t, uint32_t tp, const char *p, uint32_t plen, uint32_t start, uint32_t end, uint32_t *out_tp);

static bool rx_esc(char e, char c) {
    switch (e) {
        case 'd': return c>='0'&&c<='9';
        case 'w': return isalnum((unsigned char)c)||c=='_';
        case 's': return c==' '||c=='\t'||c=='\n'||c=='\r';
        case 'D': return !(c>='0'&&c<='9');
        case 'W': return !(isalnum((unsigned char)c)||c=='_');
        case 'S': return !(c==' '||c=='\t'||c=='\n'||c=='\r');
        default: return c == e;
    }
}

static bool rx_cls(const char *p, uint32_t plen, uint32_t *pp, char c) {
    uint32_t i = *pp + 1;
    bool neg = false;
    if (i < plen && p[i] == '^') { neg = true; i++; }
    bool m = false, any = false;
    while (i < plen) {
        if (p[i] == ']' && any) break;
        any = true;
        if (p[i] == '\\' && i + 1 < plen) { if (rx_esc(p[i+1], c)) m = true; i += 2; continue; }
        if (i + 2 < plen && p[i+1] == '-' && p[i+2] != ']') { if (c >= p[i] && c <= p[i+2]) m = true; i += 3; continue; }
        if (c == p[i]) m = true;
        i++;
    }
    if (i < plen && p[i] == ']') i++;
    *pp = i;
    return neg ? !m : m;
}

static bool rx_atom_simple(RxTxt *t, uint32_t tp, const char *p, uint32_t plen, uint32_t pp,
                           uint32_t *out_pp, uint32_t *out_tp) {
    if (tp >= t->n) return false;
    char c = p[pp];
    if (c == '[') { uint32_t i = pp; if (rx_cls(p, plen, &i, t->t[tp])) { *out_pp = i; *out_tp = tp+1; return true; } return false; }
    if (c == '\\' && pp+1 < plen) { if (rx_esc(p[pp+1], t->t[tp])) { *out_pp = pp+2; *out_tp = tp+1; return true; } return false; }
    if (c=='('||c==')'||c=='|'||c=='^'||c=='$'||c=='*'||c=='+'||c=='?') return false;
    if (t->t[tp] == c) { *out_pp = pp+1; *out_tp = tp+1; return true; }
    return false;
}

static void rx_skip_atom(const char *p, uint32_t plen, uint32_t *pp) {
    uint32_t i = *pp;
    if (i >= plen) return;
    char c = p[i];
    if (c == '[') {
        i++;
        if (i < plen && p[i] == '^') i++;
        if (i < plen && p[i] == ']') i++;
        while (i < plen) {
            if (p[i] == '\\') { i += 2; continue; }
            if (p[i] == ']') { i++; break; }
            i++;
        }
    } else if (c == '(') {
        uint32_t d = 0; i++;
        while (i < plen) {
            if (p[i] == '\\') { i += 2; continue; }
            if (p[i] == '(') d++;
            else if (p[i] == ')') { if (d == 0) { i++; break; } d--; }
            i++;
        }
    } else if (c == '\\') {
        i += 2;
    } else {
        i++;
    }
    *pp = i;
}

static bool rx_rep(RxTxt *t, uint32_t tp, const char *p, uint32_t plen, uint32_t atom_pp,
                   uint32_t rest_pp, uint32_t *out_tp) {
    uint32_t np, nt;
    if (rx_atom_simple(t, tp, p, plen, atom_pp, &np, &nt)) {
        if (rx_rep(t, nt, p, plen, atom_pp, rest_pp, out_tp)) return true;
    }
    return rx_here(t, tp, p, plen, rest_pp, out_tp);
}

static bool rx_group(RxTxt *t, uint32_t tp, const char *p, uint32_t plen, uint32_t pp, uint32_t *out_tp) {
    uint32_t close = pp + 1, d = 0;
    while (close < plen) {
        if (p[close] == '\\') { close += 2; continue; }
        if (p[close] == '(') d++;
        else if (p[close] == ')') { if (d == 0) break; d--; }
        close++;
    }
    uint32_t i = pp + 1;
    for (;;) {
        uint32_t j = i, dd = 0;
        while (j < close) {
            if (p[j] == '\\') { j += 2; continue; }
            if (p[j] == '(') dd++;
            else if (p[j] == ')') { if (dd == 0) break; dd--; }
            else if (p[j] == '|' && dd == 0) break;
            j++;
        }
        uint32_t bt;
        if (rx_slice(t, tp, p, plen, i, j, &bt)) {
            uint32_t rt;
            if (rx_here(t, bt, p, plen, close + 1, &rt)) { *out_tp = rt; return true; }
        }
        if (j < close && p[j] == '|') { i = j + 1; continue; }
        return false;
    }
}

static bool rx_slice(RxTxt *t, uint32_t tp, const char *p, uint32_t plen, uint32_t start, uint32_t end, uint32_t *out_tp) {
    uint32_t pp = start;
    while (pp < end) {
        char c = p[pp];
        if (c == '^') { pp++; continue; }
        if (c == '(') {
            uint32_t gt;
            if (!rx_group(t, tp, p, plen, pp, &gt)) return false;
            uint32_t close = pp + 1, d = 0;
            while (close < plen) { if (p[close]=='\\') {close+=2;continue;} if (p[close]=='(') d++; else if (p[close]==')') { if (d==0) break; d--; } close++; }
            tp = gt; pp = close + 1;
            continue;
        }
        uint32_t na_pp, na_tp;
        if (!rx_atom_simple(t, tp, p, plen, pp, &na_pp, &na_tp)) return false;
        pp = na_pp;
        if (pp < end && (p[pp]=='*'||p[pp]=='+'||p[pp]=='?')) {
            char q = p[pp]; uint32_t rest_pp = pp + 1;
            if (q == '?') {
                uint32_t o;
                if (rx_slice(t, na_tp, p, plen, rest_pp, end, &o)) { *out_tp = o; return true; }
                if (rx_slice(t, tp, p, plen, rest_pp, end, &o)) { *out_tp = o; return true; }
                return false;
            }
            // * and + inside a slice do not occur in our queries; match greedily then backtrack.
            uint32_t cur = na_tp, np2, nt2;
            while (rx_atom_simple(t, cur, p, plen, pp - 1, &np2, &nt2)) cur = nt2;
            for (;;) {
                uint32_t o;
                if (rx_slice(t, cur, p, plen, rest_pp, end, &o)) { *out_tp = o; return true; }
                if (cur <= na_tp) break;
                cur--;
            }
            if (q == '*') {
                uint32_t o;
                if (rx_slice(t, tp, p, plen, rest_pp, end, &o)) { *out_tp = o; return true; }
            }
            return false;
        }
        tp = na_tp;
    }
    *out_tp = tp;
    return true;
}

static bool rx_here(RxTxt *t, uint32_t tp, const char *p, uint32_t plen, uint32_t pp, uint32_t *out_tp) {
    for (;;) {
        if (pp >= plen) { *out_tp = tp; return true; }
        char c = p[pp];
        if (c == '$') { *out_tp = tp; return tp >= t->n; }
        if (c == '^') { pp++; continue; }
        if (c == ')' || c == '|') { *out_tp = tp; return true; }
        if (c == '(') {
            uint32_t gt;
            if (!rx_group(t, tp, p, plen, pp, &gt)) return false;
            *out_tp = gt; return true;
        }
        uint32_t atom_pp = pp;
        uint32_t after_pp = pp; rx_skip_atom(p, plen, &after_pp);
        bool has_q = after_pp < plen && (p[after_pp]=='*'||p[after_pp]=='+'||p[after_pp]=='?');
        char q = has_q ? p[after_pp] : 0;
        uint32_t rest_pp = has_q ? after_pp + 1 : after_pp;
        uint32_t na_pp, na_tp;
        bool atom_ok = rx_atom_simple(t, tp, p, plen, atom_pp, &na_pp, &na_tp);
        if (!has_q) {
            if (!atom_ok) return false;
            tp = na_tp; pp = rest_pp; continue;
        }
        if (q == '?') {
            uint32_t o;
            if (atom_ok && rx_here(t, na_tp, p, plen, rest_pp, &o)) { *out_tp = o; return true; }
            if (rx_here(t, tp, p, plen, rest_pp, &o)) { *out_tp = o; return true; }
            return false;
        }
        if (q == '*') {
            uint32_t o;
            if (atom_ok && rx_rep(t, na_tp, p, plen, atom_pp, rest_pp, &o)) { *out_tp = o; return true; }
            if (rx_here(t, tp, p, plen, rest_pp, &o)) { *out_tp = o; return true; }
            return false;
        }
        if (!atom_ok) return false;
        if (rx_rep(t, na_tp, p, plen, atom_pp, rest_pp, out_tp)) return true;
        return false;
    }
}

static bool bridge_regex_match(const char *text, uint32_t len, const char *pattern) {
    if (!text || !pattern) return false;
    RxTxt t = { text, len };
    uint32_t plen = (uint32_t)strlen(pattern);
    bool anchored = plen > 0 && pattern[0] == '^';
    uint32_t start_pp = anchored ? 1 : 0;
    for (uint32_t tp = 0; tp <= len; tp++) {
        uint32_t ot;
        if (rx_here(&t, tp, pattern, plen, start_pp, &ot)) return true;
        if (anchored) break;
    }
    return false;
}

// Find the text of a capture (by its global capture id) inside a match.
static const char *bridge_capture_text(const TSQueryMatch *match, uint32_t capture_id,
                                       const char *source, uint32_t *len_out) {
    for (uint16_t k = 0; k < match->capture_count; k++) {
        if (match->captures[k].index == capture_id) {
            TSNode node = match->captures[k].node;
            uint32_t s = ts_node_start_byte(node);
            uint32_t e = ts_node_end_byte(node);
            *len_out = e - s;
            return source + s;
        }
    }
    return NULL;
}

static bool bridge_predicates_pass(const TSQuery *query, const TSQueryMatch *match,
                                   const char *source, uint32_t source_len) {
    uint32_t step_count = 0;
    const TSQueryPredicateStep *steps =
        ts_query_predicates_for_pattern(query, match->pattern_index, &step_count);
    if (!steps || step_count == 0) return true;

    uint32_t i = 0;
    while (i < step_count) {
        if (steps[i].type != TSQueryPredicateStepTypeString) { i++; continue; }
        uint32_t name_len = 0;
        const char *name = ts_query_string_value_for_id(query, steps[i].value_id, &name_len);
        (void)name_len;
        i++;

        const char *subject_text = NULL;
        uint32_t subject_len = 0;
        const char *str_args[32];
        uint32_t str_arg_lens[32];
        int str_count = 0;

        while (i < step_count && steps[i].type != TSQueryPredicateStepTypeDone) {
            if (steps[i].type == TSQueryPredicateStepTypeCapture) {
                subject_text = bridge_capture_text(match, steps[i].value_id, source, &subject_len);
            } else if (steps[i].type == TSQueryPredicateStepTypeString) {
                if (str_count < 32) {
                    uint32_t sl = 0;
                    str_args[str_count] = ts_query_string_value_for_id(query, steps[i].value_id, &sl);
                    str_arg_lens[str_count] = sl;
                    str_count++;
                }
            }
            i++;
        }
        i++; // skip Done sentinel

        bool result = true;
        if (strcmp(name, "eq?") == 0 || strcmp(name, "eq") == 0) {
            result = subject_text && str_count > 0
                && (int)subject_len == (int)str_arg_lens[0]
                && strncmp(subject_text, str_args[0], subject_len) == 0;
        } else if (strcmp(name, "not-eq?") == 0) {
            result = !(subject_text && str_count > 0
                && (int)subject_len == (int)str_arg_lens[0]
                && strncmp(subject_text, str_args[0], subject_len) == 0);
        } else if (strcmp(name, "match?") == 0) {
            result = subject_text && str_count > 0
                && bridge_regex_match(subject_text, subject_len, str_args[0]);
        } else if (strcmp(name, "not-match?") == 0) {
            result = !(subject_text && str_count > 0
                && bridge_regex_match(subject_text, subject_len, str_args[0]));
        } else if (strcmp(name, "any-of?") == 0) {
            result = false;
            if (subject_text) {
                for (int k = 0; k < str_count; k++) {
                    if ((int)subject_len == (int)str_arg_lens[k]
                        && strncmp(subject_text, str_args[k], subject_len) == 0) {
                        result = true;
                        break;
                    }
                }
            }
        } else if (strcmp(name, "not-any-of?") == 0) {
            bool found = false;
            if (subject_text) {
                for (int k = 0; k < str_count; k++) {
                    if ((int)subject_len == (int)str_arg_lens[k]
                        && strncmp(subject_text, str_args[k], subject_len) == 0) {
                        found = true;
                        break;
                    }
                }
            }
            result = !found;
        }
        // Unknown predicate → leave as-is (do not filter).

        if (!result) return false;
    }
    return true;
}

void *ts_bridge_query_cursor_new(void) {
    BridgeCursor *bc = malloc(sizeof(BridgeCursor));
    bc->cursor = ts_query_cursor_new();
    bc->query = NULL;
    bc->source = NULL;
    bc->source_len = 0;
    bc->pending_nodes = NULL;
    bc->pending_capture_ids = NULL;
    bc->pending_count = 0;
    bc->pending_pos = 0;
    bc->pending_capacity = 0;
    return (void *)bc;
}

void ts_bridge_query_cursor_delete(void *cursor) {
    if (!cursor) return;
    BridgeCursor *bc = (BridgeCursor *)cursor;
    free(bc->pending_nodes);
    free(bc->pending_capture_ids);
    ts_query_cursor_delete(bc->cursor);
    free(bc);
}

void ts_bridge_query_cursor_exec(void *cursor, void *query, void *node,
                                  const char *source, uint32_t source_len) {
    BridgeCursor *bc = (BridgeCursor *)cursor;
    bc->query = (const TSQuery *)query;
    bc->source = source;
    bc->source_len = source_len;
    bc->pending_count = 0;
    bc->pending_pos = 0;
    ts_query_cursor_exec(bc->cursor, (const TSQuery *)query, *(TSNode *)node);
}

bool ts_bridge_query_cursor_next_capture(void *cursor, uint32_t *match_id_out,
                                          uint32_t *capture_index_out, void **node_out) {
    BridgeCursor *bc = (BridgeCursor *)cursor;
    for (;;) {
        if (bc->pending_pos < bc->pending_count) {
            uint32_t k = bc->pending_pos++;
            TSNode *node = malloc(sizeof(TSNode));
            *node = bc->pending_nodes[k];
            *capture_index_out = bc->pending_capture_ids[k];
            *match_id_out = 0; // unused by Swift — captures are self-describing
            *node_out = (void *)node;
            return true;
        }

        TSQueryMatch match;
        if (!ts_query_cursor_next_match(bc->cursor, &match)) {
            return false;
        }

        if (bc->query && !bridge_predicates_pass(bc->query, &match, bc->source, bc->source_len)) {
            continue;
        }

        uint32_t n = match.capture_count;
        if (n > bc->pending_capacity) {
            bc->pending_capacity = n;
            bc->pending_nodes = realloc(bc->pending_nodes, n * sizeof(TSNode));
            bc->pending_capture_ids = realloc(bc->pending_capture_ids, n * sizeof(uint32_t));
        }
        for (uint32_t k = 0; k < n; k++) {
            bc->pending_nodes[k] = match.captures[k].node;
            bc->pending_capture_ids[k] = match.captures[k].index;
        }
        bc->pending_count = n;
        bc->pending_pos = 0;
    }
}

const char *ts_bridge_query_capture_name_for_id(void *query, uint32_t capture_id,
                                                  uint32_t *length) {
    return ts_query_capture_name_for_id((const TSQuery *)query, capture_id, length);
}

// ── Language wrappers ──

void *ts_bridge_language_swift(void)          { return (void *)tree_sitter_swift(); }
void *ts_bridge_language_python(void)         { return (void *)tree_sitter_python(); }
void *ts_bridge_language_javascript(void)     { return (void *)tree_sitter_javascript(); }
void *ts_bridge_language_ruby(void)           { return (void *)tree_sitter_ruby(); }
void *ts_bridge_language_rust(void)           { return (void *)tree_sitter_rust(); }
void *ts_bridge_language_go(void)             { return (void *)tree_sitter_go(); }
void *ts_bridge_language_html(void)           { return (void *)tree_sitter_html(); }
void *ts_bridge_language_css(void)            { return (void *)tree_sitter_css(); }
void *ts_bridge_language_json(void)           { return (void *)tree_sitter_json(); }
void *ts_bridge_language_bash(void)           { return (void *)tree_sitter_bash(); }
void *ts_bridge_language_c(void)              { return (void *)tree_sitter_c(); }
void *ts_bridge_language_php(void)            { return (void *)tree_sitter_php(); }
void *ts_bridge_language_markdown(void)       { return (void *)tree_sitter_markdown(); }
void *ts_bridge_language_markdown_inline(void){ return (void *)tree_sitter_markdown_inline(); }