#include <stdio.h>  // Standard input/output definitions
#include <stdlib.h> // Standard library
#include <string.h> // String handling functions

#include "logging.h"
#include "global_vars.h"
#include "utilities.h"
#include "../nvimcom/src/common.h"
#include "complete.h"
#include "lsp.h"

// The kind numbers are from vim.lsp.protocol.CompletionItemKind
static const char *kind_tbl[16][2] = {
    {"a", "6"},  //  function arg      Variable
    {"c", "5"},  //  data.frame column Field
    {"n", "12"}, //  numeric           Value
    {"f", "5"},  //  factor            Field
    {"t", "1"},  //  character         Text
    {"F", "3"},  //  function          Function
    {"d", "22"}, //  data.frame        Struct
    {"l", "22"}, //  list              Struct
    {"4", "7"},  //  S4                Class
    {"7", "7"},  //  S7                Class
    {"b", "2"},  //  logical           Method
    {"L", "9"},  //  library           Module
    {"C", "4"},  //  control           Constructor
    {"e", "8"},  //  environment       Interface
    {"p", "23"}, //  promise           Event
    {"o", "25"}, //  other             TypeParameter
};

static char *cmp_buf;              // Completion buffer
static size_t cmp_buf_sz = 163840; // Completion buffer size

static const char *get_kind(const char *cls) {
    for (size_t i = 0; i < 16; i++)
        if (*kind_tbl[i][0] == *cls)
            return kind_tbl[i][1];
    Log("get_kind: %s", cls);
    return kind_tbl[15][1];
}

static int count_twice(const char *b1, const char *b2, const char ch) {
    int n1 = 0;
    int n2 = 0;
    for (unsigned long i = 0; i < strlen(b1); i++)
        if (b1[i] == ch)
            n1++;
    for (unsigned long i = 0; i < strlen(b2); i++)
        if (b2[i] == ch)
            n2++;
    return n1 == n2;
}

static char *find_obj(char *objls, const char *dfbase) {
    while (*objls != 0) {
        if (str_here(objls, dfbase)) {
            return objls;
        } else {
            while (*objls != '\n')
                objls++;
            objls++;
        }
    }
    return NULL;
}

static char *get_df_cols(const char *dtfrm, const char *base, char *p) {
    size_t skip = strlen(dtfrm) + 1; // The data.frame name + "$"
    char dfbase[64];
    snprintf(dfbase, 63, "%s$%s", dtfrm, base ? base : "");
    const char *s = NULL;

    if (glbnv_buffer)
        s = find_obj(glbnv_buffer, dfbase);

    if (!s) {
        LibList *lib = loaded_libs;
        while (lib) {
            if (lib->pkg->objls) {
                s = find_obj(lib->pkg->objls, dfbase);
                if (s)
                    break;
            }
            lib = lib->next;
        }
    }

    if (!s)
        return p;

    while (*s && str_here(s, dfbase)) {
        // Avoid buffer overflow if the information is bigger than
        // cmp_buf.
        size_t nsz = strlen(s) + 1024 + (p - cmp_buf);
        if (cmp_buf_sz < nsz)
            p = grow_buffer(&cmp_buf, &cmp_buf_sz, nsz - cmp_buf_sz + 32768);

        p = str_cat(p, "{\"label\":\"");
        p = str_cat(p, s + skip);
        p = str_cat(p, "\",\"sortText\":\"_");
        p = str_cat(p, s + skip);
        p = str_cat(p, "\",\"cls\":\"c\",\"kind\":5,\"env\":\"");
        p = str_cat(p, dtfrm);
        p = str_cat(p, "\"},");

        while (*s != '\n')
            s++;
        s++;
    }
    return p;
}

// Check if `name` is in `list`, a sequence of '\0'-terminated strings ending
// with an empty string.
static int in_name_list(const char *list, const char *name) {
    while (*list) {
        if (strcmp(list, name) == 0)
            return 1;
        list += strlen(list) + 1;
    }
    return 0;
}

