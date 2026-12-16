// e2b-seal-lab seals an offline, quiescent rootfs in a disposable Firecracker
// guest. It does not change the input disk, mount guest bytes on the host, or
// register builds with the control plane.
package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/e2b-dev/infra/packages/orchestrator/pkg/layerstore"
)

const (
	alignment = layerstore.LayerAlignment
	maxMapped = 7522 << 20
)

// Limit serial output from the guest. Use a named field so io.Copy cannot
// bypass Write via bytes.Buffer.ReadFrom.
type serialLog struct{ data bytes.Buffer }

func (l *serialLog) Write(buf []byte) (int, error) {
	if len(buf) > 1<<20-l.data.Len() {
		return 0, errors.New("seal console output exceeds 1 MiB")
	}
	return l.data.Write(buf)
}

type layer struct {
	Path   string `json:"path"`
	UUID   string `json:"fs_uuid"`
	Digest string `json:"digest"`
	Length int64  `json:"length"`
	Scope  string `json:"scope"`
}

func vmConfig(kernel, initrd, root, scratch, disk, token, id string, parents []layer) ([]byte, error) {
	if len(parents) >= 8 {
		return nil, errors.New("no free pmem device for output")
	}
	args := "console=ttyS0 loglevel=4 reboot=k panic=1 pci=off selinux=0 e2b.root=seal e2b.layout=1 e2b.seal.token=" + token + " e2b.seal.uuid=" + id
	devices := make([]map[string]any, 0, len(parents))
	var ids []string
	for i, p := range parents {
		name := fmt.Sprintf("layer%d", i)
		ids = append(ids, name+":"+p.UUID)
		devices = append(devices, map[string]any{"id": name, "path_on_host": p.Path, "read_only": true, "root_device": false})
	}
	if len(ids) == 0 {
		args += " e2b.seal=base"
	} else {
		args += " e2b.seal=delta e2b.layers=" + strings.Join(ids, ",")
	}
	drives := []map[string]any{
		{"drive_id": "rootfs", "path_on_host": root, "is_root_device": true, "is_read_only": false},
		{"drive_id": "scratch", "path_on_host": scratch, "is_root_device": false, "is_read_only": false},
	}
	if disk != "" {
		args += " e2b.seal.disk=1"
		drives = append(drives, map[string]any{"drive_id": "fresh", "path_on_host": disk, "is_root_device": false, "is_read_only": false})
	}
	return json.Marshal(map[string]any{
		"boot-source":    map[string]string{"kernel_image_path": kernel, "initrd_path": initrd, "boot_args": args},
		"machine-config": map[string]int{"vcpu_count": 2, "mem_size_mib": 4096},
		"drives":         drives,
		"pmem":           devices,
	})
}

func checksum(f *os.File) (string, error) {
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return "", err
	}
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return fmt.Sprintf("%x", h.Sum(nil)), nil
}

// finish runs only after the VMM exits. Treat every guest-provided field
// as untrusted, even if the serial line reports success.
func finish(path, console, token string, id uuid.UUID) (int64, string, error) {
	prefix := "E2B_SEAL_RESULT token=" + token + " code=OK bytes="
	var length int64
	for line := range strings.SplitSeq(console, "\n") {
		line = strings.TrimSpace(line)
		if !strings.HasPrefix(line, "E2B_SEAL_RESULT") {
			continue
		}
		s, ok := strings.CutPrefix(line, prefix)
		n, err := strconv.ParseInt(s, 10, 64)
		if !ok || length != 0 || err != nil || n <= 0 || n%4096 != 0 {
			return 0, "", fmt.Errorf("invalid or conflicting result: %.160q", line)
		}
		length = n
	}
	if length == 0 {
		return 0, "", errors.New("missing seal result")
	}
	f, err := os.OpenFile(path, os.O_RDWR, 0)
	if err != nil {
		return 0, "", err
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return 0, "", err
	}
	if !st.Mode().IsRegular() || length > st.Size() || length > maxMapped {
		return 0, "", errors.New("invalid scratch length")
	}
	var h [64]byte
	if _, err := f.ReadAt(h[:], 1024); err != nil {
		return 0, "", err
	}
	if binary.LittleEndian.Uint32(h[:]) != 0xe0f5e1e2 || h[12] != 12 || uuid.UUID(h[48:]) != id ||
		int64(binary.LittleEndian.Uint32(h[36:]))*4096 != length {
		return 0, "", errors.New("scratch header disagrees with request or result")
	}
	padded := (length + alignment - 1) / alignment * alignment
	for _, n := range []int64{length, padded} {
		if err := f.Truncate(n); err != nil {
			return 0, "", err
		}
	}
	digest, err := checksum(f)
	return padded, digest, err
}

