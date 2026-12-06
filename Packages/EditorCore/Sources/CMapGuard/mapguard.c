#include "mapguard.h"

#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define SLOTS 1024

typedef struct {
    _Atomic(uintptr_t) base;   // 0 = free
    _Atomic(size_t) length;
    _Atomic(unsigned long) faults;
    atomic_flag used;
} slot_t;

static slot_t slots[SLOTS];
static struct sigaction previous_bus, previous_segv;
static uintptr_t page_mask;
static atomic_int installed;

static void forward(int sig, siginfo_t *info, void *context) {
    struct sigaction *prev = sig == SIGBUS ? &previous_bus : &previous_segv;
    if ((prev->sa_flags & SA_SIGINFO) && prev->sa_sigaction) {
        prev->sa_sigaction(sig, info, context);
        return;
    }
    if (prev->sa_handler == SIG_IGN) return;
    if (prev->sa_handler != SIG_DFL && prev->sa_handler) {
        prev->sa_handler(sig);
        return;
    }
    // Default action: restore it and return; the faulting instruction runs again and the process crashes as usual.
    struct sigaction dfl;
    memset(&dfl, 0, sizeof dfl);
    dfl.sa_handler = SIG_DFL;
    sigemptyset(&dfl.sa_mask);
    sigaction(sig, &dfl, NULL);
}

// Consecutive faults on one page. A read of a replaced page never faults again, so a page that keeps faulting is a
// write into the read-only mapping (a bug): after a few rounds it goes to the default action instead of looping.
static _Atomic(uintptr_t) last_page;
static atomic_int repeats;

static void handler(int sig, siginfo_t *info, void *context) {
    uintptr_t addr = (uintptr_t)info->si_addr;
    uintptr_t this_page = addr & ~page_mask;
    if (atomic_exchange(&last_page, this_page) == this_page) {
        if (atomic_fetch_add(&repeats, 1) >= 16) { forward(sig, info, context); return; }
    } else {
        atomic_store(&repeats, 0);
    }
    for (int i = 0; i < SLOTS; i++) {
        uintptr_t base = atomic_load_explicit(&slots[i].base, memory_order_acquire);
        if (!base) continue;
        size_t length = atomic_load_explicit(&slots[i].length, memory_order_relaxed);
        if (addr < base || addr >= base + length) continue;
        void *page = (void *)(addr & ~page_mask);
        // mmap is async-signal-safe (a system call). A zero page replaces the vanished file page.
        if (mmap(page, page_mask + 1, PROT_READ, MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0) == MAP_FAILED) break;
        atomic_fetch_add_explicit(&slots[i].faults, 1, memory_order_relaxed);
        return;
    }
    forward(sig, info, context);
}

int ce_mapguard_install(void) {
    int expected = 0;
    if (!atomic_compare_exchange_strong(&installed, &expected, 1)) return 0;
    page_mask = (uintptr_t)getpagesize() - 1;
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = handler;
    sa.sa_flags = SA_SIGINFO | SA_NODEFER;
    sigemptyset(&sa.sa_mask);
    if (sigaction(SIGBUS, &sa, &previous_bus) != 0) return -1;
    if (sigaction(SIGSEGV, &sa, &previous_segv) != 0) return -1;
    return 0;
}

int ce_mapguard_add(const void *base, size_t length) {
    if (!base || !length) return -1;
    for (int i = 0; i < SLOTS; i++) {
        if (atomic_flag_test_and_set(&slots[i].used)) continue;
        atomic_store(&slots[i].faults, 0);
        atomic_store(&slots[i].length, length);
        atomic_store_explicit(&slots[i].base, (uintptr_t)base, memory_order_release);
        return i;
    }
    return -1;
}

void ce_mapguard_remove(int slot) {
    if (slot < 0 || slot >= SLOTS) return;
    atomic_store_explicit(&slots[slot].base, 0, memory_order_release);
    atomic_flag_clear(&slots[slot].used);
}

unsigned long ce_mapguard_faults(int slot) {
    if (slot < 0 || slot >= SLOTS) return 0;
    return atomic_load(&slots[slot].faults);
}
