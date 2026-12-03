/* SPDX-License-Identifier: GPL-3.0-or-later
 * Copyright (C) 2026 ArchGX contributors - https://github.com/ArchGX/ArchGX */
#include <stddef.h>
/* glibc >= 2.34's crt1.o passes no init function to __libc_start_main and
 * leaves running the program's constructors to libc; glibc 2.26 expects the
 * init function from crt1, so constructors (e.g. libnl's) never run there.
 * Programs that need them link with -Wl,--wrap=main: this runs them first. */
extern void (*__preinit_array_start[])(int, char **, char **) __attribute__((weak));
extern void (*__preinit_array_end[])(int, char **, char **) __attribute__((weak));
extern void (*__init_array_start[])(int, char **, char **) __attribute__((weak));
extern void (*__init_array_end[])(int, char **, char **) __attribute__((weak));
extern int __real_main(int, char **, char **);
int __wrap_main(int argc, char **argv, char **envp)
{
	size_t i, n;
	n = __preinit_array_end - __preinit_array_start;
	for (i = 0; i < n; i++) __preinit_array_start[i](argc, argv, envp);
	n = __init_array_end - __init_array_start;
	for (i = 0; i < n; i++) __init_array_start[i](argc, argv, envp);
	return __real_main(argc, argv, envp);
}