func checkParent(p layer, scope string, paths layerstore.Paths) error {
	ref := layerstore.LayerRef{Scope: scope, Digest: p.Digest, Length: p.Length, LayerRowID: p.UUID}
	if err := ref.Validate(); err != nil {
		return err
	}
	parsed, err := uuid.Parse(p.UUID)
	if err != nil || parsed.String() != p.UUID || p.Scope != scope || p.Path != paths.LocalPath(ref) {
		return errors.New("invalid parent identity")
	}
	st, err := os.Lstat(p.Path)
	if err != nil {
		return err
	}
	if !st.Mode().IsRegular() || st.Size() != p.Length {
		return errors.New("invalid parent file")
	}
	f, err := os.Open(p.Path)
	if err != nil {
		return err
	}
	defer f.Close()
	var h [64]byte
	if _, err = f.ReadAt(h[:], 1024); err != nil {
		return err
	}
	if binary.LittleEndian.Uint32(h[:]) != 0xe0f5e1e2 || uuid.UUID(h[48:]) != parsed {
		return errors.New("parent header mismatch")
	}
	digest, err := checksum(f)
	if err != nil {
		return err
	}
	if digest != p.Digest {
		return errors.New("parent digest mismatch")
	}
	return nil
}

type request struct{ kernel, initrd, fc, source, store, scope, parent, build, disk string }

