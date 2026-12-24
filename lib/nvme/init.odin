package nvme

import "../alloc"
import "../clock"
import "../lmem"
import "../pci"
import "../shared"
import "../userschedule"
import "core:container/bit_array"

#assert(ADMIN_QUEUE_DEPTH * size_of(Command) <= shared.PAGE_SIZE)

init :: proc(
	infos: ^userschedule.CpuInfoPage,
	pciDevice: ^pci.Device,
) -> (
	device: Device,
	blockCount: u64,
	err: shared.Error,
) {
	bar := pciDevice.bars[0]
	if !bar.isMemory || bar.addr == 0 do return {}, 0, .NvmeBarNotMemory

	command := pci.config_read_u16(pciDevice, pci.CONFIG_COMMAND_OFFSET)
	pci.config_write_u16(
		pciDevice,
		pci.CONFIG_COMMAND_OFFSET,
		command | pci.COMMAND_MEMORY | pci.COMMAND_BUS_MASTER,
	)

	regs := Controller{([^]byte)(uintptr(bar.addr))}
	cap := read_cap(regs)
	if cap.to == 0 do return {}, 0, .NvmeCapTimeoutZero
	controller_disable(infos, regs, cap) or_return

	if cap.mpsmin != 0 do return {}, 0, .NvmePageSizeUnsupported
	if cap.cssNcss == 0 && cap.cssIocss == 0 do return {}, 0, .NvmeCommandSetUnsupported
	stride := doorbell_stride(cap)
	if bar.size < u64(regDoorbells + 4 * stride) do return {}, 0, .NvmeBarTooSmall

	pagesBuf, aErr := make_aligned(
		[]byte,
		3 * shared.PAGE_SIZE,
		shared.PAGE_SIZE,
		context.allocator,
	)
	if aErr != nil do return {}, 0, .OutOfMemory
	pages := u64(uintptr(raw_data(pagesBuf)))
	adminSq := pages
	adminCq := pages + shared.PAGE_SIZE
	ident := pages + 2 * shared.PAGE_SIZE
	defer if err != .None {
		_ = controller_disable(infos, regs, cap)
		delete(pagesBuf)
	}

	device.infos = infos
	device.regs = regs
	device.cap = cap
	device.adminPages = pagesBuf
	device.queueDepth = u32(cap.mqes) + 1
	assert(device.queueDepth >= 2)
	device.admin = {
		sq    = ([^]Command)(uintptr(adminSq)),
		cq    = ([^]Completion)(uintptr(adminCq)),
		depth = ADMIN_QUEUE_DEPTH,
		phase = 1,
	}

	cc := CC {
		css    = 0b000 if cap.cssNcss != 0 else 0b110,
		iosqes = 6,
		iocqes = 4,
	}
	write_aqa(regs, AQA{asqs = u16(ADMIN_QUEUE_DEPTH - 1), acqs = u16(ADMIN_QUEUE_DEPTH - 1)})
	write64(regs, regAsq, adminSq)
	write64(regs, regAcq, adminCq)
	write_cc(regs, cc)
	cc.en = 1
	write_cc(regs, cc)
	enableDeadline := ready_deadline(infos, cap)
	for read_csts(regs).rdy == 0 {
		if read_csts(regs).cfs != 0 do return {}, 0, .NvmeControllerFatal
		if clock.expired(enableDeadline) do return {}, 0, .NvmeEnableTimeout
	}

	_ = admin_execute_command(
		&device,
		{
			header = {opcode = u8(ADMIN_COMMANDS.IDENTIFY)},
			dataAddr = ident,
			args = {identify = {what = u8(IDENTIFY_CNS.CONTROLLER)}},
		},
	) or_return
	idCtrl := (^IdentifyController)(uintptr(ident))
	if idCtrl.sqes & 0xF != 6 || idCtrl.cqes & 0xF != 4 do return {}, 0, .NvmeEntrySizeUnsupported
	if idCtrl.nn == 0 do return {}, 0, .NvmeNoNamespace
	device.serial = idCtrl.sn
	device.model = idCtrl.mn

	if idCtrl.mdts != 0 && idCtrl.mdts < 52 do device.maxTransfer = (u64(1) << idCtrl.mdts) * shared.PAGE_SIZE

	_ = admin_execute_command(
		&device,
		{
			header = {opcode = u8(ADMIN_COMMANDS.IDENTIFY)},
			dataAddr = ident,
			args = {identify = {what = u8(IDENTIFY_CNS.ACTIVE_NS_LIST)}},
		},
	) or_return
	device.nsid = (^ActiveNamespaceList)(uintptr(ident)).nsid[0]
	if device.nsid == 0 do return {}, 0, .NvmeNoNamespace

	_ = admin_execute_command(
		&device,
		{
			header = {opcode = u8(ADMIN_COMMANDS.IDENTIFY)},
			namespaceId = device.nsid,
			dataAddr = ident,
			args = {identify = {what = u8(IDENTIFY_CNS.NAMESPACE)}},
		},
	) or_return
	idNs := (^IdentifyNamespace)(uintptr(ident))
	lbaFmtIdx := idNs.flbas & 0xF
	if lbaFmtIdx > idNs.nlbaf do return {}, 0, .NvmeLbaFormatInvalid
	if idNs.lbaf[lbaFmtIdx].lbads < 9 || idNs.lbaf[lbaFmtIdx].lbads > 12 do return {}, 0, .NvmeBlockSizeUnsupported
	device.lbaSize = u32(1) << idNs.lbaf[lbaFmtIdx].lbads
	nlbLimit := (u64(max(u16)) + 1) * u64(device.lbaSize)
	if device.maxTransfer == 0 || device.maxTransfer > nlbLimit do device.maxTransfer = nlbLimit

	if idNs.nsze == 0 do return {}, 0, .NvmeNamespaceEmpty
	blockCount = idNs.nsze

	granted := admin_execute_command(
		&device,
		{
			header = {opcode = u8(ADMIN_COMMANDS.SET_FEATURES)},
			args = {
				setFeatures = {
					feature = SET_FEATURES_FID_NUM_QUEUES,
					value = (NUM_QUEUES_REQUEST_MAX - 1) | (NUM_QUEUES_REQUEST_MAX - 1) << 16,
				},
			},
		},
	) or_return
	byDevice := min(granted & 0xFFFF, granted >> 16) + 1
	byBar := u32((bar.size - u64(regDoorbells)) / u64(2 * stride)) - 1
	device.queueCount = min(byDevice, byBar, u32(max(u16)))
	if device.queueCount == 0 do return {}, 0, .NvmeNoIoQueues
	if !bit_array.init(&device.usedQids, int(device.queueCount) + 1, 1) do return {}, 0, .OutOfMemory
	return device, blockCount, .None
}

