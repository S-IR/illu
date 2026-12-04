package kernel
import "../lib/spinlock"
import "base:intrinsics"
import "pmm"

@(deferred_none = rings_unlock)
rings_lock :: proc "contextless" () {
	spinlock.lock(&kernelState.ringsLock, nil)
}

rings_unlock :: proc "contextless" () {
	spinlock.unlock(&kernelState.ringsLock, nil)
}

object_pin_NO_LOCK :: proc "contextless" (phys: u64) {
	pmm.refs_take(&kernelState.pmm, phys, size_of(u64))
}

object_view_release :: proc(phys: u64, dead: ^^ProtectionDomain) {
	KERNEL_AND_LAST_VIEW :: 2
	killed := false
	for {
		old := pmm.refs_load(&kernelState.pmm, phys)
		assert(old >= 1)
		if old == KERNEL_AND_LAST_VIEW && !killed {
			object_kill(phys, dead)
			killed = true
		}
		if pmm.refs_page_swap(&kernelState.pmm, phys, old, old - 1) do return
	}
}

object_kill :: proc(phys: u64, dead: ^^ProtectionDomain) {
	magic := intrinsics.atomic_load((^u64)(pmm.phys_to_ptr(phys)))
	switch magic {
	case DOMAIN_MAGIC:
		pd := (^ProtectionDomain)(pmm.phys_to_ptr(phys))
		if domain_kill(pd) do dead_push(dead, pd)
	case RING_MAGIC:
		ring_kill((^Ring)(pmm.phys_to_ptr(phys)))
	case:
		assert(magic == 0)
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
		protdomain_free(pd, dead)
	}
}
