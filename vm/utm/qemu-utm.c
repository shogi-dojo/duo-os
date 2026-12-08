/* SPDX-License-Identifier: GPL-3.0-or-later */
/*
 * qemu-utm: run the QEMU that UTM.app ships (a framework, not a program) from
 * the command line, for duo-vm with GPU acceleration: UTM's build has
 * virglrenderer on ANGLE (Metal), which Homebrew's QEMU lacks.
 *
 *   qemu-utm <qemu-system-aarch64 arguments>
 *
 * UTM's own launcher does the same: qemu_init, qemu_main_loop, qemu_cleanup.
 * Built and ad-hoc signed with the hypervisor entitlement by vm/utm/build.sh.
 */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>

#ifndef UTM_APP
#define UTM_APP "/Applications/UTM.app"
#endif

int main(int argc, char **argv)
{
    const char *app = getenv("UTM_APP");
    char path[1024];

    snprintf(path, sizeof(path),
             "%s/Contents/Frameworks/qemu-aarch64-softmmu.framework/qemu-aarch64-softmmu",
             app ? app : UTM_APP);
    void *qemu = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!qemu) {
        fprintf(stderr, "qemu-utm: %s\n", dlerror());
        return 1;
    }
    void (*init)(int, char **) = (void (*)(int, char **))dlsym(qemu, "qemu_init");
    int (*loop)(void) = (int (*)(void))dlsym(qemu, "qemu_main_loop");
    void (*cleanup)(int) = (void (*)(int))dlsym(qemu, "qemu_cleanup");
    if (!init || !loop || !cleanup) {
        fprintf(stderr, "qemu-utm: %s: no qemu_init/qemu_main_loop/qemu_cleanup\n", path);
        return 1;
    }
    init(argc, argv);
    int status = loop();
    cleanup(status);
    return status;
}
