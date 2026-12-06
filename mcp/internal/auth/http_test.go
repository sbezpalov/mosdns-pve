package auth

import (
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestGate(t *testing.T) {
	acl, err := ParseACL(DefaultACL)
	if err != nil {
		t.Fatal(err)
	}
	token, err := FromString("placeholder-token")
	if err != nil {
		t.Fatal(err)
	}
	gate := Gate{ACL: acl, Token: token}
	next := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	})
	handler := gate.Wrap(next)

	cases := []struct {
		name   string
		remote string
		header string
		want   int
	}{
		{name: "loopback and token", remote: "127.0.0.1:10", header: "Bearer placeholder-token", want: http.StatusNoContent},
		{name: "ipv6 loopback", remote: "[::1]:10", header: "Bearer placeholder-token", want: http.StatusNoContent},
		{name: "wrong token", remote: "127.0.0.1:10", header: "Bearer other-token", want: http.StatusUnauthorized},
		{name: "short token", remote: "127.0.0.1:10", header: "Bearer placeholder", want: http.StatusUnauthorized},
		{name: "missing token", remote: "127.0.0.1:10", header: "", want: http.StatusUnauthorized},
		{name: "basic auth", remote: "127.0.0.1:10", header: "Basic aaa", want: http.StatusUnauthorized},
		{name: "lan address", remote: "10.10.10.53:10", header: "Bearer placeholder-token", want: http.StatusForbidden},
		{name: "unix socket", remote: "@", header: "Bearer placeholder-token", want: http.StatusNoContent},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			req := httptest.NewRequest(http.MethodPost, "/mcp", nil)
			req.RemoteAddr = tc.remote
			if tc.header != "" {
				req.Header.Set("Authorization", tc.header)
			}
			rec := httptest.NewRecorder()
			handler.ServeHTTP(rec, req)
			if rec.Code != tc.want {
				t.Fatalf("код %d, ожидался %d, тело %q", rec.Code, tc.want, rec.Body.String())
			}
		})
	}
}

func TestGateOptionalToken(t *testing.T) {
	acl, err := ParseACL("10.10.10.10/32")
	if err != nil {
		t.Fatal(err)
	}
	handler := Gate{ACL: acl}.Wrap(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	req := httptest.NewRequest(http.MethodPost, "/mcp", nil)
	req.RemoteAddr = "10.10.10.10:9"
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusNoContent {
		t.Fatalf("без токена loopback-ACL не обязателен, код %d", rec.Code)
	}
}
