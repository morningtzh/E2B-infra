//go:build seal_kvm

package main

import (
	"context"
	_ "embed"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

//go:embed testdata/roundtrip-init
var guestInit []byte

func requiredFile(t *testing.T, name string) string {
	t.Helper()
	path := os.Getenv(name)
	require.True(t, filepath.IsAbs(path), "%s must be an absolute path", name)
	require.FileExists(t, path)
	return path
}

func bootFixture(t *testing.T, dir, runtimeInit string, r request, layers []layer) {
	t.Helper()
	ids := make([]string, len(layers))
	var devices []map[string]any
	for i, l := range layers {
		name := fmt.Sprintf("layer%d", i)
		ids[i] = name + ":" + l.UUID
		devices = append(devices, map[string]any{"id": name, "path_on_host": l.Path, "root_device": false, "read_only": true})
	}
	args := "console=ttyS0 loglevel=4 reboot=k panic=1 pci=off selinux=0 init=/sbin/init e2b.root=overlay e2b.layout=1 e2b.layers=" + strings.Join(ids, ",")
	cfg, err := json.Marshal(map[string]any{
		"boot-source":    map[string]string{"kernel_image_path": r.kernel, "initrd_path": runtimeInit, "boot_args": args},
		"machine-config": map[string]int{"vcpu_count": 2, "mem_size_mib": 1024},
		"drives":         []map[string]any{{"drive_id": "rootfs", "path_on_host": r.disk, "is_root_device": true, "is_read_only": false}},
		"pmem":           devices,
	})
	require.NoError(t, err)
	path := filepath.Join(dir, "runtime.json")
	require.NoError(t, os.WriteFile(path, cfg, 0600))
	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()
	cmd := exec.CommandContext(ctx, r.fc, "--no-api", "--config-file", path)
	var console serialLog
	cmd.Stdout, cmd.Stderr = &console, os.Stderr
	err = cmd.Run()
	consoleText := strings.ReplaceAll(console.data.String(), "\r", "")
	require.NoError(t, err, "%s", consoleText)
	require.NotContains(t, consoleText, "E2B_INITRAMFS_ERROR")
	require.Contains(t, consoleText, fmt.Sprintf("\nE2B_LAB_READY layers=%d\n", len(layers)), "%s", consoleText)
}

func TestSealKVMRoundtrip(t *testing.T) {
	r := request{fc: requiredFile(t, "FC"), kernel: requiredFile(t, "KERNEL"), initrd: requiredFile(t, "SEAL_INITRD"), scope: "lab"}
	runtimeInit := requiredFile(t, "RUNTIME_INITRD")
	busybox, err := os.ReadFile(requiredFile(t, "BUSYBOX_BIN"))
	require.NoError(t, err)
	require.NotEqual(t, r.initrd, runtimeInit)
	dir := t.TempDir()
	root := filepath.Join(dir, "fixture")
	for name, content := range map[string][]byte{
		"bin/busybox": busybox, "sbin/init": guestInit,
		"remove": []byte("old"), "tree/original": []byte("original"), "tmp/keep": []byte("keep"),
		"usr/local/tool": []byte("tool"), "etc/fstab": []byte("# kept\n/dev/vda / ext4 defaults 0 1\n"), ".e2b": []byte("private"),
	} {
		file := filepath.Join(root, name)
		require.NoError(t, os.MkdirAll(filepath.Dir(file), 0755))
		require.NoError(t, os.WriteFile(file, content, 0755))
	}
	r.store = filepath.Join(dir, "layers")
	r.source = filepath.Join(dir, "fixture.ext4")
	out, err := exec.CommandContext(t.Context(), "mkfs.ext4", "-q", "-F", "-d", root, r.source, "128M").CombinedOutput()
	require.NoError(t, err, "%s", out)
	parents := []layer{}
	for n := 1; n <= 3; n++ {
		r.build = fmt.Sprintf("step-%d", n)
		r.disk = filepath.Join(dir, r.build+".ext4")
		ctx, cancel := context.WithTimeout(t.Context(), 2*time.Minute)
		chain, err := r.run(ctx)
		cancel()
		require.NoError(t, err)
		require.Len(t, chain, n)
		require.Equal(t, parents, chain[:n-1])
		t.Logf("sealed %d layers, new layer %s", n, chain[n-1].Digest)
		bootFixture(t, dir, runtimeInit, r, chain)
		parents = chain
		r.source = r.disk
		r.parent = filepath.Join(dir, "chain.json")
		data, err := json.Marshal(chain)
		require.NoError(t, err)
		require.NoError(t, os.WriteFile(r.parent, data, 0600))
	}
}
