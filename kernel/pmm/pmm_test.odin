#+test
package pmm
import "../../lib/shared"
import "core:testing"

@(test)
test_pmm :: proc(t: ^testing.T) {
	TEST_PAGES_COUNT :: u64(64)
	backingRaw := make([]byte, TEST_PAGES_COUNT * shared.PAGE_SIZE + shared.PAGE_SIZE - 1)
	defer delete(backingRaw)
	basePtr := uintptr(raw_data(backingRaw))
	aligned := (basePtr + uintptr(shared.PAGE_SIZE - 1)) & ~uintptr(shared.PAGE_SIZE - 1)
	when ODIN_TEST {
		directMapBase = u64(aligned)
	}

	refsMem := make([]u32, TEST_PAGES_COUNT)
	defer delete(refsMem)
	p: PMM
	p.refs = refsMem
	p.totalPages = TEST_PAGES_COUNT
	refs_fill(&p, 0, 1, 1)
	refs_fill(&p, 3, 4, REFS_NOT_RAM)

	block := boot_alloc(&p, 4 * shared.PAGE_SIZE)
	testing.expect(t, block == 4 * shared.PAGE_SIZE)
	for page in 4 ..< 8 do testing.expect(t, p.refs[page] == 1)
	testing.expect(t, boot_alloc(&p, TEST_PAGES_COUNT * shared.PAGE_SIZE) == 0)

	testing.expect(t, refs_claim(&p, 8 * shared.PAGE_SIZE, 2 * shared.PAGE_SIZE))
	testing.expect(t, !refs_claim(&p, 9 * shared.PAGE_SIZE, 2 * shared.PAGE_SIZE))
	testing.expect(t, p.refs[10] == 0)
	testing.expect(t, !range_is_ram(&p, 2 * shared.PAGE_SIZE, 2 * shared.PAGE_SIZE))
	testing.expect(t, !range_is_ram(&p, (TEST_PAGES_COUNT - 1) * shared.PAGE_SIZE, 2 * shared.PAGE_SIZE))

	refs_take(&p, 8 * shared.PAGE_SIZE, shared.PAGE_SIZE)
	testing.expect(t, p.refs[8] == 2)
	refs_release(&p, 8 * shared.PAGE_SIZE, 2 * shared.PAGE_SIZE)
	refs_release(&p, 8 * shared.PAGE_SIZE, shared.PAGE_SIZE)
	testing.expect(t, p.refs[8] == 0 && p.refs[9] == 0)
	testing.expect(t, refs_load(&p, TEST_PAGES_COUNT * shared.PAGE_SIZE) == REFS_NOT_RAM)
}