// Return the menu items for auto completion, but don't include function
// usage, and tittle and description of objects to avoid extremely large data
// transfer. Objects whose names are in `hidden` (see in_name_list()) are
// skipped.
static char *parse_objls(const char *s, const char *base, const char *pkg,
                         const char *lib, const char *hidden, char *p) {
    int i;
    size_t nsz;
    const char *f[7];
    char order[4];

    while (*s != 0) {
        int z = fuzzy_find(s, base);
        if (*base == '\0' || z) {
            i = 0;
            while (i < 7) {
                f[i] = s;
                i++;
                while (*s != 0)
                    s++;
                s++;
            }
            while (*s != '\n' && *s != 0)
                s++;
            if (*s == '\n')
                s++;

            // Skip elements of lists unless the user is really looking for
            // them, and skip lists if the user is looking for one of its
            // elements.
            if (!count_twice(base, f[0], '@'))
                continue;
            if (!count_twice(base, f[0], '$'))
                continue;
            if (!count_twice(base, f[0], '['))
                continue;

            // Shadowed by a symbol defined in the buffer
            if (hidden && in_name_list(hidden, f[0]))
                continue;

            // Avoid buffer overflow if the information is bigger than
            // cmp_buf.
            nsz = 1024 + (p - cmp_buf);
            if (cmp_buf_sz < nsz)
                p = grow_buffer(&cmp_buf, &cmp_buf_sz,
                                nsz - cmp_buf_sz + 32768);

            p = str_cat(p, "{\"label\":\"");
            if (pkg) {
                p = str_cat(p, pkg);
                p = str_cat(p, "::");
            }
            p = str_cat(p, f[0]);
            p = str_cat(p, "\",\"sortText\":\"");
            snprintf(order, 3, "%02d", z);
            p = str_cat(p, order);
            if (pkg) {
                p = str_cat(p, pkg);
                p = str_cat(p, "::");
            }
            p = str_cat(p, f[0]);
            p = str_cat(p, "\",\"cls\":\"");
            p = str_cat(p, f[1]);
            p = str_cat(p, "\",\"kind\":");
            p = str_cat(p, get_kind(f[1]));
            if (lib) {
                p = str_cat(p, ",\"env\":\"");
                p = str_cat(p, lib);
            }
            p = str_cat(p, "\"},");
            // big data will be truncated.
        } else {
            while (*s != '\n')
                s++;
            s++;
        }
    }
    return p;
}

static char *complete_args(char *p, const char *s, const char *funcnm,
                           const char *libnm) {
    const char *a;
    char order[16];
    while (*s)
        s++;
    s++;
    if (*s == 'F') { // Check if it's a function
        int i;
        i = 3;
        while (i) {
            s++;
            if (*s == 0)
                i--;
        }
        s++;
        int o = 0;
        while (*s) {
            p = str_cat(p, "{\"label\":\"");
            a = s;
            while (*a != '\x05' && *a != '\x04')
                a++;
            char *b = calloc(a - s + 2, sizeof(char));
            i = 0;
            while (*s != '\x05' && *s != '\x04') {
                b[i] = *s;
                i++;
                s++;
            }
            p = str_cat(p, b);
            free(b);
            p = str_cat(p, " = \",\"sortText\":\"_");
            o++;
            snprintf(order, 15, "%02d", o);
            p = str_cat(p, order);
            p = str_cat(p, "\",\"cls\":\"a\",\"kind\":6,\"env\":\"");
            p = str_cat(p, libnm);
            p = str_cat(p, ":");
            p = str_cat(p, funcnm);
            p = str_cat(p, "\"},");
            if (*s == '\x04') {
                // skip default value
                s++;
                while (*s != '\x05') {
                    i++;
                    s++;
                }
            }
            s++;
        }
    }
    return p;
}

