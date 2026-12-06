package auth

import (
	"net"
	"net/http"
	"strings"
)

const bearerPrefix = "Bearer "

// Gate — проверка источника и токена перед обработчиком MCP.
type Gate struct {
	ACL   ACL
	Token Token
}

// Wrap возвращает middleware. Unix-сокет (RemoteAddr «@» или пустой) не имеет
// IP: источник там ограничивают права на файл сокета. Токен, если задан,
// проверяется и для сокета, и для TCP.
func (g Gate) Wrap(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		isUnix := false
		if addr, ok := r.Context().Value(http.LocalAddrContextKey).(net.Addr); ok && addr != nil && addr.Network() == "unix" {
			isUnix = true
		}
		if !isUnix {
			if ip, ok := IPFromRemoteAddr(r.RemoteAddr); ok {
				if !g.ACL.Allow(ip) {
					http.Error(w, "forbidden\n", http.StatusForbidden)
					return
				}
			} else if !unixPeer(r.RemoteAddr) {
				http.Error(w, "forbidden\n", http.StatusForbidden)
				return
			}
		}
		if g.Token.Enabled() && !g.Token.Equal(bearer(r.Header.Get("Authorization"))) {
			w.Header().Set("WWW-Authenticate", `Bearer realm="mosdns-mcp"`)
			http.Error(w, "unauthorized\n", http.StatusUnauthorized)
			return
		}
		next.ServeHTTP(w, r)
	})
}

func bearer(header string) string {
	if len(header) < len(bearerPrefix) || !strings.EqualFold(header[:len(bearerPrefix)], bearerPrefix) {
		return ""
	}
	return strings.TrimSpace(header[len(bearerPrefix):])
}

func unixPeer(remote string) bool {
	if remote == "" || remote == "@" {
		return true
	}
	// Некоторые клиенты кладут в RemoteAddr путь сокета.
	return strings.HasPrefix(remote, "/") && !strings.Contains(remote, " ") && net.ParseIP(remote) == nil && !strings.Contains(remote, ":")
}
