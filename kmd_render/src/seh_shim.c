/* SEH shims for Windows memory-manager calls that raise on failure.
 *
 * For UserMode mappings, MmMapLockedPagesSpecifyCache RAISES an exception on
 * failure (e.g. address-space exhaustion in the target process) instead of
 * returning NULL. The KMD is a no_std Rust crate with no SEH support, so an
 * unhandled raise unwinds into the kernel and bugchecks — reachable from ANY
 * process via the D3DKMTEscape MAP_BLOB verb. This C shim converts the raise
 * into a NULL return the Rust caller already handles.
 *
 * Deliberately header-free: the WDK include paths are not plumbed into the cc
 * build, and the shim needs exactly one prototype. Types match the x64 WDK ABI:
 * KPROCESSOR_MODE = CCHAR (signed char), MEMORY_CACHING_TYPE = enum (int),
 * ULONG = unsigned long (32-bit on MSVC). __C_specific_handler is provided by
 * ntoskrnl.lib, which the Rust link already pulls in.
 */

typedef void *PVOID;
typedef struct _MDL *PMDL;
typedef unsigned long ULONG;

PMDL
IoAllocateMdl(
    PVOID VirtualAddress,
    ULONG Length,
    unsigned char SecondaryBuffer,
    unsigned char ChargeQuota,
    PVOID Irp);

void IoFreeMdl(PMDL Mdl);

void
MmProbeAndLockPages(
    PMDL MemoryDescriptorList,
    signed char AccessMode,
    int Operation);

void MmUnlockPages(PMDL MemoryDescriptorList);

PVOID
MmMapLockedPagesSpecifyCache(
    PMDL MemoryDescriptorList,
    signed char AccessMode,
    int CacheType,
    PVOID RequestedAddress,
    unsigned long BugCheckOnFailure,
    unsigned long Priority);

#define EXCEPTION_EXECUTE_HANDLER 1

PVOID
helios_mm_map_locked_pages_user_seh(
    PMDL Mdl,
    signed char AccessMode,
    int CacheType,
    unsigned long Priority)
{
    __try {
        return MmMapLockedPagesSpecifyCache(Mdl, AccessMode, CacheType,
                                            (PVOID)0, /*BugCheckOnFailure*/ 0,
                                            Priority);
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        return (PVOID)0;
    }
}

/*
 * Acquire an independent, long-lived lock on an ordinary-RAM byte range and
 * keep one kernel mapping for the lock's lifetime.
 *
 * The input VA is only needed while this function runs.  On success the MDL's
 * PFN array owns the page lock and the returned system VA remains valid until
 * helios_unlock_system_buffer is called.  This is intentionally different
 * from remembering PFNs from somebody else's paging MDL: MmProbeAndLockPages
 * increments the memory manager's real lock/reference state for this MDL.
 *
 * KernelMode=0, IoWriteAccess=1, MmCached=1, NormalPagePriority=16 and
 * MdlMappingNoExecute=0x40000000 are stable WDK ABI values.  MmCached is only a
 * request for pages that do not already have a cache attribute; ordinary RAM
 * already does, so the memory manager preserves the established attribute.
 */
PMDL
helios_lock_system_buffer_seh(
    PVOID VirtualAddress,
    ULONG Length,
    PVOID *MappedSystemAddress)
{
    PMDL mdl;
    PVOID mapping;

    if (!VirtualAddress || !Length || !MappedSystemAddress)
        return (PMDL)0;
    *MappedSystemAddress = (PVOID)0;

    mdl = IoAllocateMdl(VirtualAddress, Length,
                        /*SecondaryBuffer*/ 0, /*ChargeQuota*/ 0, (PVOID)0);
    if (!mdl)
        return (PMDL)0;

    __try {
        MmProbeAndLockPages(mdl, /*KernelMode*/ 0, /*IoWriteAccess*/ 1);
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        IoFreeMdl(mdl);
        return (PMDL)0;
    }

    mapping = MmMapLockedPagesSpecifyCache(
        mdl, /*KernelMode*/ 0, /*MmCached*/ 1, (PVOID)0,
        /*BugCheckOnFailure*/ 0,
        /*NormalPagePriority | MdlMappingNoExecute*/ 0x40000010UL);
    if (!mapping) {
        MmUnlockPages(mdl);
        IoFreeMdl(mdl);
        return (PMDL)0;
    }

    *MappedSystemAddress = mapping;
    return mdl;
}

