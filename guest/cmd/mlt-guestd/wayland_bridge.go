//go:build linux

package main

import (
	"encoding/binary"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"path/filepath"
	"sync"
	"syscall"
	"unsafe"
)

const (
	waylandSocketPath = "/run/mlt/wayland-0"

	wlTunnelWire               = 1
	wlTunnelShmPoolCreate      = 2
	wlTunnelShmPoolResize      = 3
	wlTunnelShmPoolDestroy     = 4
	wlTunnelShmDataUpdate      = 5
	wlTunnelClipboardPush      = 6
	wlTunnelClipboardSelection = 7
	wlTunnelKeymap             = 8 // Host -> Guest: keyboardID (4B LE), keymap UTF-8 bytes -> Guest creates memfd & sends wl_keyboard.keymap with SCM_RIGHTS!
	wlTunnelClipboardRequest   = 9 // Host -> Guest: sourceID (4B LE), mimeLen (4B LE), mime -> Guest creates pipe & sends wl_data_source.send with SCM_RIGHTS!
)

type shmPool struct {
	id   uint32
	fd   int
	size int
	data []byte
}

type shmBuffer struct {
	id     uint32
	poolID uint32
	offset int32
	width  int32
	height int32
	stride int32
	format uint32
}

type surfaceDamage struct {
	attachedBuf uint32
	bufferScale int32
	dirty       bool
	minY        int32
	maxY        int32
	full        bool
}

type waylandClientBridge struct {
	unixFD  int
	vsockFD int
	writeMu sync.Mutex

	// Minimal Wayland object type registry for intercepting FD-carrying & SHM messages
	objMu   sync.RWMutex
	objType map[uint32]string
	pools   map[uint32]*shmPool
	buffers map[uint32]*shmBuffer
	surf    map[uint32]*surfaceDamage

	// Pending clipboard receive pipes from Linux client (wl_data_offer.receive)
	clipMu      sync.Mutex
	clipPipes   map[uint32]int
	pendingFDs  []int
	clientAccum []byte
}

func (b *waylandClientBridge) getObjType(id uint32) string {
	b.objMu.RLock()
	defer b.objMu.RUnlock()
	return b.objType[id]
}

func (b *waylandClientBridge) setObjType(id uint32, t string) {
	b.objMu.Lock()
	b.objType[id] = t
	b.objMu.Unlock()
}

func (b *waylandClientBridge) delObjType(id uint32) {
	b.objMu.Lock()
	delete(b.objType, id)
	b.objMu.Unlock()
}

func serveWaylandBridge(defaultUser string) {
	_ = os.MkdirAll(filepath.Dir(waylandSocketPath), 0o777)
	_ = os.Chmod(filepath.Dir(waylandSocketPath), 0o777)
	_ = os.Remove(waylandSocketPath)

	ln, err := net.Listen("unix", waylandSocketPath)
	if err != nil {
		log.Printf("Wayland socket listen error: %v", err)
		return
	}
	defer ln.Close()
	_ = os.Chmod(waylandSocketPath, 0o777)
	log.Printf("Native Wayland bridge listening on %s -> VSOCK port %d", waylandSocketPath, portWayland)

	unixLn := ln.(*net.UnixListener)
	for {
		conn, err := unixLn.AcceptUnix()
		if err != nil {
			log.Printf("Wayland accept error: %v", err)
			continue
		}
		go handleWaylandClient(conn)
	}
}

