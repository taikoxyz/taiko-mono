package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"cloud.google.com/go/kms/apiv1/kmspb"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	cmtjson "github.com/cometbft/cometbft/libs/json"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/privval"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
	"google.golang.org/api/option"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

const (
	retryChain = "etna"
	retryExit  = 37
)

func retryVote(kind cmtproto.SignedMsgType) *cmtproto.Vote {
	return &cmtproto.Vote{
		Type: kind, Height: 44, Timestamp: time.Unix(1700000000, 0).UTC(),
		BlockID: cmtproto.BlockID{
			Hash:          bytes.Repeat([]byte{1}, 32),
			PartSetHeader: cmtproto.PartSetHeader{Total: 1, Hash: bytes.Repeat([]byte{2}, 32)},
		},
	}
}

// Both processes use one local test key and one request history. A non-nil
// precommit signs an extension before checking for a reusable vote signature.
type retryKMS struct {
	*fakeKMS
	name            string
	extension, vote []byte
	site, n         int
	mu              sync.Mutex
	calls, refused  int
	voteSigned      bool
}

func (s *retryKMS) AsymmetricSign(ctx context.Context, req *kmspb.AsymmetricSignRequest) (*kmspb.AsymmetricSignResponse, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.calls++
	digest := req.Digest.GetSha256()
	var site int
	switch {
	case req.Name != s.name:
		return nil, status.Error(codes.InvalidArgument, "different test key")
	case bytes.Equal(digest, s.extension):
		site = 1
		if s.voteSigned {
			site = 3
		}
	case bytes.Equal(digest, s.vote) && !s.voteSigned:
		site = 2
	default:
		return nil, status.Error(codes.InvalidArgument, "unexpected vote request")
	}
	if s.site == site && s.refused < s.n {
		s.refused++
		return nil, status.Error(codes.PermissionDenied, "fixture refusal")
	}
	resp, err := s.fakeKMS.AsymmetricSign(ctx, req)
	if err == nil && site == 2 {
		s.voteSigned = true
	}
	return resp, err
}

// Pause the signing goroutine while the parent samples both the service
// and the state file. A cut exits inside retryingKey.Sign, before its sleep.
func retryPause(t *testing.T, event int) {
	fmt.Println("STEP", event)
	var ack [1]byte
	_, err := io.ReadFull(os.Stdin, ack[:])
	require.NoError(t, err)
	if event == 2 && ack[0] == 'x' {
		os.Exit(retryExit)
	}
	require.Equal(t, byte('+'), ack[0])
}

type retryLog struct {
	log.Logger
	t *testing.T
}

func (l retryLog) Error(message string, fields ...any) {
	require.Equal(l.t, "the consensus waits for the validator key to sign", message)
	require.Len(l.t, fields, 2)
	require.Equal(l.t, codes.PermissionDenied, status.Code(fields[1].(error)))
	retryPause(l.t, 2)
}

