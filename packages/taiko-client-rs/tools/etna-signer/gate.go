package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"time"

	"github.com/cometbft/cometbft/privval"
	pv "github.com/cometbft/cometbft/proto/tendermint/privval"
	tm "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/types"
)

const maxControlFrame = 16 * 1024

// controlSchema is the app's trust-control wire version; the gate refuses any other.
const controlSchema = 2

// trustResponse is the part of the app's trust snapshot the gate reads. The app reports
// "ready" only after its own checks (SYNC-9-5, RECOV-8.2-4), so other fields are ignored.
type trustResponse struct {
	SchemaVersion uint64  `json:"schema_version"`
	SessionID     string  `json:"session_id"`
	ChainID       *string `json:"chain_id"`
	Phase         string  `json:"phase"`
	Reason        *string `json:"reason"`
	// EligibleHeight is the only height the app admits for signing (SYNC-9-10); a ready reply
	// without it refuses.
	EligibleHeight *uint64 `json:"eligible_height"`
}

// errControlUnavailable marks a trust query that never got a reply; a malformed reply is not.
var errControlUnavailable = errors.New("checkpoint trust control unavailable")

// errTrustPending marks a refusal the same signing request may still see cleared; any other
// refusal is final.
var errTrustPending = errors.New("checkpoint trust pending")

// signingHold bounds the trust decision for one signing request (SYNC-9-6a, SYNC-9-12). It stays
// below Comet's fixed 5 s signer read timeout, after which Comet retries (SYNC-9-11), and leaves
// an authorized step 1.5 s for its four fsyncs.
const signingHold = 3500 * time.Millisecond

// trustPoll is the pause between two trust rounds of one held signing request.
const trustPoll = 100 * time.Millisecond

type gate struct {
	path    string
	timeout time.Duration
	// hold is the trust decision budget of one signing request; zero makes one round.
	hold    time.Duration
	session atomic.Pointer[string]
	// conn is the current Comet transport and the Comet process its session was admitted for.
	conn atomic.Pointer[cometConn]
	// supervisor reports the Comet process and store instance it started (RECOV-8.2-2).
	supervisor  supervisorClient
	authorized  func(*trustResponse)
	unavailable func(error)
	denialPath  string
	denials     uint64
	observation sync.Mutex
	transportMu sync.Mutex
	transports  map[*trackedConn]struct{}
	stopping    bool
	// terminal distinguishes uncertain signing persistence from recoverable trust loss.
	terminal chan error
}

func newGate(path string, timeout time.Duration) *gate {
	return &gate{path: path, timeout: timeout, terminal: make(chan error, 1)}
}

// stopIfUncertain asks for exit with exitSigningStateUnsafe, so the supervisor halts instead
// of restarting a signer whose state needs inspection (RECOV-8.2-3).
func (g *gate) stopIfUncertain(err error) bool {
	if !errors.Is(err, errSigningStateUnsafe) {
		return false
	}
	select {
	case g.terminal <- err:
	default:
	}
	return true
}

