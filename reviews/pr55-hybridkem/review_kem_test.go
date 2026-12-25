package hybridtls

// Review-only test for postfiatd PR #55 (hybridkem.go). Not part of the PR:
// review-run.sh copies it into a scratch copy of pkg/transport/hybridtls.
//
// TestReviewOracle: N untampered handshakes. Each one is driven through the
// PR's own client helpers (deriveSecret, transcriptHash, confirmationTag) and
// the PR's server path (serverComplete), with every raw value written to
// $REVIEW_OUT/oracle.jsonl, then recomputed here with an independent Go
// combiner and later by oracle.py (Python stdlib, own X25519). It also runs
// RunHybridHandshake(TamperNone) N times and records each decision event.
//
// TestReviewEdges: raw-value edge/negative matrix. Every row prints the values
// it compares on both sides (hex, lengths, sha256), the error type and text,
// and the classification, as one EDGE line of JSON.

import (
	"bytes"
	"crypto/ecdh"
	"crypto/hmac"
	"crypto/mlkem"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"testing"
)

type honestRun struct {
	share       *serverShare
	flight      *clientFlight
	ek          []byte
	serverPriv  []byte
	serverPub   []byte
	clientPriv  []byte
	ssX, ssKEM  []byte
	secret      []byte
	transcript  []byte
	kemDKSeed   []byte
	clientXPriv *ecdh.PrivateKey
}

// honest mirrors RunHybridHandshake L188-220 step by step, keeping the raw values.
func honest(t *testing.T) *honestRun {
	t.Helper()
	kemDK, err := mlkem.GenerateKey768()
	if err != nil {
		t.Fatal(err)
	}
	xPriv, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	share := &serverShare{kemDK: kemDK, x25519: xPriv}
	ek := kemDK.EncapsulationKey()
	ssKEM, ct := ek.Encapsulate()
	cPriv, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	ssX, err := cPriv.ECDH(xPriv.PublicKey())
	if err != nil {
		t.Fatal(err)
	}
	secret := deriveSecret(ssX, ssKEM)
	fl := &clientFlight{ciphertext: ct, x25519Pub: cPriv.PublicKey().Bytes()}
	th := transcriptHash(ek.Bytes(), xPriv.PublicKey().Bytes(), fl.x25519Pub, fl.ciphertext)
	fl.tag = confirmationTag(secret, th)
	return &honestRun{share: share, flight: fl, ek: ek.Bytes(), serverPriv: xPriv.Bytes(),
		serverPub: xPriv.PublicKey().Bytes(), clientPriv: cPriv.Bytes(), ssX: ssX, ssKEM: ssKEM,
		secret: secret, transcript: th, kemDKSeed: kemDK.Bytes(), clientXPriv: cPriv}
}

func cat(parts ...[]byte) []byte {
	var b []byte
	for _, p := range parts {
		b = append(b, p...)
	}
	return b
}

func h(b []byte) string { return hex.EncodeToString(b) }

func sum(b []byte) string { s := sha256.Sum256(b); return h(s[:]) }

func clone(b []byte) []byte { return append([]byte(nil), b...) }

func reviewN(t *testing.T) int {
	n := 1000
	if s := os.Getenv("REVIEW_N"); s != "" {
		v, err := strconv.Atoi(s)
		if err != nil {
			t.Fatal(err)
		}
		n = v
	}
	return n
}