func TestKeyRetryChild(t *testing.T) {
	port := os.Getenv("ETNA_RETRY_PORT")
	if port == "" {
		t.Skip("key retry subprocess only")
	}
	number, err := strconv.ParseUint(port, 10, 16)
	require.NoError(t, err)
	require.Positive(t, number)
	dir, err := os.Stat(os.Getenv("ETNA_RETRY_DIR"))
	require.NoError(t, err)
	cwd, err := os.Stat(".")
	require.NoError(t, err)
	require.True(t, os.SameFile(cwd, dir))
	// TestMain already disabled authentication and installed the local test
	// transport. Use the parent's listener instead of this child's empty fake.
	kmsOptions = append(kmsOptions, option.WithEndpoint("127.0.0.1:"+port), option.WithGRPCDialOption(grpc.WithNoProxy()))
	ref := kmsPrefix + os.Getenv("ETNA_RETRY_NAME")
	signer, err := loadSigner(ref, ".", retryChain, retryLog{log.NewNopLogger(), t})
	require.NoError(t, err)
	public, err := signer.GetPubKey()
	require.NoError(t, err)
	checkState := func() {
		raw, err := os.ReadFile(statePath(".", retryChain))
		require.NoError(t, err)
		loaded, err := cmtjson.Marshal(signer.LastSignState)
		require.NoError(t, err)
		require.JSONEq(t, string(raw), string(loaded))
	}
	checkState()
	sign := func(v *cmtproto.Vote) *types.Vote {
		vote, err := types.VoteFromProto(v)
		require.NoError(t, err)
		vote.ValidatorAddress = public.Address()
		// Etna genesis disables vote extensions. Consensus still calls
		// FilePV before dropping the extension signature from its vote.
		_, err = types.SignAndCheckVote(vote, signer, retryChain, false)
		require.NoError(t, err)
		checkState()
		require.NoError(t, vote.ValidateBasic())
		require.Empty(t, vote.ExtensionSignature)
		require.Equal(t, signer.LastSignState.Signature, vote.Signature)
		require.True(t, public.VerifySignature(types.VoteSignBytes(retryChain, vote.ToProto()), vote.Signature))
		return vote
	}
	if os.Getenv("ETNA_RETRY_COLD") == "true" {
		saved := signer.LastSignState
		retryPause(t, 4)
		v := retryVote(cmtproto.SignedMsgType(saved.Step - 1))
		original := v.Timestamp
		v.Timestamp = original.Add(time.Second)
		signed := sign(v)
		require.Equal(t, original, signed.Timestamp)
		require.Equal(t, saved.Signature, signed.Signature)
		retryPause(t, 5)
		if v.Type == cmtproto.PrecommitType {
			return
		}
	}
	sign(retryVote(cmtproto.PrecommitType))
	retryPause(t, 3)
}

func retryProcess(t *testing.T, dir, name string, port int, cold bool, observe func(int) bool) {
	self, err := os.Executable()
	require.NoError(t, err)
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, self, "-test.run=^TestKeyRetryChild$", "-test.timeout=9s")
	cmd.Dir = dir
	cmd.Env = []string{"GOMAXPROCS=2", "ETNA_RETRY_DIR=" + dir, "ETNA_RETRY_NAME=" + name,
		fmt.Sprintf("ETNA_RETRY_PORT=%d", port), fmt.Sprintf("ETNA_RETRY_COLD=%t", cold)}
	in, err := cmd.StdinPipe()
	require.NoError(t, err)
	out, err := cmd.StdoutPipe()
	require.NoError(t, err)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	require.NoError(t, cmd.Start())
	defer func() {
		if cmd.ProcessState == nil {
			cancel()
			_ = cmd.Wait()
		}
	}()
	exit := 0
	var output strings.Builder
	scanner := bufio.NewScanner(out)
	for scanner.Scan() {
		line := scanner.Text()
		if !strings.HasPrefix(line, "STEP ") {
			fmt.Fprintln(&output, line)
			continue
		}
		var event int
		_, err := fmt.Sscanf(line, "STEP %d", &event)
		require.NoError(t, err)
		ack := "+"
		if observe(event) {
			ack, exit = "x", retryExit
		}
		_, err = io.WriteString(in, ack)
		require.NoError(t, err)
	}
	require.NoError(t, scanner.Err())
	err = cmd.Wait()
	require.NoError(t, ctx.Err())
	require.Equal(t, exit, cmd.ProcessState.ExitCode(), "%v: %s%s", err, output.String(), stderr.String())
}