// query sends one trust request on its own bounded connection; authorization is never cached.
func (g *gate) query(op string, session string, deadline time.Time) (*trustResponse, error) {
	if limit := time.Now().Add(g.timeout); limit.Before(deadline) {
		deadline = limit
	}
	wait := time.Until(deadline)
	if wait <= 0 {
		return nil, fmt.Errorf("%w: trust decision deadline passed", errControlUnavailable)
	}
	c, err := net.DialTimeout("unix", g.path, wait)
	if err != nil {
		return nil, fmt.Errorf("%w: %w", errControlUnavailable, err)
	}
	defer c.Close()
	if err = c.SetDeadline(deadline); err != nil {
		return nil, fmt.Errorf("%w: %w", errControlUnavailable, err)
	}
	request := map[string]any{"schema_version": controlSchema, "op": op}
	if op == "check_session" {
		request["session_id"] = session
	}
	if err = json.NewEncoder(c).Encode(request); err != nil {
		return nil, fmt.Errorf("%w: %w", errControlUnavailable, err)
	}
	line, err := bufio.NewReader(io.LimitReader(c, maxControlFrame+1)).ReadBytes('\n')
	if err != nil {
		if len(line) > maxControlFrame {
			return nil, errors.New("oversize control response")
		}
		return nil, fmt.Errorf("%w: %w", errControlUnavailable, err)
	}
	if len(line) > maxControlFrame {
		return nil, errors.New("oversize control response")
	}
	// Duplicate keys at any depth make the reply ambiguous and fail closed.
	if err = uniqueJSON(json.NewDecoder(bytes.NewReader(line))); err != nil {
		return nil, err
	}
	var fields map[string]json.RawMessage
	if err = json.Unmarshal(line, &fields); err != nil {
		return nil, err
	}
	// chain_id is null before InitChain; begin_session accepts that, a signing request does not.
	for _, field := range []string{"schema_version", "session_id", "chain_id", "phase"} {
		raw, ok := fields[field]
		if !ok {
			return nil, fmt.Errorf("missing %s", field)
		}
		if field != "chain_id" && bytes.Equal(bytes.TrimSpace(raw), []byte("null")) {
			return nil, fmt.Errorf("null %s", field)
		}
	}
	// Decode from the exact keys only: encoding/json matches struct fields case-insensitively,
	// so a later "Phase" or "CHAIN_ID" would otherwise override the real key.
	var res trustResponse
	for field, target := range map[string]any{"schema_version": &res.SchemaVersion, "session_id": &res.SessionID, "chain_id": &res.ChainID, "phase": &res.Phase, "reason": &res.Reason, "eligible_height": &res.EligibleHeight} {
		if raw, ok := fields[field]; ok {
			if err = json.Unmarshal(raw, target); err != nil {
				return nil, fmt.Errorf("%s: %w", field, err)
			}
		}
	}
	if res.SchemaVersion != controlSchema || res.SessionID == "" {
		return nil, errors.New("invalid control version/session")
	}
	return &res, nil
}
func uniqueJSON(d *json.Decoder) error {
	token, err := d.Token()
	if err != nil {
		return err
	}
	delim, ok := token.(json.Delim)
	if !ok {
		return nil
	}
	seen := map[string]bool{}
	for d.More() {
		if delim == '{' {
			key, e := d.Token()
			if e != nil {
				return e
			}
			s := key.(string)
			if seen[s] {
				return errors.New("duplicate control field")
			}
			seen[s] = true
		}
		if err := uniqueJSON(d); err != nil {
			return err
		}
	}
	_, err = d.Token()
	return err
}

// verdict judges one check_session reply for a signing request at height (SYNC-9-10/9-11);
// only "ready" at the eligible height admits. The caller matches the session.
func verdict(r *trustResponse, chain string, height int64) error {
	reason := ""
	if r.Reason != nil {
		reason = ": " + *r.Reason
	}
	switch {
	case r.Phase == "halted":
		return fmt.Errorf("checkpoint trust halted for chain %s%s", chain, reason)
	case r.ChainID != nil && *r.ChainID != chain:
		return fmt.Errorf("checkpoint trust is for chain %q, not %s", *r.ChainID, chain)
	case r.Phase != "ready" || r.ChainID == nil:
		return fmt.Errorf("%w: checkpoint trust is not ready for chain %s%s", errTrustPending, chain, reason)
	case r.EligibleHeight == nil || *r.EligibleHeight == 0 || *r.EligibleHeight > math.MaxInt64:
		return errors.New("ready checkpoint trust names no eligible height")
	case height <= 0 || uint64(height) != *r.EligibleHeight:
		return fmt.Errorf("height %d is not the eligible height %d after the app's committed boundary (SYNC-9-10)", height, *r.EligibleHeight)
	}
	return nil
}

