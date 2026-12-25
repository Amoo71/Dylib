#ifndef NSPIOS_PYTHON_BRIDGE_H
#define NSPIOS_PYTHON_BRIDGE_H

#include <stddef.h>

/// Starts the embedded Python interpreter (once). 0 = ok, otherwise the error text is in `err`.
int nspios_py_init(const char *home, const char *const *paths, int count, char *err, size_t errlen);

/// Runs Python code with the GIL. 0 = ok, -1 = error (traceback in `err`).
int nspios_py_run(const char *code, char *err, size_t errlen);

#endif