func keyRetryTrace(t *testing.T, site, n, cut int) [][]int {
	dir := t.TempDir()
	path := statePath(dir, retryChain)
	private := secp256k1eth.GenPrivKey()
	ref, key := addKMSKey(t, private)
	pv := privval.NewFilePV(private, "", path)
	require.NoError(t, pv.SignVote(retryChain, retryVote(cmtproto.PrevoteType)))
	vote := retryVote(cmtproto.PrecommitType)
	service := &retryKMS{
		fakeKMS: &cloud, name: strings.TrimPrefix(ref, kmsPrefix), site: site, n: n,
		extension: keccak(types.VoteExtensionSignBytes(retryChain, vote)),
		vote:      keccak(types.VoteSignBytes(retryChain, vote)),
	}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(t, err)
	server := grpc.NewServer()
	kmspb.RegisterKeyManagementServiceServer(server, service)
	go server.Serve(listener)
	defer server.Stop()

	var rows [][]int
	var previous []byte
	var file os.FileInfo
	rejections := 0
	observe := func(event int) bool {
		service.mu.Lock()
		defer service.mu.Unlock()
		require.Equal(t, int(key.requests.Load())+service.refused, service.calls)
		raw, err := os.ReadFile(path)
		require.NoError(t, err)
		info, err := os.Stat(path)
		require.NoError(t, err)
		var state privval.FilePVLastSignState
		require.NoError(t, cmtjson.Unmarshal(raw, &state))
		require.EqualValues(t, 44, state.Height)
		require.Zero(t, state.Round)
		// FilePV reserves step 1 for proposals.
		saved := int(state.Step) - 1
		require.Contains(t, []int{1, 2}, saved)
		require.Equal(t, service.voteSigned, saved == 2)
		expected := types.VoteSignBytes(retryChain, retryVote(cmtproto.SignedMsgType(saved)))
		require.Equal(t, expected, []byte(state.SignBytes))
		require.True(t, private.PubKey().VerifySignature(expected, state.Signature))
		if event != 1 && event != 3 {
			require.Equal(t, previous, raw)
			require.True(t, os.SameFile(file, info), "saved vote was rewritten")
			require.Equal(t, file.ModTime(), info.ModTime())
		}
		previous, file = raw, info
		reply := 0
		switch event {
		case 1:
			require.Equal(t, 1, saved)
		case 2:
			rejections++
			require.Equal(t, rejections, service.refused)
		case 3:
			require.Equal(t, 2, saved)
			reply = 1
		case 4:
			require.Equal(t, rows[len(rows)-1][5], service.calls)
		case 5:
			// A stored prevote needs no request. A stored precommit
			// still needs a fresh extension signature.
			require.Equal(t, rows[len(rows)-1][5]+saved-1, service.calls)
			reply = 1
		default:
			t.Fatalf("unexpected event %d", event)
		}
		rows = append(rows, []int{site, n, cut, event, saved, service.calls, reply})
		return event == 2 && cut == rejections
	}
	observe(1)
	for _, cold := range []bool{false, true} {
		retryProcess(t, dir, service.name, listener.Addr().(*net.TCPAddr).Port, cold, observe)
		raw, err := os.ReadFile(path)
		require.NoError(t, err)
		require.Equal(t, previous, raw)
	}
	require.Equal(t, n, rejections)
	require.Len(t, rows, 4+n)
	require.Equal(t, 2, rows[len(rows)-1][4])
	return rows
}

func TestEtnaKeyRetry(t *testing.T) {
	inputs := [][3]int{{0, 0, 0}}
	for site := 1; site <= 3; site++ {
		for n := 1; n <= 2; n++ {
			for cut := 0; cut <= n && (site != 3 || cut == 0); cut++ {
				inputs = append(inputs, [3]int{site, n, cut})
			}
		}
	}
	if raw := os.Getenv("ETNA_KEY_RETRY"); raw != "" {
		var requests [][]*int
		require.NoError(t, json.Unmarshal([]byte(raw), &requests))
		require.NotEmpty(t, requests)
		var selected [][3]int
		for _, request := range requests {
			require.Len(t, request, 3)
			var input [3]int
			for i, value := range request {
				require.NotNil(t, value)
				input[i] = *value
			}
			require.Contains(t, inputs, input)
			require.NotContains(t, selected, input, "duplicate input")
			selected = append(selected, input)
		}
		inputs = selected
	}
	for _, input := range inputs {
		t.Run(fmt.Sprint(input), func(t *testing.T) {
			rows := keyRetryTrace(t, input[0], input[1], input[2])
			data, err := json.Marshal(rows)
			require.NoError(t, err)
			fmt.Println("ETNA " + string(data))
		})
	}
}
