package proto

import (
	"errors"
	"fmt"
	"io"
	"os"
	"syscall"
	"unsafe"
)

const atSymlinkNoFollow = 0x100

func dupCloexec(fd int) (int, error) {
	newFD, _, errno := syscall.Syscall(syscall.SYS_FCNTL, uintptr(fd), syscall.F_DUPFD_CLOEXEC, 0)
	if errno != 0 {
		return -1, errno
	}
	return int(newFD), nil
}

func LstatAt(dirFD int, leaf string) (syscall.Stat_t, error) {
	var st syscall.Stat_t
	cLeaf, err := syscall.BytePtrFromString(leaf)
	if err != nil {
		return st, err
	}
	_, _, errno := syscall.Syscall6(
		syscall.SYS_NEWFSTATAT,
		uintptr(dirFD),
		uintptr(unsafe.Pointer(cLeaf)),
		uintptr(unsafe.Pointer(&st)),
		atSymlinkNoFollow,
		0,
		0,
	)
	if errno != 0 {
		return st, errno
	}
	return st, nil
}

func ReadLinkAt(dirFD int, leaf string) ([]byte, error) {
	cLeaf, err := syscall.BytePtrFromString(leaf)
	if err != nil {
		return nil, err
	}
	buf := make([]byte, MaxPathLen+2)
	n, _, errno := syscall.Syscall6(
		syscall.SYS_READLINKAT,
		uintptr(dirFD),
		uintptr(unsafe.Pointer(cLeaf)),
		uintptr(unsafe.Pointer(&buf[0])),
		uintptr(len(buf)),
		0,
		0,
	)
	if errno != 0 {
		return nil, errno
	}
	return buf[:n], nil
}

func SymlinkAt(target string, dirFD int, leaf string) error {
	cTarget, err := syscall.BytePtrFromString(target)
	if err != nil {
		return err
	}
	cLeaf, err := syscall.BytePtrFromString(leaf)
	if err != nil {
		return err
	}
	_, _, errno := syscall.Syscall(
		syscall.SYS_SYMLINKAT,
		uintptr(unsafe.Pointer(cTarget)),
		uintptr(dirFD),
		uintptr(unsafe.Pointer(cLeaf)),
	)
	if errno != 0 {
		return errno
	}
	return nil
}

func UnlinkAt(dirFD int, leaf string) error {
	return syscall.Unlinkat(dirFD, leaf)
}

func RenameAt(oldDirFD int, oldName string, newDirFD int, newName string) error {
	return syscall.Renameat(oldDirFD, oldName, newDirFD, newName)
}

// ParentAt opens the parent directory of name relative to rootFD without ever
// following a symlink, optionally creating missing intermediate directories.
func ParentAt(rootFD int, name string, create bool) (int, string, error) {
	segs, err := Parts(name)
	if err != nil {
		return -1, "", err
	}
	dirs := segs[:len(segs)-1]
	leaf := segs[len(segs)-1]
	fd, err := dupCloexec(rootFD)
	if err != nil {
		return -1, "", err
	}
	for _, comp := range dirs {
		if create {
			if err := syscall.Mkdirat(fd, comp, 0o755); err != nil && !errors.Is(err, syscall.EEXIST) {
				_ = syscall.Close(fd)
				return -1, "", err
			}
		}
		child, err := syscall.Openat(fd, comp, syscall.O_RDONLY|syscall.O_DIRECTORY|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0)
		_ = syscall.Close(fd)
		if err != nil {
			return -1, "", err
		}
		fd = child
	}
	return fd, leaf, nil
}

func ReadRegular(dirFD int, leaf string) (byte, []byte, error) {
	st, err := LstatAt(dirFD, leaf)
	if err != nil {
		return 0, nil, err
	}
	if (st.Mode & syscall.S_IFMT) != syscall.S_IFREG {
		return 0, nil, fmt.Errorf("not an ordinary file: %s", leaf)
	}
	fd, err := syscall.Openat(dirFD, leaf, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK|syscall.O_CLOEXEC, 0)
	if err != nil {
		return 0, nil, err
	}
	f := os.NewFile(uintptr(fd), leaf)
	defer f.Close()

	var fst syscall.Stat_t
	if err := syscall.Fstat(fd, &fst); err != nil {
		return 0, nil, err
	}
	if (fst.Mode&syscall.S_IFMT) != syscall.S_IFREG || (fst.Mode&0o7000) != 0 {
		return 0, nil, fmt.Errorf("not an ordinary file: %s", leaf)
	}
	if fst.Size > FileLimit {
		return 0, nil, fmt.Errorf("file too large: %s", leaf)
	}
	data, err := io.ReadAll(io.LimitReader(f, FileLimit+1))
	if err != nil {
		return 0, nil, err
	}
	if len(data) > FileLimit {
		return 0, nil, fmt.Errorf("file too large: %s", leaf)
	}
	if (fst.Mode & 0o111) != 0 {
		return KindExecutable, data, nil
	}
	return KindRegular, data, nil
}

func WriteFileAt(dirFD int, leaf string, data []byte, flags int, perm uint32) error {
	fd, err := syscall.Openat(dirFD, leaf, flags|syscall.O_CLOEXEC, perm)
	if err != nil {
		return err
	}
	f := os.NewFile(uintptr(fd), leaf)
	_, writeErr := f.Write(data)
	closeErr := f.Close()
	if writeErr != nil {
		return writeErr
	}
	return closeErr
}