func handleWaylandClient(conn *net.UnixConn) {
	rawFile, err := conn.File()
	conn.Close()
	if err != nil {
		return
	}
	unixFD := int(rawFile.Fd())
	// Ensure blocking mode for clean recvmsg/sendmsg loops
	_ = syscall.SetNonblock(unixFD, false)

	vsockFD, err := dialVSOCK(vmAddrCIDHost, portWayland)
	if err != nil {
		log.Printf("Wayland dial host VSOCK:%d failed: %v", portWayland, err)
		rawFile.Close()
		return
	}

	b := &waylandClientBridge{
		unixFD:  unixFD,
		vsockFD: vsockFD,
		objType: map[uint32]string{
			1: "wl_display",
		},
		pools:     make(map[uint32]*shmPool),
		buffers:   make(map[uint32]*shmBuffer),
		surf:      make(map[uint32]*surfaceDamage),
		clipPipes: make(map[uint32]int),
	}

	var closeOnce sync.Once
	closeSockets := func() {
		closeOnce.Do(func() {
			_ = syscall.Shutdown(unixFD, syscall.SHUT_RDWR)
			_ = syscall.Shutdown(vsockFD, syscall.SHUT_RDWR)
		})
	}

	defer func() {
		closeSockets()
		rawFile.Close()
		syscall.Close(vsockFD)
		b.cleanup()
	}()

	done := make(chan struct{})
	go func() {
		defer close(done)
		defer closeSockets()
		b.pumpHostToClient()
	}()

	b.pumpClientToHost()
	closeSockets()
	<-done
}

func (b *waylandClientBridge) cleanup() {
	for _, p := range b.pools {
		if p.data != nil {
			_ = syscall.Munmap(p.data)
		}
		if p.fd >= 0 {
			_ = syscall.Close(p.fd)
		}
	}
	for _, fd := range b.pendingFDs {
		_ = syscall.Close(fd)
	}
	b.clipMu.Lock()
	for _, fd := range b.clipPipes {
		_ = syscall.Close(fd)
	}
	b.clipPipes = nil
	b.clipMu.Unlock()
}

func (b *waylandClientBridge) sendToHost(ftype byte, payload []byte) error {
	b.writeMu.Lock()
	defer b.writeMu.Unlock()
	return writeTypedFrame(b.vsockFD, ftype, payload)
}

func (b *waylandClientBridge) pumpClientToHost() {
	buf := make([]byte, 64*1024)
	oob := make([]byte, 4096)

	for {
		n, oobn, _, _, err := syscall.Recvmsg(b.unixFD, buf, oob, 0)
		if err == syscall.EINTR {
			continue
		}
		if err != nil || n == 0 {
			return
		}

		// Extract any passed file descriptors via SCM_RIGHTS
		if oobn > 0 {
			scms, perr := syscall.ParseSocketControlMessage(oob[:oobn])
			if perr == nil {
				for _, scm := range scms {
					if fds, ferr := syscall.ParseUnixRights(&scm); ferr == nil {
						b.pendingFDs = append(b.pendingFDs, fds...)
					}
				}
			}
		}

		b.clientAccum = append(b.clientAccum, buf[:n]...)
		if err := b.processClientMessages(); err != nil {
			return
		}
	}
}

func (b *waylandClientBridge) popFD() (int, bool) {
	if len(b.pendingFDs) == 0 {
		return -1, false
	}
	fd := b.pendingFDs[0]
	b.pendingFDs = b.pendingFDs[1:]
	return fd, true
}