func TestReviewOracle(t *testing.T) {
	n := reviewN(t)
	out := os.Getenv("REVIEW_OUT")
	if out == "" {
		out = t.TempDir()
	}
	f, err := os.Create(filepath.Join(out, "oracle.jsonl"))
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	label := []byte("hybrid-tls key confirmation")
	mismatches := 0
	for i := 0; i < n; i++ {
		r := honest(t)
		// Independent Go combiner: one-shot sha256.Sum256 over explicit concatenations.
		sec := sha256.Sum256(cat(r.ssX, r.ssKEM))
		th := sha256.Sum256(cat(r.ek, r.serverPub, r.flight.x25519Pub, r.flight.ciphertext))
		m := hmac.New(sha256.New, sec[:])
		m.Write(cat(label, th[:]))
		tag := m.Sum(nil)
		// Server side through the PR's code, on a copy of the flight.
		res := &HybridHandshakeResult{}
		fl := &clientFlight{ciphertext: clone(r.flight.ciphertext), x25519Pub: clone(r.flight.x25519Pub), tag: clone(r.flight.tag)}
		serr := serverComplete(r.share, fl, res)
		ssKEMServer, derr := r.share.kemDK.Decapsulate(r.flight.ciphertext)
		ssXServer, xerr := r.share.x25519.ECDH(r.clientXPriv.PublicKey())
		ok := serr == nil && res.ConfirmationOK && res.DecapsulationError == nil && derr == nil && xerr == nil &&
			bytes.Equal(sec[:], r.secret) && bytes.Equal(th[:], r.transcript) && bytes.Equal(tag, r.flight.tag) &&
			bytes.Equal(ssKEMServer, r.ssKEM) && bytes.Equal(ssXServer, r.ssX)
		if !ok {
			mismatches++
			t.Errorf("run %d: serr=%v confirmation=%v decap=%v derr=%v xerr=%v", i, serr, res.ConfirmationOK, res.DecapsulationError, derr, xerr)
		}
		rec := map[string]any{"i": i, "dk_seed": h(r.kemDKSeed), "ek": h(r.ek), "ct": h(r.flight.ciphertext),
			"server_priv": h(r.serverPriv), "server_pub": h(r.serverPub), "client_priv": h(r.clientPriv),
			"client_pub": h(r.flight.x25519Pub), "ss_x25519": h(r.ssX), "ss_mlkem_client": h(r.ssKEM),
			"ss_mlkem_server": h(ssKEMServer), "secret": h(r.secret), "transcript": h(r.transcript),
			"tag": h(r.flight.tag), "go_oracle_ok": ok}
		b, _ := json.Marshal(rec)
		fmt.Fprintln(f, string(b))
	}
	fmt.Printf("ORACLE go runs=%d mismatches=%d file=oracle.jsonl\n", n, mismatches)

	// The exported entry point, untampered, N times: every run must succeed and log one success decision.
	lg := &sliceLogger{}
	bad := 0
	for i := 0; i < n; i++ {
		res, err := RunHybridHandshake(lg, TamperNone)
		if err != nil || !res.ConfirmationOK || res.DecapsulationError != nil || res.Decision.NextAction != ActionSucceed {
			bad++
		}
	}
	ds := lg.all()
	succ := 0
	for _, d := range ds {
		if d.NextAction == ActionSucceed && d.FailureClass == "" && d.Stage == StageHandshake && d.Error == "" {
			succ++
		}
	}
	first, _ := json.Marshal(ds[0])
	fmt.Printf("ORACLE run_hybrid_handshake runs=%d failed=%d decisions=%d success_decisions=%d first=%s\n", n, bad, len(ds), succ, first)
	if bad != 0 || len(ds) != n || succ != n {
		t.Errorf("RunHybridHandshake untampered: failed=%d decisions=%d success=%d", bad, len(ds), succ)
	}
}

type edgeRow struct {
	ID       string         `json:"id"`
	Case     string         `json:"case"`
	Field    string         `json:"field"`
	Before   string         `json:"before"`
	After    string         `json:"after"`
	LenB     int            `json:"len_before"`
	LenA     int            `json:"len_after"`
	ShaB     string         `json:"sha256_before"`
	ShaA     string         `json:"sha256_after"`
	Extra    map[string]any `json:"extra,omitempty"`
	ErrType  string         `json:"err_type"`
	Err      string         `json:"err"`
	IsKCE    bool           `json:"is_key_confirmation_error"`
	DecapErr string         `json:"decapsulation_error"`
	ConfOK   bool           `json:"confirmation_ok"`
	Expect   string         `json:"expect"`
	Observed string         `json:"observed"`
	Match    bool           `json:"match"`
}

func outcome(err error, res *HybridHandshakeResult) string {
	switch {
	case err == nil && res.ConfirmationOK:
		return "ok"
	case IsKeyConfirmationError(err):
		return "key_confirmation"
	case res.DecapsulationError != nil:
		return "decapsulation"
	default:
		return "other_error"
	}
}

