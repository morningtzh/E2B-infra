package main

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"os"

	"github.com/google/uuid"
	"golang.org/x/sys/unix"
)

func inspect(path, id string) (int64, error) {
	f, err := os.Open(path)
	if err != nil {
		return 0, err
	}
	defer f.Close()
	var header [64]byte
	if _, err = f.ReadAt(header[:], 1024); err != nil {
		return 0, err
	}
	length, err := f.Seek(0, io.SeekEnd)
	if err != nil {
		return 0, err
	}
	size := int64(binary.LittleEndian.Uint32(header[36:])) * 4096
	if binary.LittleEndian.Uint32(header[:]) != 0xe0f5e1e2 || header[12] != 12 ||
		uuid.UUID(header[48:]).String() != id || size == 0 || size > length {
		return 0, errors.New("invalid EROFS header, UUID or length")
	}
	return size, nil
}

func flush(path string) error {
	f, err := os.OpenFile(path, os.O_RDWR, 0)
	if err != nil {
		return err
	}
	defer f.Close()
	if err := f.Sync(); err != nil {
		return err
	}
	// Equivalent to blockdev --flushbufs. This must finish before signalling OK.
	return unix.IoctlSetInt(int(f.Fd()), unix.BLKFLSBUF, 0)
}

func execute(args []string) error {
	if len(args) == 2 {
		switch args[0] {
		case "clean":
			return clean(args[1])
		case "normalize":
			n, err := normalize(args[1])
			if err == nil {
				fmt.Printf("changed=%d\n", n)
			}
			return err
		case "unxattr":
			return unxattr(args[1])
		case "flush":
			return flush(args[1])
		}
	}
	if len(args) == 3 {
		switch args[0] {
		case "seed-upper":
			return seedUpper(args[1], args[2])
		case "inspect":
			size, err := inspect(args[1], args[2])
			if err == nil {
				fmt.Println(size)
			}
			return err
		}
	}
	if len(args) == 6 && args[0] == "diff" {
		return diff(args[1], args[2], args[3], args[4], args[5])
	}
	return errors.New("usage: e2b-seal {normalize|clean} ROOT | diff MERGED LOWER UPPER STAGE LIST | unxattr LIST | seed-upper LAYER UPPER | inspect DEVICE UUID | flush DEVICE")
}

func main() {
	if err := execute(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		if errors.Is(err, unix.ENOSPC) {
			os.Exit(28)
		}
		os.Exit(1)
	}
}
