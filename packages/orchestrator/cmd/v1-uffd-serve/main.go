//go:build linux && cgo && pmem_lab

// v1-uffd-serve serves a snapshot to one Firecracker process for the pmem
// restore experiment. Put the socket inside a private directory.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"syscall"

	"github.com/google/uuid"

	"github.com/e2b-dev/infra/packages/orchestrator/pkg/sandbox/block"
	"github.com/e2b-dev/infra/packages/orchestrator/pkg/sandbox/uffd"
	"github.com/e2b-dev/infra/packages/shared/pkg/logger"
)

func main() {
	mem := flag.String("mem", "", "memory file")
	sock := flag.String("sock", "", "UFFD socket path")
	bs := flag.Int64("bs", 4096, "page size in bytes (4096 or 2097152)")
	flag.Parse()
	if *mem == "" || *sock == "" || (*bs != 4096 && *bs != 2097152) {
		flag.Usage()
		os.Exit(2)
	}
	if err := serve(*mem, *sock, *bs); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func serve(mem, sock string, bs int64) (err error) {
	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer cancel()

	dev, err := block.NewLocal(mem, bs, uuid.New())
	if err != nil {
		return fmt.Errorf("open mem: %w", err)
	}
	defer func() { err = errors.Join(err, dev.Close()) }()

	u := uffd.New(dev, sock, logger.NewNopLogger())
	if err := u.Start(ctx); err != nil {
		return fmt.Errorf("start: %w", err)
	}
	fmt.Println("listening", sock)
	select {
	case <-u.Ready():
		// Ready also closes when the handshake fails.
		select {
		case <-u.Exit().Done():
		default:
			fmt.Println("ready")
		}
	case <-ctx.Done():
	}
	select {
	case <-u.Exit().Done():
	case <-ctx.Done():
		err = u.Stop()
	}
	err = errors.Join(err, u.Exit().Wait())
	fmt.Printf("exit err=%v stats=%+v\n", err, u.ServeStats())
	return err
}