func emit(t *testing.T, row edgeRow, err error, res *HybridHandshakeResult) {
	row.ErrType = fmt.Sprintf("%T", err)
	if err != nil {
		row.Err = err.Error()
	}
	row.IsKCE = IsKeyConfirmationError(err)
	if res.DecapsulationError != nil {
		row.DecapErr = res.DecapsulationError.Error()
	}
	row.ConfOK = res.ConfirmationOK
	row.Observed = outcome(err, res)
	row.Match = row.Observed == row.Expect
	row.LenB, row.LenA = len(mustHex(row.Before)), len(mustHex(row.After))
	row.ShaB, row.ShaA = sum(mustHex(row.Before)), sum(mustHex(row.After))
	b, _ := json.Marshal(row)
	fmt.Printf("EDGE %s\n", b)
	if !row.Match {
		t.Errorf("%s: observed %s, expected %s", row.ID, row.Observed, row.Expect)
	}
}

func mustHex(s string) []byte { b, _ := hex.DecodeString(s); return b }

// runFlight hands a modified copy of an honest flight to the PR's serverComplete.
func runFlight(r *honestRun, mod func(*clientFlight)) (*clientFlight, error, *HybridHandshakeResult) {
	fl := &clientFlight{ciphertext: clone(r.flight.ciphertext), x25519Pub: clone(r.flight.x25519Pub), tag: clone(r.flight.tag)}
	mod(fl)
	res := &HybridHandshakeResult{}
	err := serverComplete(r.share, fl, res)
	return fl, err, res
}

