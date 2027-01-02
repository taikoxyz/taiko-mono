package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"github.com/cometbft/cometbft/privval"
)

// The consensus driver supplies only the replies and its temporary home.
// Evaluate keyMustWait on the same saved vote without attaching the key.
func TestEtnaProgressAdmission(t *testing.T) {
	dir := os.Getenv("ETNA_PROGRESS_HOME")
	if dir == "" {
		t.Skip("no progress fixture")
	}
	var replies [][]byte
	check(t, json.NewDecoder(os.Stdin).Decode(&replies))
	if len(replies) != 4 {
		t.Fatalf("want one pre-restart and three post-restart replies, got %d", len(replies))
	}
	signer := privval.LoadFilePV(filepath.Join(dir, "key"), filepath.Join(dir, "state"))
	if h := signer.LastSignState.Height; h != 133 {
		t.Fatalf("expected a saved vote at 133, got %d", h)
	}
	record := filepath.Join(dir, "validator-key")
	if _, err := os.Stat(record); !os.IsNotExist(err) {
		t.Fatalf("expected no owner marker, got %v", err)
	}
	gates := make([]int, len(replies))
	for i, reply := range replies {
		app := restartApp{status: reply}
		status, err := queryStatus(app)
		check(t, err)
		if status.Head != signer.LastSignState.Height || status.Trust == "" {
			t.Fatalf("unexpected status at sample %d: %+v", i, status)
		}
		gates[i] = admission(t, app, signer, record)
	}
	fmt.Println("ETNA-ADMISSION", gates)
}
