#include <stdio.h>
#include "nspios_msl_opt.h"
int main(int c, char **v) { (void)c; static char b[1 << 22]; FILE *f = fopen(v[1], "rb"); b[fread(b, 1, sizeof b - 1, f)] = 0; char *o = nspios_msl_opt(b, atoi(v[2])); if (!o) return 3; fputs(o, stdout); return 0; }