func TestReviewEdges(t *testing.T) {
	type ec struct {
		id, desc, field, expect string
		mod                     func(*clientFlight, *honestRun)
	}
	other := honest(t)
	cases := []ec{
		{"E01", "untampered flight", "ciphertext", "ok", func(f *clientFlight, r *honestRun) {}},
		{"E02", "ct[0]^=0x01 (TamperMLKEMCiphertext site)", "ciphertext", "key_confirmation", func(f *clientFlight, r *honestRun) { f.ciphertext[0] ^= 0x01 }},
		{"E03", "ct[1087]^=0x80 (last byte)", "ciphertext", "key_confirmation", func(f *clientFlight, r *honestRun) { f.ciphertext[1087] ^= 0x80 }},
		{"E04", "ct[:10] (TruncateCiphertext site)", "ciphertext", "decapsulation", func(f *clientFlight, r *honestRun) { f.ciphertext = f.ciphertext[:10] }},
		{"E05", "ct[:1087]", "ciphertext", "decapsulation", func(f *clientFlight, r *honestRun) { f.ciphertext = f.ciphertext[:1087] }},
		{"E06", "ct+0x00 (1089 bytes)", "ciphertext", "decapsulation", func(f *clientFlight, r *honestRun) { f.ciphertext = append(f.ciphertext, 0) }},
		{"E07", "ct empty", "ciphertext", "decapsulation", func(f *clientFlight, r *honestRun) { f.ciphertext = []byte{} }},
		{"E08", "ct replaced by another run's well-formed ct", "ciphertext", "key_confirmation", func(f *clientFlight, r *honestRun) { f.ciphertext = clone(other.flight.ciphertext) }},
		{"E09", "client_pub[0]^=0x01 (TamperX25519PublicKey site)", "x25519Pub", "key_confirmation", func(f *clientFlight, r *honestRun) { f.x25519Pub[0] ^= 0x01 }},
		{"E10", "client_pub[31]^=0x80 (bit X25519 ignores)", "x25519Pub", "key_confirmation", func(f *clientFlight, r *honestRun) { f.x25519Pub[31] ^= 0x80 }},
		{"E11", "client_pub all-zero (low-order point)", "x25519Pub", "other_error", func(f *clientFlight, r *honestRun) { f.x25519Pub = make([]byte, 32) }},
		{"E12", "client_pub u=1 (low-order point)", "x25519Pub", "other_error", func(f *clientFlight, r *honestRun) { f.x25519Pub = append([]byte{1}, make([]byte, 31)...) }},
		{"E13", "client_pub 31 bytes", "x25519Pub", "other_error", func(f *clientFlight, r *honestRun) { f.x25519Pub = f.x25519Pub[:31] }},
		{"E14", "tag[0]^=0x01 (TamperConfirmationTag site)", "tag", "key_confirmation", func(f *clientFlight, r *honestRun) { f.tag[0] ^= 0x01 }},
		{"E15", "tag empty", "tag", "key_confirmation", func(f *clientFlight, r *honestRun) { f.tag = []byte{} }},
		{"E16", "tag+0x00 (33 bytes)", "tag", "key_confirmation", func(f *clientFlight, r *honestRun) { f.tag = append(f.tag, 0) }},
		{"E17", "tag[:16] (truncated prefix)", "tag", "key_confirmation", func(f *clientFlight, r *honestRun) { f.tag = f.tag[:16] }},
	}
	for _, c := range cases {
		r := honest(t)
		var before []byte
		switch c.field {
		case "ciphertext":
			before = clone(r.flight.ciphertext)
		case "x25519Pub":
			before = clone(r.flight.x25519Pub)
		case "tag":
			before = clone(r.flight.tag)
		}
		fl, err, res := runFlight(r, func(f *clientFlight) { c.mod(f, r) })
		var after []byte
		switch c.field {
		case "ciphertext":
			after = fl.ciphertext
		case "x25519Pub":
			after = fl.x25519Pub
		case "tag":
			after = fl.tag
		}
		extra := map[string]any{}
		switch c.field {
		case "ciphertext":
			ssS, derr := r.share.kemDK.Decapsulate(after)
			extra["ss_mlkem_client"] = h(r.ssKEM)
			extra["ss_mlkem_server"] = h(ssS)
			extra["ss_mlkem_equal"] = derr == nil && bytes.Equal(ssS, r.ssKEM)
		case "x25519Pub":
			extra["ss_x25519_client"] = h(r.ssX)
			if pub, perr := ecdh.X25519().NewPublicKey(after); perr == nil {
				ssS, xerr := r.share.x25519.ECDH(pub)
				extra["ss_x25519_server"] = h(ssS)
				extra["ss_x25519_equal"] = xerr == nil && bytes.Equal(ssS, r.ssX)
				if xerr != nil {
					extra["ecdh_error"] = xerr.Error()
				}
			} else {
				extra["parse_error"] = perr.Error()
			}
		case "tag":
			extra["tag_expected"] = h(r.flight.tag)
		}
		emit(t, edgeRow{ID: c.id, Case: c.desc, Field: c.field, Before: h(before), After: h(after), Extra: extra, Expect: c.expect}, err, res)
	}

	// Classification events from the exported entry point, one per TamperMode.
	modes := []struct {
		name string
		m    TamperMode
	}{{"TamperNone", TamperNone}, {"TamperMLKEMCiphertext", TamperMLKEMCiphertext}, {"TamperX25519PublicKey", TamperX25519PublicKey},
		{"TamperConfirmationTag", TamperConfirmationTag}, {"TruncateCiphertext", TruncateCiphertext}, {"TamperMode(99)", TamperMode(99)}}
	for i, md := range modes {
		lg := &sliceLogger{}
		res, err := RunHybridHandshake(lg, md.m)
		ds := lg.all()
		evs := make([]json.RawMessage, 0, len(ds))
		for _, d := range ds {
			b, _ := json.Marshal(d)
			evs = append(evs, b)
		}
		row := map[string]any{"id": fmt.Sprintf("C%02d", i+1), "mode": md.name, "outcome": outcome(err, res),
			"decapsulation_error": fmt.Sprint(res.DecapsulationError), "confirmation_ok": res.ConfirmationOK,
			"err": fmt.Sprint(err), "logged_events": len(ds), "events": evs}
		b, _ := json.Marshal(row)
		fmt.Printf("CLASS %s\n", b)
	}

	// A nil logger must not panic and must still return the decision on the result.
	res, err := RunHybridHandshake(nil, TamperMLKEMCiphertext)
	b, _ := json.Marshal(res.Decision)
	fmt.Printf("CLASS {\"id\":\"C07\",\"mode\":\"TamperMLKEMCiphertext logger=nil\",\"outcome\":%q,\"decision\":%s}\n", outcome(err, res), b)
}