// authorize repeats trust and admission rounds while pending within the hold, and returns the
// decision's deadline, which also bounds the request's supervisor queries.
func (g *gate) authorize(signer types.PrivValidator, chain string, height int64) (time.Time, error) {
	budget := g.hold
	if budget <= 0 {
		budget = 2 * g.timeout
	}
	deadline := time.Now().Add(budget)
	for {
		err := g.check(chain, height, deadline)
		if err == nil {
			err = g.admitSession(signer, deadline)
		}
		if err == nil || g.hold <= 0 || !errors.Is(err, errTrustPending) || time.Until(deadline) <= trustPoll || g.isStopping() {
			return deadline, err
		}
		time.Sleep(trustPoll)
	}
}

// check is one trust round; it begins a fresh closed session when there is none or the app's
// session changed.
func (g *gate) check(chain string, height int64, deadline time.Time) error {
	if g.isStopping() {
		return errors.New("signer stopped")
	}
	sessionPtr := g.session.Load()
	if sessionPtr == nil {
		if _, err := g.begin(deadline); err != nil {
			return err
		}
		return fmt.Errorf("%w: began a fresh closed trust session", errTrustPending)
	}
	session := *sessionPtr
	r, err := g.query("check_session", session, deadline)
	if errors.Is(err, errControlUnavailable) {
		return fmt.Errorf("%w: %w", errTrustPending, err)
	}
	if err != nil {
		return err
	}
	if r.SessionID != session {
		if _, err = g.begin(deadline); err != nil {
			return err
		}
		return fmt.Errorf("%w: trust session changed; began a fresh closed session", errTrustPending)
	}
	if err = verdict(r, chain, height); err != nil {
		return err
	}
	if g.authorized != nil {
		g.authorized(r)
	}
	return nil
}

// publishObservation never contains private signing data or grants authorization. Failure
// stops this process rather than silently disabling the supervisor's refusal detection.
func (g *gate) publishObservation(denied bool) {
	g.observation.Lock()
	defer g.observation.Unlock()
	if denied {
		g.denials++
	}
	// A dial in flight at shutdown must not fail on an observation directory already gone.
	if g.denialPath == "" || g.isStopping() {
		return
	}
	session := ""
	if current := g.session.Load(); current != nil {
		session = *current
	}
	data, _ := json.Marshal(map[string]any{"sequence": g.denials, "session_id": session})
	temporary, err := os.CreateTemp(filepath.Dir(g.denialPath), ".signer-observation-")
	if err != nil {
		panic("cannot persist signer observation")
	}
	defer os.Remove(temporary.Name())
	if _, err := temporary.Write(data); err != nil {
		temporary.Close()
		panic("cannot persist signer observation")
	}
	if err := temporary.Close(); err != nil {
		panic("cannot close signer observation")
	}
	if err := os.Rename(temporary.Name(), g.denialPath); err != nil {
		panic("cannot publish signer observation")
	}
}

// begin opens and publishes a fresh closed session for the current transport (SYNC-9-4).
func (g *gate) begin(deadline time.Time) (string, error) {
	if g.isStopping() {
		return "", errors.New("signer stopped")
	}
	g.session.Store(nil)
	response, err := g.query("begin_session", "", deadline)
	if errors.Is(err, errControlUnavailable) {
		return "", fmt.Errorf("%w: %w", errTrustPending, err)
	}
	if err != nil {
		return "", err
	}
	if response.Phase == "ready" {
		return "", errors.New("begin_session did not close trust")
	}
	g.transportMu.Lock()
	if g.stopping {
		g.transportMu.Unlock()
		return "", errors.New("signer stopped")
	}
	g.session.Store(&response.SessionID)
	g.transportMu.Unlock()
	g.publishObservation(false)
	return response.SessionID, nil
}

// dialer connects to Comet promptly and begins the connection's closed session before exposing
// it, so Comet's first GetPubKey is answered within its 3 s accept and 5 s read timeouts
// (START-10-6, SYNC-9-12). Every reconnect starts a new closed session (SYNC-9-4).
func (g *gate) dialer(base privval.SocketDialer) privval.SocketDialer {
	return func() (net.Conn, error) {
		if g.isStopping() {
			return nil, errors.New("signer stopped")
		}
		g.session.Store(nil)
		g.conn.Store(nil)
		conn, err := base()
		if err != nil {
			return nil, err
		}
		g.conn.Store(newCometConn(conn))
		conn, err = g.trackTransport(conn)
		if err != nil {
			return nil, err
		}
		if _, err = g.begin(time.Now().Add(g.timeout)); err != nil {
			if g.isStopping() {
				conn.Close()
				return nil, err
			}
			if g.unavailable != nil {
				g.unavailable(err)
			}
			g.publishObservation(false)
		}
		return &reconnectingConn{Conn: conn}, nil
	}
}

