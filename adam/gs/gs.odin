package gs
import "../../lib/pe"
import "../../lib/spinlock"

peRegistry: pe.Registry
nextMadeUpAddr: struct {
	v:    u64,
	lock: spinlock.Spinlock,
} = {
	v = (1 << 52),
}