controller_disable :: proc(infos: ^userschedule.CpuInfoPage, regs: Controller, cap: CAP) -> shared.Error {
	cc := read_cc(regs)
	if cc.en != 0 {
		cc.en = 0
		write_cc(regs, cc)
	}
	deadline := ready_deadline(infos, cap)
	for read_csts(regs).rdy != 0 {
		if clock.expired(deadline) do return .NvmeDisableTimeout
	}
	return .NvmeControllerFatal if read_csts(regs).cfs != 0 else .None
}

queue_pair_create :: proc(device: ^Device, msixRow: u16) -> (info: QueueInfo, err: shared.Error) {
	assert(device.queueDepth >= 2 && device.queueDepth <= QUEUE_DEPTH_SPEC_MAX)
	assert(device.queueCount >= 1 && device.queueCount <= u32(max(u16)))
	assert(bit_array.len(&device.usedQids) == int(device.queueCount))
	qidIt := bit_array.make_iterator(&device.usedQids)
	freeQid, found := bit_array.iterate_by_unset(&qidIt)
	if !found do return {}, .NvmeIoQueuesExhausted
	assert(freeQid >= 1 && freeQid <= int(device.queueCount))
	qid := u16(freeQid)

	sqPages, cqPages := queue_pair_pages(device)

	QUEUE_FLAGS :: lmem.PageFlags{.Present, .Write, .NX}
	sq := alloc.pages_claim(device.infos, sqPages, QUEUE_FLAGS, u64(uintptr(raw_data(device.adminPages)))) or_return
	defer if err != .None {
		sqReleaseErr := alloc.pages_release(sq, sqPages)
		assert(sqReleaseErr == .None)
	}
	cq := alloc.pages_claim(device.infos, cqPages, QUEUE_FLAGS, sq) or_return
	defer if err != .None {
		cqReleaseErr := alloc.pages_release(cq, cqPages)
		assert(cqReleaseErr == .None)
	}
	sizeMinus1 := u16(device.queueDepth - 1)

	_ = admin_execute_command(
		device,
		{
			header = {opcode = u8(ADMIN_COMMANDS.CREATE_IO_CQ)},
			dataAddr = cq,
			args = {
				createCq = {
					queueId = qid,
					sizeMinus1 = sizeMinus1,
					flags = {.Contiguous, .InterruptsEnable},
					interruptVector = msixRow,
				},
			},
		},
	) or_return
	_, sqErr := admin_execute_command(
		device,
		{
			header = {opcode = u8(ADMIN_COMMANDS.CREATE_IO_SQ)},
			dataAddr = sq,
			args = {
				createSq = {
					queueId = qid,
					sizeMinus1 = sizeMinus1,
					flags = {.Contiguous},
					completionQueueId = qid,
				},
			},
		},
	)
	if sqErr != .None {
		_, deleteErr := admin_execute_command(
			device,
			{
				header = {opcode = u8(ADMIN_COMMANDS.DELETE_IO_CQ)},
				args = {deleteQueue = {queueId = qid}},
			},
		)
		assert(deleteErr == .None)
		return {}, sqErr
	}

	marked := bit_array.set(&device.usedQids, qid)
	assert(marked)
	return {
			sq = ([^]Command)(uintptr(sq)),
			cq = ([^]Completion)(uintptr(cq)),
			sqDoorbell = doorbell(device.regs, device.cap, qid, false),
			cqDoorbell = doorbell(device.regs, device.cap, qid, true),
			depth = device.queueDepth,
			qid = qid,
			nsid = device.nsid,
			lbaSize = device.lbaSize,
			maxTransfer = device.maxTransfer,
		},
		.None
}
queue_pair_destroy :: proc(device: ^Device, info: QueueInfo) -> shared.Error {
	if !shared.assert(info.qid >= 1 && u32(info.qid) <= device.queueCount) do return .InvalidAPICall
	if !shared.assert(bit_array.get(&device.usedQids, info.qid)) do return .InvalidAPICall
	if !shared.assert(info.sq != nil && info.cq != nil) do return .InvalidAPICall
	_ = admin_execute_command(
		device,
		{
			header = {opcode = u8(ADMIN_COMMANDS.DELETE_IO_SQ)},
			args = {deleteQueue = {queueId = info.qid}},
		},
	) or_return

	_ = admin_execute_command(
		device,
		{
			header = {opcode = u8(ADMIN_COMMANDS.DELETE_IO_CQ)},
			args = {deleteQueue = {queueId = info.qid}},
		},
	) or_return
	unmarked := bit_array.set(&device.usedQids, info.qid, false)
	assert(unmarked)

	sqPages, cqPages := queue_pair_pages(device)
	alloc.pages_release(u64(uintptr(info.sq)), sqPages) or_return
	alloc.pages_release(u64(uintptr(info.cq)), cqPages) or_return
	return .None
}

queue_pair_pages :: proc(device: ^Device) -> (sqPages: u64, cqPages: u64) {
	sqPages = (u64(device.queueDepth) * size_of(Command) + shared.PAGE_SIZE - 1) / shared.PAGE_SIZE
	cqPages =
		(u64(device.queueDepth) * size_of(Completion) + shared.PAGE_SIZE - 1) / shared.PAGE_SIZE
	return sqPages, cqPages
}