func (g *gate) handle(signer types.PrivValidator, req pv.Message, chain string) (pv.Message, error) {
	var signing, invalid bool
	var requestChain string
	var height int64
	switch r := req.Sum.(type) {
	case *pv.Message_SignVoteRequest:
		signing = true
		invalid = r == nil || r.SignVoteRequest == nil || r.SignVoteRequest.Vote == nil
		if !invalid {
			requestChain = r.SignVoteRequest.ChainId
			vote := r.SignVoteRequest.Vote
			height = vote.Height
			_, blockErr := types.BlockIDFromProto(&vote.BlockID)
			invalid = blockErr != nil || vote.Height <= 0 || vote.Round < 0 || (vote.Type != tm.PrevoteType && vote.Type != tm.PrecommitType)
		}
	case *pv.Message_SignProposalRequest:
		signing = true
		invalid = r == nil || r.SignProposalRequest == nil || r.SignProposalRequest.Proposal == nil
		if !invalid {
			requestChain = r.SignProposalRequest.ChainId
			proposal := r.SignProposalRequest.Proposal
			height = proposal.Height
			_, blockErr := types.BlockIDFromProto(&proposal.BlockID)
			invalid = blockErr != nil || proposal.Type != tm.ProposalType || proposal.Height <= 0 || proposal.Round < 0 || proposal.PolRound < -1 || proposal.PolRound >= proposal.Round
		}
	case *pv.Message_PubKeyRequest:
		if r == nil || r.PubKeyRequest == nil {
			return pv.Message{}, errors.New("nil pubkey request")
		}
	case *pv.Message_PingRequest:
	default:
		return pv.Message{}, errors.New("unsupported signer request")
	}
	if signing {
		var err error
		if invalid || requestChain != chain {
			err = errors.New("invalid signing request or chain ID")
		} else {
			// The chain match and a fresh trust check bind every signature to this chain's state
			// (RECOV-8.2-4/8.2-5, SYNC-9-10); admission binds it to the Comet process
			// (RECOV-8.2-2).
			var deadline time.Time
			if deadline, err = g.authorize(signer, chain, height); err == nil {
				if pv, ok := signer.(continuitySigner); ok {
					var request requestContext
					if request, err = g.requestFor(pv, height, deadline); err == nil {
						pv.setRequest(request)
						defer pv.setRequest(requestContext{})
					}
				}
			}
		}
		if err != nil {
			// A replay session keeps this height closed without fencing it; a restart retries.
			if pv, ok := signer.(continuitySigner); ok && !invalid {
				pv.refusedAt(height)
			}
			if !g.stopIfUncertain(err) {
				g.publishObservation(true)
			}

			remote := &pv.RemoteSignerError{Code: 1, Description: "checkpoint trust denied: " + err.Error()}
			switch req.Sum.(type) {
			case *pv.Message_SignVoteRequest:
				return pv.Message{Sum: &pv.Message_SignedVoteResponse{SignedVoteResponse: &pv.SignedVoteResponse{Error: remote}}}, err
			default:
				return pv.Message{Sum: &pv.Message_SignedProposalResponse{SignedProposalResponse: &pv.SignedProposalResponse{Error: remote}}}, err
			}
		}
	}
	response, err := privval.DefaultValidationRequestHandler(signer, req, chain)
	g.stopIfUncertain(err)
	if pv, ok := signer.(continuitySigner); ok && signing {
		if closed, height, round := pv.stoppedAfter(); closed {
			g.reportStop(height, round, time.Now().Add(time.Second))
		}
	}
	return response, err
}