func (b *waylandClientBridge) processClientMessages() error {
	var wireBatch []byte
	flushWire := func() error {
		if len(wireBatch) == 0 {
			return nil
		}
		err := b.sendToHost(wlTunnelWire, wireBatch)
		wireBatch = wireBatch[:0]
		return err
	}

	for len(b.clientAccum) >= 8 {
		objID := binary.LittleEndian.Uint32(b.clientAccum[0:4])
		sizeOpcode := binary.LittleEndian.Uint32(b.clientAccum[4:8])
		msgSize := int(sizeOpcode >> 16)
		opcode := uint16(sizeOpcode & 0xFFFF)

		if msgSize < 8 {
			return fmt.Errorf("invalid wayland msg size %d", msgSize)
		}
		if len(b.clientAccum) < msgSize {
			break
		}

		msg := b.clientAccum[:msgSize]
		body := msg[8:]
		otype := b.getObjType(objID)

		switch otype {
		case "wl_display":
			if opcode == 1 && len(body) >= 4 { // get_registry(new_id)
				regID := binary.LittleEndian.Uint32(body[0:4])
				b.setObjType(regID, "wl_registry")
			}

		case "wl_registry":
			if opcode == 0 && len(body) >= 12 { // bind(name, iface_str, version, new_id)
				strLen := int(binary.LittleEndian.Uint32(body[4:8]))
				padded := (strLen + 3) &^ 3
				if 8+padded+8 <= len(body) {
					iface := string(body[8 : 8+strLen-1])
					newID := binary.LittleEndian.Uint32(body[8+padded+4 : 8+padded+8])
					b.setObjType(newID, iface)
				}
			}

		case "wl_compositor":
			if opcode == 0 && len(body) >= 4 { // create_surface(new_id)
				sid := binary.LittleEndian.Uint32(body[0:4])
				b.setObjType(sid, "wl_surface")
				b.surf[sid] = &surfaceDamage{bufferScale: 1}
			}

		case "wl_shm":
			if opcode == 0 && len(body) >= 8 { // create_pool(new_id, fd, size)
				poolID := binary.LittleEndian.Uint32(body[0:4])
				size := int(int32(binary.LittleEndian.Uint32(body[4:8])))
				b.setObjType(poolID, "wl_shm_pool")
				fd, ok := b.popFD()
				if ok && size > 0 {
					data, err := syscall.Mmap(fd, 0, size, syscall.PROT_READ, syscall.MAP_SHARED)
					if err != nil {
						log.Printf("wl_shm mmap(pool=%d, size=%d) failed: %v", poolID, size, err)
						syscall.Close(fd)
					} else {
						b.pools[poolID] = &shmPool{id: poolID, fd: fd, size: size, data: data}
						if err := flushWire(); err != nil {
							return err
						}
						var pl [8]byte
						binary.LittleEndian.PutUint32(pl[0:4], poolID)
						binary.LittleEndian.PutUint32(pl[4:8], uint32(size))
						if err := b.sendToHost(wlTunnelShmPoolCreate, pl[:]); err != nil {
							return err
						}
					}
				}
			}

		case "wl_shm_pool":
			switch opcode {
			case 0: // create_buffer(id, offset, width, height, stride, format)
				if len(body) >= 24 {
					bufID := binary.LittleEndian.Uint32(body[0:4])
					b.setObjType(bufID, "wl_buffer")
					b.buffers[bufID] = &shmBuffer{
						id:     bufID,
						poolID: objID,
						offset: int32(binary.LittleEndian.Uint32(body[4:8])),
						width:  int32(binary.LittleEndian.Uint32(body[8:12])),
						height: int32(binary.LittleEndian.Uint32(body[12:16])),
						stride: int32(binary.LittleEndian.Uint32(body[16:20])),
						format: binary.LittleEndian.Uint32(body[20:24]),
					}
				}
			case 1: // destroy()
				if p, ok := b.pools[objID]; ok {
					if p.data != nil {
						_ = syscall.Munmap(p.data)
					}
					if p.fd >= 0 {
						_ = syscall.Close(p.fd)
					}
					delete(b.pools, objID)
					b.delObjType(objID)
					if err := flushWire(); err != nil {
						return err
					}
					var pl [4]byte
					binary.LittleEndian.PutUint32(pl[0:4], objID)
					if err := b.sendToHost(wlTunnelShmPoolDestroy, pl[:]); err != nil {
						return err
					}
				}
			case 2: // resize(new_size)
				if len(body) >= 4 {
					newSize := int(int32(binary.LittleEndian.Uint32(body[0:4])))
					if p, ok := b.pools[objID]; ok && newSize > p.size {
						if p.data != nil {
							_ = syscall.Munmap(p.data)
						}
						data, err := syscall.Mmap(p.fd, 0, newSize, syscall.PROT_READ, syscall.MAP_SHARED)
						if err == nil {
							p.data = data
							p.size = newSize
							if err := flushWire(); err != nil {
								return err
							}
							var pl [8]byte
							binary.LittleEndian.PutUint32(pl[0:4], objID)
							binary.LittleEndian.PutUint32(pl[4:8], uint32(newSize))
							if err := b.sendToHost(wlTunnelShmPoolResize, pl[:]); err != nil {
								return err
							}
						}
					}
				}
			}

		case "wl_buffer":
			if opcode == 0 { // destroy
				delete(b.buffers, objID)
				b.delObjType(objID)
			}

		case "wl_surface":
			sd := b.surf[objID]
			if sd == nil {
				sd = &surfaceDamage{bufferScale: 1}
				b.surf[objID] = sd
			}
			switch opcode {
			case 0: // destroy
				delete(b.surf, objID)
				b.delObjType(objID)
			case 1: // attach(buf_id, x, y)
				if len(body) >= 4 {
					sd.attachedBuf = binary.LittleEndian.Uint32(body[0:4])
					sd.full = true
					sd.dirty = true
				}
			case 2: // damage(x, y, w, h) — in logical surface coords -> scale by bufferScale!
				if len(body) >= 16 {
					scale := sd.bufferScale
					if scale < 1 {
						scale = 1
					}
					y := int32(binary.LittleEndian.Uint32(body[4:8])) * scale
					h := int32(binary.LittleEndian.Uint32(body[12:16])) * scale
					if !sd.dirty {
						sd.minY = y
						sd.maxY = y + h
						sd.dirty = true
					} else {
						if y < sd.minY {
							sd.minY = y
						}
						if y+h > sd.maxY {
							sd.maxY = y + h
						}
					}
				}
			case 8: // set_buffer_scale(scale)
				if len(body) >= 4 {
					sc := int32(binary.LittleEndian.Uint32(body[0:4]))
					if sc >= 1 {
						sd.bufferScale = sc
					}
				}
			case 9: // damage_buffer(x, y, w, h) — already in physical buffer pixels!
				if len(body) >= 16 {
					y := int32(binary.LittleEndian.Uint32(body[4:8]))
					h := int32(binary.LittleEndian.Uint32(body[12:16]))
					if !sd.dirty {
						sd.minY = y
						sd.maxY = y + h
						sd.dirty = true
					} else {
						if y < sd.minY {
							sd.minY = y
						}
						if y+h > sd.maxY {
							sd.maxY = y + h
						}
					}
				}
			case 6: // commit() -> flush dirty pixels right before commit arrives on host!
				if sd.attachedBuf != 0 {
					if sb, ok := b.buffers[sd.attachedBuf]; ok {
						if p, pok := b.pools[sb.poolID]; pok && p.data != nil {
							if err := flushWire(); err != nil {
								return err
							}
							if err := b.sendBufferPixels(p, sb, sd); err != nil {
								return err
							}
						}
					}
				}
				sd.dirty = false
				sd.full = false
			}

		case "wl_data_device_manager":
			if opcode == 0 && len(body) >= 4 { // create_data_source
				b.setObjType(binary.LittleEndian.Uint32(body[0:4]), "wl_data_source")
			} else if opcode == 1 && len(body) >= 4 { // get_data_device
				b.setObjType(binary.LittleEndian.Uint32(body[0:4]), "wl_data_device")
			}

		case "wl_data_offer":
			if opcode == 1 { // receive(mime_type, fd)
				if fd, ok := b.popFD(); ok {
					b.clipMu.Lock()
					if old, exists := b.clipPipes[objID]; exists {
						_ = syscall.Close(old)
					}
					b.clipPipes[objID] = fd
					b.clipMu.Unlock()
				}
			} else if opcode == 2 { // destroy
				b.clipMu.Lock()
				if old, exists := b.clipPipes[objID]; exists {
					_ = syscall.Close(old)
					delete(b.clipPipes, objID)
				}
				b.clipMu.Unlock()
				b.delObjType(objID)
			}
		}

		wireBatch = append(wireBatch, msg...)
		b.clientAccum = b.clientAccum[msgSize:]
	}

	return flushWire()
}

