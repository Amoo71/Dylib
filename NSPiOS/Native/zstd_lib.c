/* libzstd (Packen und Entpacken) als eine Übersetzungseinheit (wie zstds build/single_file_libs/zstd-in.c,
 * ohne Multithreading und Wörterbuch-Training). Die Quellen lädt scripts/fetch_deps.sh nach Vendor/zstd;
 * die Pfade werden direkt eingebunden, damit keine andere zstd.h aus SDK oder Suchpfaden dazwischenkommt.
 * Gebraucht von py/backports/zstd.py: der Upstream-Shader-Cache packt seine Einträge mit ZstdCompressor. */
#define DEBUGLEVEL 0
#define MEM_MODULE
#undef  XXH_NAMESPACE
#define XXH_NAMESPACE ZSTD_
#undef  XXH_PRIVATE_API
#define XXH_PRIVATE_API
#undef  XXH_INLINE_ALL
#define XXH_INLINE_ALL
#define ZSTD_LEGACY_SUPPORT 0
#define ZSTD_TRACE 0
#define ZSTD_DISABLE_ASM 1
#define ZSTD_STATIC_LINKING_ONLY

#include "../Vendor/zstd/lib/zstd.h"

#define ZSTD_DEPS_NEED_MALLOC
#define ZSTD_DEPS_NEED_MATH64
#include "../Vendor/zstd/lib/common/zstd_deps.h"

#include "../Vendor/zstd/lib/common/debug.c"
#include "../Vendor/zstd/lib/common/entropy_common.c"
#include "../Vendor/zstd/lib/common/error_private.c"
#include "../Vendor/zstd/lib/common/fse_decompress.c"
#include "../Vendor/zstd/lib/common/threading.c"
#include "../Vendor/zstd/lib/common/pool.c"
#include "../Vendor/zstd/lib/common/zstd_common.c"

#include "../Vendor/zstd/lib/compress/fse_compress.c"
#include "../Vendor/zstd/lib/compress/hist.c"
#include "../Vendor/zstd/lib/compress/huf_compress.c"
#include "../Vendor/zstd/lib/compress/zstd_compress_literals.c"
#include "../Vendor/zstd/lib/compress/zstd_compress_sequences.c"
#include "../Vendor/zstd/lib/compress/zstd_compress_superblock.c"
#include "../Vendor/zstd/lib/compress/zstd_preSplit.c"
#include "../Vendor/zstd/lib/compress/zstd_compress.c"
#include "../Vendor/zstd/lib/compress/zstd_double_fast.c"
#include "../Vendor/zstd/lib/compress/zstd_fast.c"
#include "../Vendor/zstd/lib/compress/zstd_lazy.c"
#include "../Vendor/zstd/lib/compress/zstd_ldm.c"
#include "../Vendor/zstd/lib/compress/zstd_opt.c"

#include "../Vendor/zstd/lib/decompress/huf_decompress.c"
#include "../Vendor/zstd/lib/decompress/zstd_ddict.c"
#include "../Vendor/zstd/lib/decompress/zstd_decompress.c"
#include "../Vendor/zstd/lib/decompress/zstd_decompress_block.c"
