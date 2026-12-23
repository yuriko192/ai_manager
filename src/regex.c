#include <regex.h>
#include <stdlib.h>

// The size of regex_t differs per platform and Zig cannot always translate it, so it stays on this side.

regex_t *aim_regex_new(const char *pattern, int ignore_case) {
    regex_t *re = malloc(sizeof *re);
    if (!re) return NULL;
    if (regcomp(re, pattern, REG_EXTENDED | (ignore_case ? REG_ICASE : 0)) != 0) {
        free(re);
        return NULL;
    }
    return re;
}

int aim_regex_find(const regex_t *re, const char *text, size_t *start, size_t *end) {
    regmatch_t match;
    if (regexec(re, text, 1, &match, 0) != 0) return 0;
    *start = (size_t)match.rm_so;
    *end = (size_t)match.rm_eo;
    return 1;
}

void aim_regex_free(regex_t *re) {
    regfree(re);
    free(re);
}
