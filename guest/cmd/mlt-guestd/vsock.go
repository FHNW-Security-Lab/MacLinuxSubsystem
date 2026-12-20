//go:build linux

package main

import (
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"syscall"
	"unsafe"
)

const (
	afVSOCK       = 40
	vmAddrCIDAny  = 0xFFFFFFFF
	vmAddrCIDHost = 2

	portControl   = 5000
	portPTY       = 5001
	portWayland   = 5002
	portDNS       = 5003
	portTCPTunnel = 5004
	portUSBIP     = 5005
	portForward   = 5006

	maxFrameSize = 64 * 1024 * 1024
)

type sockaddrVM struct {
	Family    uint16
	Reserved1 uint16
	Port      uint32
	CID       uint32
	Flags     uint8
	Zero      [3]uint8
}

type vsockListener struct {
	fd int
}

func listenVSOCK(port uint32) (*vsockListener, error) {
	fd, err := syscall.Socket(afVSOCK, syscall.SOCK_STREAM|syscall.SOCK_CLOEXEC, 0)
	if err != nil {
		return nil, fmt.Errorf("socket(AF_VSOCK): %w", err)
	}
	sa := sockaddrVM{
		Family: afVSOCK,
		Port:   port,
		CID:    vmAddrCIDAny,
	}
	_, _, errno := syscall.Syscall(
		syscall.SYS_BIND,
		uintptr(fd),
		uintptr(unsafe.Pointer(&sa)),
		unsafe.Sizeof(sa),
	)
	if errno != 0 {
		syscall.Close(fd)
		return nil, fmt.Errorf("bind(vsock:%d): %w", port, errno)
	}
	if err := syscall.Listen(fd, 64); err != nil {
		syscall.Close(fd)
		return nil, fmt.Errorf("listen(vsock:%d): %w", port, err)
	}
	return &vsockListener{fd: fd}, nil
}

func (l *vsockListener) Accept() (int, error) {
	var sa sockaddrVM
	saLen := uint32(unsafe.Sizeof(sa))
	for {
		nfd, _, errno := syscall.Syscall6(
			syscall.SYS_ACCEPT4,
			uintptr(l.fd),
			uintptr(unsafe.Pointer(&sa)),
			uintptr(unsafe.Pointer(&saLen)),
			syscall.SOCK_CLOEXEC,
			0, 0,
		)
		if errno == syscall.EINTR {
			continue
		}
		if errno != 0 {
			return -1, errno
		}
		return int(nfd), nil
	}
}

func (l *vsockListener) Close() error {
	return syscall.Close(l.fd)
}

func dialVSOCK(cid, port uint32) (int, error) {
	fd, err := syscall.Socket(afVSOCK, syscall.SOCK_STREAM|syscall.SOCK_CLOEXEC, 0)
	if err != nil {
		return -1, fmt.Errorf("socket(AF_VSOCK): %w", err)
	}
	sa := sockaddrVM{
		Family: afVSOCK,
		Port:   port,
		CID:    cid,
	}
	for {
		_, _, errno := syscall.Syscall(
			syscall.SYS_CONNECT,
			uintptr(fd),
			uintptr(unsafe.Pointer(&sa)),
			unsafe.Sizeof(sa),
		)
		if errno == syscall.EINTR {
			continue
		}
		if errno != 0 {
			syscall.Close(fd)
			return -1, fmt.Errorf("connect(vsock %d:%d): %w", cid, port, errno)
		}
		return fd, nil
	}
}

// Reliable raw FD I/O helpers

func fdReadExact(fd int, buf []byte) error {
	off := 0
	for off < len(buf) {
		n, err := syscall.Read(fd, buf[off:])
		if err == syscall.EINTR {
			continue
		}
		if err != nil {
			return err
		}
		if n == 0 {
			return io.EOF
		}
		off += n
	}
	return nil
}

func fdWriteAll(fd int, buf []byte) error {
	off := 0
	for off < len(buf) {
		n, err := syscall.Write(fd, buf[off:])
		if err == syscall.EINTR {
			continue
		}
		if err != nil {
			return err
		}
		if n == 0 {
			return io.ErrShortWrite
		}
		off += n
	}
	return nil
}

func writeTypedFrame(fd int, ftype byte, payload []byte) error {
	var hdr [5]byte
	hdr[0] = ftype
	binary.BigEndian.PutUint32(hdr[1:5], uint32(len(payload)))
	if err := fdWriteAll(fd, hdr[:]); err != nil {
		return err
	}
	if len(payload) > 0 {
		return fdWriteAll(fd, payload)
	}
	return nil
}

func readTypedFrame(fd int) (byte, []byte, error) {
	var hdr [5]byte
	if err := fdReadExact(fd, hdr[:]); err != nil {
		return 0, nil, err
	}
	ftype := hdr[0]
	length := binary.BigEndian.Uint32(hdr[1:5])
	if length > maxFrameSize {
		return 0, nil, fmt.Errorf("frame too large: %d", length)
	}
	payload := make([]byte, length)
	if length > 0 {
		if err := fdReadExact(fd, payload); err != nil {
			return 0, nil, err
		}
	}
	return ftype, payload, nil
}

func writeJSONFrame(fd int, v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	var hdr [4]byte
	binary.BigEndian.PutUint32(hdr[:], uint32(len(data)))
	if err := fdWriteAll(fd, hdr[:]); err != nil {
		return err
	}
	return fdWriteAll(fd, data)
}

func readJSONFrame(fd int, out any) error {
	var hdr [4]byte
	if err := fdReadExact(fd, hdr[:]); err != nil {
		return err
	}
	length := binary.BigEndian.Uint32(hdr[:])
	if length > maxFrameSize {
		return fmt.Errorf("json frame too large: %d", length)
	}
	payload := make([]byte, length)
	if err := fdReadExact(fd, payload); err != nil {
		return err
	}
	return json.Unmarshal(payload, out)
}