void
helios_unlock_system_buffer(PMDL Mdl)
{
    if (!Mdl)
        return;
    /* MmUnlockPages also releases a system mapping owned by this MDL. */
    MmUnlockPages(Mdl);
    IoFreeMdl(Mdl);
}

/*
 * Forced teardown of a user mapping (adapter stop, driver update).
 *
 * Dxgkrnl destroys every process's device when the adapter stops, and
 * DestroyDevice must unmap the process's MAP_BLOB views. The process keeps
 * running, though, and its Vulkan driver, UMD and app still hold pointers into
 * those views until they notice the device is gone. Unmapping frees the
 * address range, and Windows hands it to the next allocation: explorer.exe put
 * an icon DLL (mapped read-only as data) there and then crashed when Venus
 * wrote a feedback slot; a writable allocation would have been corrupted
 * silently. So right after the unmap, reserve the same range again as
 * ordinary private memory of that process: stale writes land in zeroed pages
 * the process owns (freed with the process like any VirtualAlloc), and the
 * range cannot be handed to anything else.
 *
 * Commit is tried first so the UMD and app writes keep working; if the commit
 * charge is refused, the range is only reserved (a touch then faults, and the
 * Venus driver's fault handler commits what it needs).
 *
 * MDL layout (x64 WDK ABI): ByteCount is the ULONG at offset 0x28.
 */
typedef long NTSTATUS;
typedef void *HANDLE;
typedef unsigned long long SIZE_T;
typedef unsigned long long ULONG_PTR;

void MmUnmapLockedPages(PVOID BaseAddress, PMDL MemoryDescriptorList);
NTSTATUS ZwAllocateVirtualMemory(HANDLE ProcessHandle, PVOID *BaseAddress,
                                 ULONG_PTR ZeroBits, SIZE_T *RegionSize,
                                 ULONG AllocationType, ULONG Protect);
PVOID IoGetCurrentProcess(void);
PVOID PsGetThreadProcess(PVOID Thread);
unsigned __int64 __readgsqword(unsigned long Offset);
#pragma intrinsic(__readgsqword)

/* Whether this thread runs attached to another process's address space (a
 * system thread tearing down that process's device) rather than in its own. */
int
helios_thread_is_attached(void)
{
    PVOID thread = (PVOID)__readgsqword(0x188); /* KPCR.Prcb.CurrentThread */
    return PsGetThreadProcess(thread) != IoGetCurrentProcess();
}

/* Unmap a user view and free its MDL; with `backfill`, reserve the range
 * again as private memory. Returns 2 when committed, 1 when only reserved,
 * 0 when not backfilled. PASSIVE_LEVEL, in the mapping's process. */
int
helios_unmap_user_view(PVOID UserVa, PMDL Mdl, int Backfill)
{
    ULONG_PTR va = (ULONG_PTR)UserVa;
    ULONG count = *(ULONG *)((char *)Mdl + 0x28);
    ULONG_PTR base = va & ~(ULONG_PTR)0xFFF;
    ULONG_PTR end = (va + count + 0xFFF) & ~(ULONG_PTR)0xFFF;
    int done = 0;

    MmUnmapLockedPages(UserVa, Mdl);
    IoFreeMdl(Mdl);

    if (Backfill && count && va < 0x00007FFFFFFF0000ULL) {
        PVOID p = (PVOID)base;
        SIZE_T len = end - base;
        /* MEM_COMMIT|MEM_RESERVE, PAGE_READWRITE */
        if (ZwAllocateVirtualMemory((HANDLE)-1, &p, 0, &len, 0x3000, 0x04) >= 0 &&
            p == (PVOID)base) {
            done = 2;
        } else {
            p = (PVOID)base;
            len = end - base;
            /* MEM_RESERVE, PAGE_NOACCESS */
            if (ZwAllocateVirtualMemory((HANDLE)-1, &p, 0, &len, 0x2000, 0x01) >= 0 &&
                p == (PVOID)base)
                done = 1;
        }
    }
    return done;
}