func (b *waylandClientBridge) sendBufferPixels(p *shmPool, sb *shmBuffer, sd *surfaceDamage) error {
	startRow := int32(0)
	endRow := sb.height
	if !sd.full && sd.dirty && sd.maxY > sd.minY && sd.minY >= 0 && sd.maxY <= sb.height {
		startRow = sd.minY
		endRow = sd.maxY
	}
	if startRow < 0 {
		startRow = 0
	}
	if endRow > sb.height {
		endRow = sb.height
	}
	if endRow <= startRow || sb.stride <= 0 {
		return nil
	}

	byteStart := int(sb.offset) + int(startRow)*int(sb.stride)
	byteLen := int(endRow-startRow) * int(sb.stride)
	if byteStart < 0 || byteStart+byteLen > len(p.data) {
		return nil
	}

	payload := make([]byte, 8+byteLen)
	binary.LittleEndian.PutUint32(payload[0:4], p.id)
	binary.LittleEndian.PutUint32(payload[4:8], uint32(byteStart))
	copy(payload[8:], p.data[byteStart:byteStart+byteLen])
	return b.sendToHost(wlTunnelShmDataUpdate, payload)
}

func (b *waylandClientBridge) pumpHostToClient() {
	for {
		ftype, payload, err := readTypedFrame(b.vsockFD)
		if err != nil {
			return
		}
		switch ftype {
		case wlTunnelWire:
			// Also track server-created wl_data_offer objects (object ID >= 0xFF000000)
			b.inspectHostWire(payload)
			if err := fdWriteAll(b.unixFD, payload); err != nil {
				return
			}

		case wlTunnelKeymap:
			// Host sends: keyboardID (4B LE) + UTF-8 XKB keymap (NUL-terminated)
			if len(payload) < 5 {
				continue
			}
			kbdID := binary.LittleEndian.Uint32(payload[0:4])
			keymapBytes := payload[4:]
			if err := b.sendKeymapWithFD(kbdID, keymapBytes); err != nil {
				log.Printf("sendKeymapWithFD failed: %v", err)
			}

		case wlTunnelClipboardPush:
			// Host sends: offerID (4B LE) + clipboard bytes -> write to client pipe FD
			if len(payload) < 4 {
				continue
			}
			offerID := binary.LittleEndian.Uint32(payload[0:4])
			clipBytes := payload[4:]
			b.clipMu.Lock()
			pipeFD, ok := b.clipPipes[offerID]
			if ok {
				delete(b.clipPipes, offerID)
			}
			b.clipMu.Unlock()
			if ok {
				go func(fd int, data []byte) {
					defer syscall.Close(fd)
					_ = fdWriteAll(fd, data)
				}(pipeFD, clipBytes)
			}

		case wlTunnelClipboardRequest:
			// Host asks Linux client's wl_data_source to send clipboard bytes for a mime type
			if len(payload) < 8 {
				continue
			}
			sourceID := binary.LittleEndian.Uint32(payload[0:4])
			mimeLen := int(binary.LittleEndian.Uint32(payload[4:8]))
			if 8+mimeLen > len(payload) {
				continue
			}
			mime := string(payload[8 : 8+mimeLen])
			b.requestClientClipboard(sourceID, mime)
		}
	}
}