func (r request) run(ctx context.Context) ([]layer, error) {
	if r.scope == layerstore.ScopePlatform {
		return nil, errors.New("cannot publish to the platform scope")
	}
	if r.disk != "" {
		if _, err := os.Lstat(r.disk); err == nil {
			return nil, fmt.Errorf("disk %q already exists", r.disk)
		} else if !errors.Is(err, os.ErrNotExist) {
			return nil, err
		}
	}
	dir, err := filepath.Abs(r.store)
	if err != nil {
		return nil, err
	}
	paths := layerstore.Paths{TeamRoot: dir}
	var parents []layer
	if r.parent != "" {
		data, err := os.ReadFile(r.parent)
		if err != nil {
			return nil, err
		}
		if err = json.Unmarshal(data, &parents); err != nil {
			return nil, err
		}
		if len(parents) == 0 || len(parents) >= 8 {
			return nil, errors.New("delta requires 1 to 7 parents")
		}
	}
	mode := "base"
	if len(parents) > 0 {
		mode = "delta"
	}
	id := uuid.NewSHA1(uuid.NameSpaceURL, []byte("e2b-seal/"+r.scope+"/"+r.build+"/"+mode))
	seen := map[string]bool{id.String(): true}
	var mapped int64
	for _, p := range parents {
		if seen[p.UUID] || p.Length > maxMapped-mapped {
			return nil, errors.New("duplicate UUID or excessive mapped bytes")
		}
		seen[p.UUID] = true
		if err := checkParent(p, r.scope, paths); err != nil {
			return nil, err
		}
		mapped += p.Length
	}
	if err := os.MkdirAll(dir, 0755); err != nil {
		return nil, err
	}
	work, err := os.MkdirTemp(dir, ".seal-vm-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(work)
	src := filepath.Join(work, "src")
	scratch := filepath.Join(work, "scratch")
	cfg := filepath.Join(work, "vm.json")
	st, err := os.Stat(r.source)
	if err != nil {
		return nil, err
	}
	if !st.Mode().IsRegular() || st.Size() < 4096 || st.Size() > 1<<50 {
		return nil, errors.New("need a quiescent disk image")
	}
	if err := exec.CommandContext(ctx, "cp", "--reflink=auto", "--sparse=always", "--", r.source, src).Run(); err != nil {
		return nil, fmt.Errorf("copy source: %w", err)
	}
	if err := os.Chmod(src, 0600); err != nil {
		return nil, err
	}
	token := strings.ReplaceAll(uuid.NewString(), "-", "")
	if err = os.WriteFile(scratch, []byte("E2BSEAL1"+token), 0600); err != nil {
		return nil, err
	}
	length := (st.Size() + mapped + (1 << 30) + alignment - 1) / alignment * alignment
	if err = os.Truncate(scratch, length); err != nil {
		return nil, err
	}
	var fresh string
	if r.disk != "" {
		// A private, same-filesystem temporary path allows atomic publication
		// without replacing an earlier disk or exposing an unfinished copy.
		tmp, err := os.CreateTemp(filepath.Dir(r.disk), ".disk-*")
		if err != nil {
			return nil, err
		}
		fresh = tmp.Name()
		defer os.Remove(fresh)
		if err := errors.Join(tmp.Truncate(st.Size()), tmp.Close()); err != nil {
			return nil, err
		}
		if err := exec.CommandContext(ctx, "mkfs.ext4", "-q", "-F", fresh).Run(); err != nil {
			return nil, fmt.Errorf("make fresh disk: %w", err)
		}
		// ext4 reserves the first 1024 bytes for the boot sector.
		f, err := os.OpenFile(fresh, os.O_WRONLY, 0)
		if err != nil {
			return nil, err
		}
		_, err = f.WriteAt([]byte("E2BDISK1"+token), 0)
		if err := errors.Join(err, f.Close()); err != nil {
			return nil, err
		}
	}
	config, err := vmConfig(r.kernel, r.initrd, src, scratch, fresh, token, id.String(), parents)
	if err != nil {
		return nil, err
	}
	if err = os.WriteFile(cfg, config, 0600); err != nil {
		return nil, err
	}
	cmd := exec.CommandContext(ctx, r.fc, "--no-api", "--config-file", cfg)
	var console serialLog
	cmd.Stdout = &console
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		return nil, fmt.Errorf("seal VM: %w", err)
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	size, digest, err := finish(scratch, console.data.String(), token, id)
	if err != nil {
		return nil, err
	}
	if size > maxMapped-mapped {
		return nil, errors.New("mapped capacity exceeded")
	}
	store := layerstore.NewStaticLayerStore(paths)
	ref := layerstore.LayerRef{Scope: r.scope, Digest: digest, Length: size, LayerRowID: id.String()}
	h, path, err := store.Import(ctx, ref, scratch, layerstore.Holder{Kind: layerstore.HolderSealVM, ID: r.build})
	if err != nil {
		return nil, err
	}
	defer store.Release(h)
	if fresh != "" {
		if err := os.Link(fresh, r.disk); err != nil {
			return nil, fmt.Errorf("publish disk: %w", err)
		}
	}
	return append(parents, layer{Path: path, UUID: id.String(), Digest: digest, Length: size, Scope: r.scope}), nil
}

func main() {
	var r request
	flag.StringVar(&r.fc, "fc", "firecracker", "Firecracker binary")
	flag.StringVar(&r.kernel, "kernel", "", "guest vmlinux.bin")
	flag.StringVar(&r.initrd, "initrd", "", "initramfs-seal")
	flag.StringVar(&r.source, "source", "", "frozen ext4 or K3 source disk image")
	flag.StringVar(&r.scope, "scope", "", "team ID")
	flag.StringVar(&r.store, "store", "", "node-local shared-layers root")
	flag.StringVar(&r.parent, "parent", "", "parent JSON emitted by a previous run")
	flag.StringVar(&r.build, "build", "", "unique build ID")
	flag.StringVar(&r.disk, "disk", "", "optional new K3 disk output (must not exist)")
	flag.Parse()
	if r.kernel == "" || r.initrd == "" || r.source == "" || r.scope == "" || r.store == "" || r.build == "" {
		flag.Usage()
		os.Exit(2)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Minute)
	defer cancel()
	chain, err := r.run(ctx)
	if err == nil {
		err = json.NewEncoder(os.Stdout).Encode(chain)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