static char *seek_fun_complete_args(char *p, char *funcnm) {
    // Check if function is "pkg::fun"
    char *pkg = NULL;
    LibList *lib;
    if (strstr(funcnm, "::")) {
        pkg = funcnm;
        funcnm = strstr(funcnm, "::");
        *funcnm = 0;
        funcnm++;
        funcnm++;
        lib = inst_libs;
    } else {
        lib = loaded_libs;
    }

    while (lib) {
        if (lib->pkg->objls &&
            (pkg == NULL || (strcmp(lib->pkg->name, pkg) == 0))) {
            const char *s = lib->pkg->objls;
            while (*s != 0) {
                if (strcmp(s, funcnm) == 0) {
                    p = complete_args(p, s, funcnm, lib->pkg->name);
                    return p;
                } else {
                    while (*s != '\n')
                        s++;
                    s++;
                }
            }
        }
        lib = lib->next;
    }
    return p;
}

static void complete_instlibs(char *p, const char *base) {
    LibList *lib = inst_libs;
    while (lib) {
        if (!base || (str_here(lib->pkg->name, base))) {
            size_t len = p - cmp_buf + 1024;
            if (cmp_buf_sz < len)
                p = grow_buffer(&cmp_buf, &cmp_buf_sz,
                                len - cmp_buf_sz + 32768);

            p = str_cat(p, "{\"label\":\"");
            p = str_cat(p, lib->pkg->name);
            p = str_cat(p, "\",\"cls\":\"L\",\"kind\":9},");
        }
        lib = lib->next;
    }
}

// Add the symbols defined in the buffer and visible at the cursor position.
// They are sent by R.nvim as "name:kind name:kind ...", where kind is "F"
// (function), "v" (variable) or "a" (function parameter), followed by "g"
// if the symbol is defined at file level (outside any function).
//
// A symbol defined inside a function shadows the .GlobalEnv object with the
// same name: its name is appended to `hidden` (see in_name_list()), so that
// the .GlobalEnv object is not offered too. A symbol defined at file level
// is probably the same object as in .GlobalEnv, which has more information
// (class, ...): it is only offered if it isn't in .GlobalEnv yet.
// `hidden` must have room for strlen(locals) + 2 bytes.
static char *add_local_symbols(char *locals, char *p, char *hidden) {
    char *s = locals;
    char *h = hidden;
    while (s && *s) {
        char *end = strchr(s, ' ');
        if (end)
            *end = '\0';
        char *colon = strrchr(s, ':');
        if (colon && colon != s) {
            *colon = '\0';
            int file_level = colon[1] && colon[2] == 'g';
            // Skip file level symbols already offered from .GlobalEnv
            if (file_level && glbnv_buffer && seek_word(glbnv_buffer, s)) {
                s = end ? end + 1 : NULL;
                continue;
            }
            if (!file_level) {
                strcpy(h, s);
                h += strlen(s) + 1;
            }
            const char *kind = "6";
            const char *doc = "Local variable";
            if (colon[1] == 'F') {
                kind = "3";
                doc = "Local function";
            } else if (colon[1] == 'a') {
                doc = "Function parameter";
            }

            size_t nsz = strlen(s) * 2 + 256 + (p - cmp_buf);
            if (cmp_buf_sz < nsz)
                p = grow_buffer(&cmp_buf, &cmp_buf_sz,
                                nsz - cmp_buf_sz + 32768);

            p = str_cat(p, "{\"label\":\"");
            p = str_cat(p, s);
            p = str_cat(p, "\",\"sortText\":\"00");
            p = str_cat(p, s);
            p = str_cat(p, "\",\"kind\":");
            p = str_cat(p, kind);
            p = str_cat(p, ",\"documentation\":{\"kind\":\"markdown\","
                           "\"value\":\"");
            p = str_cat(p, doc);
            p = str_cat(p, "\"}},");
        }
        s = end ? end + 1 : NULL;
    }
    *h = '\0';
    return p;
}