func (b *waylandClientBridge) inspectHostWire(data []byte) {
	off := 0
	for off+8 <= len(data) {
		objID := binary.LittleEndian.Uint32(data[off : off+4])
		sizeOp := binary.LittleEndian.Uint32(data[off+4 : off+8])
		msgSize := int(sizeOp >> 16)
		opcode := uint16(sizeOp & 0xFFFF)
		if msgSize < 8 || off+msgSize > len(data) {
			break
		}
		if b.getObjType(objID) == "wl_data_device" && opcode == 0 && msgSize >= 12 {
			offerID := binary.LittleEndian.Uint32(data[off+8 : off+12])
			b.setObjType(offerID, "wl_data_offer")
		}
		off += msgSize
	}
}

func createMemFD(name string, content []byte) (int, error) {
	// SYS_MEMFD_CREATE on linux/arm64 = 279
	const sysMemfdCreate = 279
	cname, err := syscall.BytePtrFromString(name)
	if err != nil {
		return -1, err
	}
	fd, _, errno := syscall.Syscall(sysMemfdCreate, uintptr(unsafe.Pointer(cname)), 1 /* MFD_CLOEXEC */, 0)
	if errno != 0 {
		// Fallback to unlinked temp file in /tmp
		f, ferr := os.CreateTemp("/tmp", "mlt-keymap-*")
		if ferr != nil {
			return -1, ferr
		}
		_ = os.Remove(f.Name())
		_, _ = f.Write(content)
		_, _ = f.Seek(0, io.SeekStart)
		dupFD, derr := syscall.Dup(int(f.Fd()))
		f.Close()
		return dupFD, derr
	}
	if err := fdWriteAll(int(fd), content); err != nil {
		syscall.Close(int(fd))
		return -1, err
	}
	_, _ = syscall.Seek(int(fd), 0, io.SeekStart)
	return int(fd), nil
}

