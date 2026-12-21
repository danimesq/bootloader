/*
 * Production Relibc AArch32 TLS bootstrap smoke.
 *
 * This program is linked with relibc's real libcrt0.a and librelibc.a.
 * The parent assembly supplies the real Redox startup capabilities and the
 * ELF auxv, then starts this image at _start in a distinct Proc context.
 */
typedef unsigned int u32;
typedef unsigned long usize;

struct relibc_tls_index {
    usize module;
    usize offset;
};

extern void *__tls_get_addr(struct relibc_tls_index *index);
extern long write(int fd, const void *buffer, usize length);

/* Keep this as the first TLS input section so its PT_TLS offset is zero. */
__thread volatile u32 armv7_tls_dtv_probe
    __attribute__((section(".tdata.000"), used)) = 0x12345678u;
__thread volatile u32 armv7_tls_bss_probe
    __attribute__((section(".tbss.000"), used));

/* Shared with the assembly parent, which observes and reaps this child. */
volatile u32 armv7_relibc_tls_result;
volatile u32 armv7_relibc_tls_heartbeat;

static const char success_message[] =
    "ARMV7: PRODUCTION RELIBC TLS DTV PASSED\r\n";
static const char failure_message[] =
    "ARMV7: PRODUCTION RELIBC TLS DTV FAILED\r\n";

static usize read_thread_pointer(void) {
    usize value;
    __asm__ volatile(
        "mrc p15, 0, %0, c13, c0, 2"
        : "=r"(value)
        :
        : "memory"
    );
    return value;
}

static __attribute__((noreturn)) void wait_for_parent(void) {
    /* Keep the child alive until the parent observes the result and ForceKills it. */
    for (;;) {
        ++armv7_relibc_tls_heartbeat;
        __asm__ volatile(
            "mov r7, #158\n\t"
            "svc #0"
            :
            :
            : "r0", "r1", "r2", "r3", "r7", "r12", "memory", "cc"
        );
    }
}

static __attribute__((noreturn)) void fail(u32 code) {
    armv7_relibc_tls_result = 0xBAD00000u | (code & 0xFFFFu);
    (void)write(1, failure_message, sizeof(failure_message) - 1);
    wait_for_parent();
}

int main(int argc, char **argv, char **envp) {
    (void)argv;
    (void)envp;

    usize stack_pointer;
    __asm__ volatile("mov %0, sp" : "=r"(stack_pointer));

    if ((stack_pointer & 7u) != 0) {
        return fail(1);
    }
    if (argc != 1) {
        return fail(2);
    }

    /* AArch32 Redox uses Variant I: TP is the TCB page's allocation base. */
    const usize tp = read_thread_pointer();
    if (tp == 0) {
        return fail(3);
    }

    struct relibc_tls_index module_start = { .module = 1, .offset = 0 };
    void *dtv_module = __tls_get_addr(&module_start);
    if ((usize)dtv_module != tp + 4096u) {
        return fail(4);
    }

    /* PT_TLS starts at TLS_START, and the first input .tdata section is offset 0. */
    if (dtv_module != (void *)&armv7_tls_dtv_probe) {
        return fail(5);
    }
    if (armv7_tls_dtv_probe != 0x12345678u) {
        return fail(6);
    }
    if (armv7_tls_bss_probe != 0) {
        return fail(7);
    }

    /* Resolve the initialized symbol through the initial executable DTV. */
    struct relibc_tls_index symbol = {
        .module = 1,
        .offset = (usize)&armv7_tls_dtv_probe - (usize)dtv_module,
    };
    void *resolved = __tls_get_addr(&symbol);
    if (resolved != (void *)&armv7_tls_dtv_probe) {
        return fail(8);
    }

    armv7_tls_dtv_probe = 0x87654321u;
    armv7_tls_bss_probe = 0xCAFEBABEu;
    if (*(volatile u32 *)resolved != 0x87654321u ||
        armv7_tls_bss_probe != 0xCAFEBABEu) {
        return fail(9);
    }

    if (write(1, success_message, sizeof(success_message) - 1) !=
        (long)(sizeof(success_message) - 1)) {
        return fail(10);
    }

    armv7_relibc_tls_result = 0xC0DEF00Du;
    wait_for_parent();
}
