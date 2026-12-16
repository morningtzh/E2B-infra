package main

import (
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"os"
	"testing"

	"github.com/google/uuid"
	"github.com/stretchr/testify/require"
)

func TestResult(t *testing.T) {
	t.Parallel()
	id := uuid.New()
	image := make([]byte, 8192)
	b := image[1024:]
	binary.LittleEndian.PutUint32(b, 0xe0f5e1e2)
	b[12] = 12
	binary.LittleEndian.PutUint32(b[36:], 1)
	copy(b[48:], id[:])
	image[5000] = 1
	file := t.TempDir() + "/scratch"
	require.NoError(t, os.WriteFile(file, image, 0600))
	const ok = "E2B_SEAL_RESULT token=abc code=OK bytes=4096"
	for _, line := range []string{"", ok + ok, ok + "\n" + ok, "E2B_SEAL_RESULT token=other code=OK bytes=4096", "E2B_SEAL_RESULT token=abc code=DIFF_FAILED", ok + "0", "E2B_SEAL_RESULT token=abc code=OK bytes=1", "E2B_SEAL_RESULT token=abc code=OK bytes=0", "E2B_SEAL_RESULT token=abc code=OK bytes=8192"} {
		_, _, err := finish(file, line, "abc", id)
		require.Error(t, err, line)
	}
	_, _, err := finish(file, ok, "abc", uuid.New())
	require.Error(t, err)
	buf, err := os.ReadFile(file)
	require.NoError(t, err)
	require.Equal(t, image, buf)
	size, digest, err := finish(file, "boot\r\n"+ok+"\r\n", "abc", id)
	require.NoError(t, err)
	require.Equal(t, int64(2<<20), size)
	padded := make([]byte, size)
	copy(padded, image[:4096])
	require.Equal(t, fmt.Sprintf("%x", sha256.Sum256(padded)), digest)
}

func TestSetup(t *testing.T) {
	t.Parallel()
	conf, err := vmConfig("kernel", "initrd", "root", "scratch", "", "token", "id", nil)
	require.NoError(t, err)
	require.Contains(t, string(conf), "e2b.seal=base")
	require.NotContains(t, string(conf), "e2b.layers=")
	layers := []layer{{Path: "parent1", UUID: "u1"}, {Path: "parent2", UUID: "u2"}}
	conf, err = vmConfig("kernel", "initrd", "root", "scratch", "next.ext4", "token", "id", layers)
	require.NoError(t, err)
	require.Contains(t, string(conf), "e2b.seal=delta")
	require.Contains(t, string(conf), "e2b.seal.disk=1")
	require.Contains(t, string(conf), "next.ext4")
	require.Contains(t, string(conf), "e2b.layers=layer0:u1,layer1:u2")
	_, err = vmConfig("kernel", "initrd", "root", "scratch", "", "token", "id", make([]layer, 8))
	require.Error(t, err)
}

// An offline process writes the last bytes *after* the status line. Any
// import before process exit picks up a partial artifact. No VM or mount.
func TestPublishAfterExit(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	fc := dir + "/writer"
	program := `#!/usr/bin/env python3
import json,sys,uuid,struct
conf=json.load(open(sys.argv[-1]))
args=dict(pair.split("=",1) for pair in conf["boot-source"]["boot_args"].split() if "=" in pair)
token=args["e2b.seal.token"]
with open(conf["drives"][0]["path_on_host"], "r+b") as src:
    src.write(b"private VM changes")
with open(conf["drives"][1]["path_on_host"], "r+b") as f:
    assert f.read(40)==b"E2BSEAL1"+token.encode()
    print("E2B_SEAL_RESULT token="+token+" code=OK bytes=4096",flush=True)
    f.seek(1024)
    f.write(struct.pack("<I8xB23xI8x16s",0xe0f5e1e2,12,1,uuid.UUID(args["e2b.seal.uuid"]).bytes))
`
	require.NoError(t, os.WriteFile(fc, []byte(program), 0700))
	source := dir + "/disk"
	contents := make([]byte, 4096)
	require.NoError(t, os.WriteFile(source, contents, 0600))
	r := request{kernel: "kernel", initrd: "initrd", fc: fc, source: source, store: dir + "/layers", scope: "team", build: "first"}
	base, err := r.run(t.Context())
	require.NoError(t, err)
	require.Len(t, base, 1)
	after, err := os.ReadFile(source)
	require.NoError(t, err)
	require.Equal(t, contents, after)
	first, err := os.Stat(base[0].Path)
	require.NoError(t, err)
	data, err := json.Marshal(base)
	require.NoError(t, err)
	r.parent = dir + "/chain"
	require.NoError(t, os.WriteFile(r.parent, data, 0600))
	r.build = "second"
	chain, err := r.run(t.Context())
	require.NoError(t, err)
	require.Len(t, chain, 2)
	require.Equal(t, base[0], chain[0])
	second, err := os.Stat(chain[0].Path)
	require.NoError(t, err)
	require.True(t, os.SameFile(first, second))
	r.scope = "other"
	_, err = r.run(t.Context())
	require.Error(t, err)
	r.scope = "team"
	require.NoError(t, os.WriteFile(fc, []byte(program+"\nsys.exit(1)\n"), 0700))
	_, err = r.run(t.Context())
	require.Error(t, err)
	entries, err := os.ReadDir(r.store)
	require.NoError(t, err)
	require.Len(t, entries, 1)
}

func TestTooMuchConsoleOutput(t *testing.T) {
	t.Parallel()
	var log serialLog
	_, err := log.Write(make([]byte, 2<<20))
	require.Error(t, err)
}
