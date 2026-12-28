package main

import (
	"bytes"
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	abcicli "github.com/cometbft/cometbft/abci/client"
	abci "github.com/cometbft/cometbft/abci/types"
	cfg "github.com/cometbft/cometbft/config"
	"github.com/cometbft/cometbft/libs/log"
)

// The first start must leave through the production exit path. Stop the
// second after newNode has run the handshaker, before starting consensus.
func TestEtnaWriteChild(t *testing.T) {
	args := flag.Args()
	if len(args) != 5 || args[0] != "write-child" {
		t.Skip("subprocess only")
	}
	root, socket, store := args[1], args[2], args[3]
	if args[4] == "exited" {
		os.Args = []string{"etna-comet", "start", "--home", root, "--proxy_app", socket,
			"--app-store", store, "--rpc.laddr=", "--p2p.laddr=tcp://127.0.0.1:0", "--p2p.pex=false"}
		main()
		t.Fatal("launcher returned normally after failed Commit")
	}
	config := cfg.DefaultConfig().SetRoot(root)
	config.ProxyApp = socket
	config.RPC.ListenAddress = ""
	config.P2P.ListenAddress = "tcp://127.0.0.1:0"
	node, err := newNode(config, log.NewNopLogger(), options{store: store})
	check(t, err)
	if node.BlockStore().Height() != 6 {
		t.Fatal("launcher lost height 45")
	}
}

// The stock client waits for Flush as part of Commit. Its error alone
// cannot rule out a Commit reply followed by a disconnect before Flush.
// Repeat the failed write in isolation and require EOF at the first byte.
func checkCommitEOF(t *testing.T, socket string) {
	t.Helper()
	conn, err := net.DialTimeout("unix", strings.TrimPrefix(socket, "unix://"), time.Second)
	check(t, err)
	defer conn.Close()
	check(t, conn.SetDeadline(time.Now().Add(3*time.Second)))
	check(t, abci.WriteMessage(abci.ToRequestCommit(), conn))
	if n, err := conn.Read(make([]byte, 1)); n != 0 || err != io.EOF {
		t.Fatalf("failed Commit returned %d bytes, err %v, want zero bytes and EOF", n, err)
	}
}

func TestEtnaWrite(t *testing.T) {
	c := readResumeCase(t)
	if len(c.Steps) != 1 || (c.Steps[0] != 0 && c.Steps[0] != 1) {
		t.Fatalf("invalid Commit probe input %v", c.Steps)
	}
	client := abcicli.NewSocketClient(c.Socket, true)
	check(t, client.Start())
	defer client.Stop()
	r := makeReplay(t, client, c.Chain, c.ParentHash, c.ParentID, c.PubKey, c.Power, c.Proposals, true)
	config := cfg.DefaultConfig().SetRoot(t.TempDir())
	store := t.TempDir()
	r.prepareHome(t, config, store, 5)
	r.withHome(t, config, func(disk *stockReplay) {
		disk.acceptDecision(t)
		disk.saveBlock(t, 6)
		r.seen = disk.seen
		disk.response(t)
	})
	binary, err := os.Executable()
	check(t, err)
	var original []byte
	for _, phase := range []string{"exited", "saved"} {
		ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
		cmd := exec.CommandContext(ctx, binary, "-test.run=^TestEtnaWriteChild$", "-test.timeout=9s", "--",
			"write-child", config.RootDir, c.Socket, store, phase)
		cmd.Env = []string{"HOME=" + config.RootDir}
		out, err := cmd.CombinedOutput()
		cancel()
		if phase == "exited" {
			var exit *exec.ExitError
			// A queued Flush can leave unread bytes when the server drops
			// the socket. Require a transport error in the actual Commit.
			_, reason, found := strings.Cut(string(out), "error during handshake: error on replay: commit failed for application: read message: ")
			reason, _, _ = strings.Cut(reason, "\n")
			if !errors.As(err, &exit) || exit.ExitCode() != 1 || !found ||
				(reason != "EOF" && !strings.HasSuffix(reason, "connection reset by peer")) {
				t.Fatalf("expected handshake exit on Commit disconnect: %v\n%s", err, out)
			}
		} else if err != nil {
			t.Fatalf("restart failed: %v\n%s", err, out)
		}
		var head int
		r.withHome(t, config, func(disk *stockReplay) {
			head = disk.stateHead(t)
			disk.checkDecision(t)
			saved := disk.resumeResponse(t)
			if phase == "exited" {
				original = saved
			} else if !bytes.Equal(original, saved) {
				t.Fatal("replay changed the saved response")
			}
		})
		message := fmt.Sprintf("%s %d", phase, head)
		reply, err := client.Echo(t.Context(), message)
		check(t, err)
		if phase == "saved" {
			fmt.Println("WRITE " + reply.Message)
		} else if reply.Message != message {
			t.Fatal("missing exit acknowledgement")
		} else if c.Steps[0] == 1 {
			checkCommitEOF(t, c.Socket)
		}
	}
}
