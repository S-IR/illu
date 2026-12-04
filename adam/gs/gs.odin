package gs
import "../../lib/spinlock"
nextFakeAddr: u64
nextMadeUpAddr: struct {
	v:    u64,
	lock: spinlock.Spinlock,
} = {
	v = (1 << 52),
}
