package kernel
import "../lib/shared"
import "../lib/spinlock"
import "base:intrinsics"
import "pmm"
import "print"

ObjectKind :: enum u64 {
	None,
	Contract,
	Ring,
	Domain,
}

KernelObject :: struct {
	kind:    ObjectKind,
	entries: u64,
}

OBJECT_ALIVE_ENTRY :: u64(1)

@(deferred_none = rings_unlock)
rings_lock :: proc "contextless" () {
	spinlock.lock(&kernelState.ringsLock, nil)
}

rings_unlock :: proc "contextless" () {
	spinlock.unlock(&kernelState.ringsLock, nil)
}

object_at :: proc "contextless" (phys: u64) -> ^KernelObject {
	print.kassert(phys != 0 && phys % pmm.OBJECT_PTR_ALIGN == 0)
	return (^KernelObject)(pmm.phys_to_ptr(phys))
}

object_find_NO_LOCK :: proc "contextless" (
	domain: ^ProtectionDomain,
	addr: u64,
	kind: ObjectKind,
) -> (
	phys: u64,
	ok: bool,
) {
	print.kassert(kind != .None)
	if _, inRange := user_range_end(addr, 1); !inRange do return 0, false
	leaf, found := pmm.leaf_find(domain.pml4, addr)
	if !found do return 0, false
	phys = pmm.entry_object(leaf.slot^)
	if phys == 0 || object_at(phys).kind != kind do return 0, false
	print.kassert(leaf.level == 0)
	return phys, true
}

object_entries_NO_LOCK :: proc "contextless" (domain: ^ProtectionDomain, addr, pages, phys: u64) -> (count: u64) {
	print.kassert(addr % shared.PAGE_SIZE == 0)
	for page in 0 ..< pages {
		leaf, found := pmm.leaf_find(domain.pml4, addr + page * shared.PAGE_SIZE)
		if found && pmm.entry_object(leaf.slot^) == phys do count += 1
	}
	return count
}

object_ref :: proc "contextless" (phys, count: u64) {
	old := intrinsics.atomic_add(&object_at(phys).entries, count)
	print.kassert(old > 0, "object_ref: object already freed")
}

object_unref :: proc(phys, count: u64, dead: ^^ProtectionDomain) {
	assert(count > 0)
	object := object_at(phys)
	old := intrinsics.atomic_sub(&object.entries, count)
	assert(old >= count)
	switch old - count {
	case 0:
		object_free(object)
	case 1:
		object_kill(object, dead)
	}
}

@(private = "file")
object_kill :: proc(object: ^KernelObject, dead: ^^ProtectionDomain) {
	switch object.kind {
	case .Contract:
	case .Ring:
		ring_kill((^Ring)(object))
	case .Domain:
		pd := (^ProtectionDomain)(object)
		if domain_kill(pd) do dead_push(dead, pd)
	case .None:
		unreachable()
	}
}

@(private = "file")
object_free :: proc(object: ^KernelObject) {
	switch object.kind {
	case .Contract:
		kernel_release((^ContractRules)(object).mem)
	case .Ring:
		ring := (^Ring)(object)
		assert(!ring_live_NO_LOCK(ring))
		kernel_release(ring.mem)
	case .Domain:
		pd := (^ProtectionDomain)(object)
		assert(!domain_live_NO_LOCK(pd))
		kernel_release(pd.mem)
	case .None:
		unreachable()
	}
}

domain_kill :: proc(pd: ^ProtectionDomain) -> (killed: bool) {
	domain_write_lock(pd)
	if intrinsics.atomic_load(&pd.magic) != DOMAIN_MAGIC do return false
	intrinsics.atomic_store(&pd.magic, 0)
	return true
}

dead_push :: proc(dead: ^^ProtectionDomain, pd: ^ProtectionDomain) {
	assert(intrinsics.atomic_load(&pd.magic) == 0)
	assert(pd.nextDead == nil && pd != dead^)
	pd.nextDead = dead^
	dead^ = pd
}

dead_domains_free :: proc(dead: ^^ProtectionDomain) {
	for dead^ != nil {
		pd := dead^
		dead^ = pd.nextDead
		pd.nextDead = nil
		protdomain_teardown(pd, dead)
	}
}
