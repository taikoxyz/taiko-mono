package remotesigner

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

const (
	defaultMetadataHost = "metadata.google.internal"
	// idTokenRefreshWindow is how close to its expiry a cached ID token gets replaced.
	idTokenRefreshWindow = 5 * time.Minute
)

// idTokenSource fetches Google ID tokens for one audience from the GCE metadata server and caches
// each one until it is within idTokenRefreshWindow of its expiry. Tokens never appear in errors.
type idTokenSource struct {
	url    string
	client *http.Client

	mu     sync.Mutex
	token  string
	expiry time.Time
}

func newIDTokenSource(audience string) *idTokenSource {
	host := os.Getenv("GCE_METADATA_HOST")
	if host == "" {
		host = defaultMetadataHost
	}
	return &idTokenSource{
		url: fmt.Sprintf(
			"http://%s/computeMetadata/v1/instance/service-accounts/default/identity?audience=%s&format=full",
			host,
			url.QueryEscape(audience),
		),
		client: &http.Client{Timeout: 10 * time.Second},
	}
}

// setAuthHeader implements rpc.HTTPAuth.
func (s *idTokenSource) setAuthHeader(h http.Header) error {
	s.mu.Lock()
	defer s.mu.Unlock()

	if time.Until(s.expiry) < idTokenRefreshWindow {
		if err := s.refresh(); err != nil {
			return err
		}
	}
	h.Set("Authorization", "Bearer "+s.token)
	return nil
}

func (s *idTokenSource) refresh() error {
	req, err := http.NewRequest(http.MethodGet, s.url, nil)
	if err != nil {
		return err
	}
	req.Header.Set("Metadata-Flavor", "Google")
	res, err := s.client.Do(req)
	if err != nil {
		return fmt.Errorf("fetch ID token: %w", err)
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return fmt.Errorf("fetch ID token: metadata server returned %s", res.Status)
	}
	body, err := io.ReadAll(io.LimitReader(res.Body, 64<<10))
	if err != nil {
		return fmt.Errorf("read ID token: %w", err)
	}
	token := strings.TrimSpace(string(body))
	expiry, err := jwtExpiry(token)
	if err != nil {
		return err
	}
	s.token, s.expiry = token, expiry
	return nil
}

// jwtExpiry reads the exp claim of a JWT. It does not verify the signature; the remote signer does.
func jwtExpiry(token string) (time.Time, error) {
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		return time.Time{}, errors.New("ID token is not a JWT")
	}
	payload, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return time.Time{}, fmt.Errorf("decode ID token payload: %w", err)
	}
	var claims struct {
		Exp int64 `json:"exp"`
	}
	if err := json.Unmarshal(payload, &claims); err != nil {
		return time.Time{}, fmt.Errorf("parse ID token payload: %w", err)
	}
	if claims.Exp == 0 {
		return time.Time{}, errors.New("ID token has no exp claim")
	}
	return time.Unix(claims.Exp, 0), nil
}