void complete(const char *params) {
    Log("complete: %s", params);
    char *id = strstr(params, "\"orig_id\":");
    char *base = strstr(params, "\"base\":\"");
    char *fnm = strstr(params, "\"fnm\":\"");
    char *df = strstr(params, "\"df\":\"");
    char *fargs = strstr(params, "\"fargs\":\"");
    char *locals = strstr(params, "\"locals\":\"");
    cut_json_int(&id, 10);
    cut_json_str(&base, 8);
    cut_json_str(&fnm, 7);
    cut_json_str(&df, 6);
    cut_json_str(&fargs, 9);
    cut_json_str(&locals, 10);
    if (base && *base == ' ')
        base = NULL;

    Log("complete(id=%s, base=%s, fnm=%s, df=%s, fargs=%s)", id, base, fnm, df,
        fargs);

    char *p;
    memset(cmp_buf, 0, cmp_buf_sz);
    p = cmp_buf;

    // Get menu completion for installed libraries
    if (fnm && *fnm == '#') {
        complete_instlibs(p, base);
        send_menu_items(cmp_buf, id);
        return;
    }

    if (fargs || fnm) {
        if (fargs) {
            replace_char(fargs, '\x13', '"');
            // Insert arguments of .GlobalEnv function
            p = str_cat(p, fargs);
        } else {
            // Completion of arguments of a library's function
            const char *s = NULL;
            if (glbnv_buffer) {
                s = seek_word(glbnv_buffer, fnm);
                if (s && is_function(s)) {
                    p = complete_args(p, s, fnm, ".GlobalEnv");
                }
            }

            if (!s)
                p = seek_fun_complete_args(p, fnm);

            // Add columns of a data.frame
            if (df) {
                p = get_df_cols(df, base, p);
            }
        }

        // base will be empty if completing only function arguments
        if (!base) {
            send_menu_items(cmp_buf, id);
            return;
        }
    }

    // Symbols defined in the buffer come first
    char *hidden = NULL;
    if (locals && base) {
        hidden = malloc(strlen(locals) + 2);
        if (hidden)
            p = add_local_symbols(locals, p, hidden);
    }

    // Finish filling the cmp_buf
    if (glbnv_buffer && base)
        p = parse_objls(glbnv_buffer, base, NULL, ".GlobalEnv", hidden, p);
    free(hidden);

    if (base) {
        // Check if base is "pkg::fun"
        char *pkg = NULL;
        int pkg_compl = 1;
        LibList *lib;
        if (strstr(base, "::")) {
            pkg_compl = 0;
            pkg = base;
            base = strstr(base, "::");
            *base = 0;
            base++;
            base++;
            lib = inst_libs;
        } else {
            lib = loaded_libs;
        }
        Log("LIB: %p, base: %s, pkg: %s", (void *)lib, base, pkg);
        while (lib) {
            if (pkg == NULL || (strcmp(lib->pkg->name, pkg) == 0))
                p = parse_objls(lib->pkg->objls, base, pkg, lib->pkg->name,
                                NULL, p);
            lib = lib->next;
        }

        if (pkg_compl) {
            lib = inst_libs;
            while (lib) {
                if (str_here(lib->pkg->name, base)) {
                    size_t len = p - cmp_buf + 1024;
                    if (cmp_buf_sz < len)
                        p = grow_buffer(&cmp_buf, &cmp_buf_sz,
                                        len - cmp_buf_sz + 32768);

                    p = str_cat(p, "{\"label\":\"");
                    p = str_cat(p, lib->pkg->name);
                    p = str_cat(p, "::\",\"sortText\":\"zz");
                    p = str_cat(p, lib->pkg->name);
                    p = str_cat(p, "\",\"cls\":\"L\",\"kind\":9},");
                }
                lib = lib->next;
            }
        }
    }

    send_menu_items(cmp_buf, id);
}

void complete_fig_tbl(const char *params) {
    Log("complete_fig_tbl: %s", params);

    char *id = strstr(params, "\"orig_id\":");
    char *items = strstr(params, "\"items\":[{") + 9;

    cut_json_int(&id, 10);

    char *end_items = strstr(items, "}],");
    if (end_items) {
        end_items++;
    } else {
        end_items = strstr(items, "]}");
    }
    if (!end_items)
        return;
    *end_items = '\0';
    send_menu_items(items, id);
}

void init_cmp(void) { cmp_buf = calloc(cmp_buf_sz, sizeof(char)); }
