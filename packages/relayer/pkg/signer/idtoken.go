package signer

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"
)

// idTokenRefreshMargin is how long before its expiry a cached ID token is replaced.
const idTokenRefreshMargin = 5 * time.Minute

// idTokenSource fetches a Google ID token for one audience from the instance metadata server and
// reuses it until it comes within idTokenRefreshMargin of expiring. The token is a credential, so
// it never appears in a log line or an error.
type idTokenSource struct {
	url    string
	client *http.Client

	mu     sync.Mutex
	token  string
	expiry time.Time
}

func newIDTokenSource(audience string) *idTokenSource {
	// GCE_METADATA_HOST is the variable Google's own client libraries honour for this.
	host := os.Getenv("GCE_METADATA_HOST")
	if host == "" {
		host = "metadata.google.internal"
	}

	return &idTokenSource{
		url: fmt.Sprintf(
			"http://%s/computeMetadata/v1/instance/service-accounts/default/identity?audience=%s&format=full",
			host,
			url.QueryEscape(audience),
		),
		// The JSON-RPC client gives the auth hook no context, so this bounds the fetch instead.
		client: &http.Client{Timeout: 10 * time.Second},
	}
}

// authorize is the rpc.HTTPAuth hook: it runs before every request to the remote signer.
func (s *idTokenSource) authorize(h http.Header) error {
	token, err := s.get()
	if err != nil {
		return err
	}

	h.Set("Authorization", "Bearer "+token)

	return nil
}

func (s *idTokenSource) get() (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	if time.Until(s.expiry) > idTokenRefreshMargin {
		return s.token, nil
	}

	req, err := http.NewRequest(http.MethodGet, s.url, nil)
	if err != nil {
		return "", err
	}

	req.Header.Set("Metadata-Flavor", "Google")

	resp, err := s.client.Do(req)
	if err != nil {
		return "", fmt.Errorf("fetch ID token: %w", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("fetch ID token: metadata server answered %s", resp.Status)
	}

	body, err := io.ReadAll(io.LimitReader(resp.Body, 1<<16))
	if err != nil {
		return "", fmt.Errorf("read ID token: %w", err)
	}

	token := strings.TrimSpace(string(body))

	expiry, err := jwtExpiry(token)
	if err != nil {
		return "", err
	}

	s.token, s.expiry = token, expiry

	return token, nil
}

// jwtExpiry reads the exp claim of a JWT. The signature is not checked: the remote signer does that.
func jwtExpiry(token string) (time.Time, error) {
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		return time.Time{}, errors.New("ID token is not a JWT")
	}

	payload, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(parts[1], "="))
	if err != nil {
		return time.Time{}, fmt.Errorf("decode ID token payload: %w", err)
	}

	var claims struct {
		Exp int64 `json:"exp"`
	}

	if err := json.Unmarshal(payload, &claims); err != nil {
		return time.Time{}, fmt.Errorf("decode ID token claims: %w", err)
	}

	if claims.Exp == 0 {
		return time.Time{}, errors.New("ID token has no exp claim")
	}

	return time.Unix(claims.Exp, 0), nil
}