func (b *waylandClientBridge) sendKeymapWithFD(kbdID uint32, keymapBytes []byte) error {
	fd, err := createMemFD("mlt-xkb-keymap", keymapBytes)
	if err != nil {
		return err
	}
	defer syscall.Close(fd)

	// wl_keyboard.keymap(format: uint = 1 [XKB_V1], fd: passed via SCM_RIGHTS, size: uint)
	// Wire size = 16 bytes (header 8B + format 4B + size 4B; fd is out-of-band!)
	var msg [16]byte
	binary.LittleEndian.PutUint32(msg[0:4], kbdID)
	binary.LittleEndian.PutUint32(msg[4:8], (16<<16)|0) // opcode 0 = keymap
	binary.LittleEndian.PutUint32(msg[8:12], 1)        // WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1
	binary.LittleEndian.PutUint32(msg[12:16], uint32(len(keymapBytes)))

	rights := syscall.UnixRights(fd)
	return syscall.Sendmsg(b.unixFD, msg[:], rights, nil, 0)
}

func (b *waylandClientBridge) requestClientClipboard(sourceID uint32, mime string) {
	var pipeFDs [2]int
	if err := syscall.Pipe2(pipeFDs[:], syscall.O_CLOEXEC); err != nil {
		return
	}
	rfd, wfd := pipeFDs[0], pipeFDs[1]

	// Build wl_data_source.send(mime_type: string, fd: passed via SCM_RIGHTS) -> opcode 1
	mimeBytes := append([]byte(mime), 0)
	padded := (len(mimeBytes) + 3) &^ 3
	msgSize := 8 + 4 + padded
	msg := make([]byte, msgSize)
	binary.LittleEndian.PutUint32(msg[0:4], sourceID)
	binary.LittleEndian.PutUint32(msg[4:8], (uint32(msgSize)<<16)|1)
	binary.LittleEndian.PutUint32(msg[8:12], uint32(len(mimeBytes)))
	copy(msg[12:], mimeBytes)

	rights := syscall.UnixRights(wfd)
	err := syscall.Sendmsg(b.unixFD, msg, rights, nil, 0)
	syscall.Close(wfd)
	if err != nil {
		syscall.Close(rfd)
		return
	}

	go func() {
		defer syscall.Close(rfd)
		var out []byte
		buf := make([]byte, 16*1024)
		for len(out) < 4*1024*1024 {
			n, rerr := syscall.Read(rfd, buf)
			if n > 0 {
				out = append(out, buf[:n]...)
			}
			if rerr != nil || n == 0 {
				break
			}
		}
		if len(out) > 0 {
			_ = b.sendToHost(wlTunnelClipboardSelection, out)
		}
	}()
}
