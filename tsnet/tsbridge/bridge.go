// tsbridge: 内置 Tailscale（tsnet userspace，不装 VPN 配置）
// 电脑端 sidecar 和手机端 gomobile 共用。
package tsbridge

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"strings"
	"sync"
	"time"

	"tailscale.com/tsnet"
)

var (
	mu       sync.Mutex
	srv      *tsnet.Server
	proxyLn  net.Listener
	proxyFor string
	loginURL string
	lastLoginTry time.Time
)

type Peer struct {
	Name   string `json:"name"`
	IP     string `json:"ip"`
	Online bool   `json:"online"`
}
type Status struct {
	State    string `json:"state"`
	LoginURL string `json:"login_url"`
	SelfIP   string `json:"self_ip"`
	Hostname string `json:"hostname"`
	Peers    []Peer `json:"peers"`
	Error    string `json:"error,omitempty"`
}

func Start(stateDir, hostname string) string {
	mu.Lock()
	defer mu.Unlock()
	if srv != nil {
		return statusJSONLocked()
	}
	srv = &tsnet.Server{Hostname: hostname, Dir: stateDir,
		UserLogf: func(format string, args ...any) {
			msg := fmt.Sprintf(format, args...)
			if i := strings.Index(msg, "https://login.tailscale.com/"); i >= 0 {
				loginURL = strings.Fields(msg[i:])[0]
			}
		}}
	if err := srv.Start(); err != nil {
		e := err.Error()
		srv = nil
		b, _ := json.Marshal(Status{State: "error", Error: e})
		return string(b)
	}
	return statusJSONLocked()
}

func StatusJSON() string {
	mu.Lock()
	defer mu.Unlock()
	return statusJSONLocked()
}

func statusJSONLocked() string {
	if srv == nil {
		b, _ := json.Marshal(Status{State: "stopped"})
		return string(b)
	}
	lc, err := srv.LocalClient()
	if err != nil {
		b, _ := json.Marshal(Status{State: "error", Error: err.Error()})
		return string(b)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	st, err := lc.Status(ctx)
	if err != nil {
		b, _ := json.Marshal(Status{State: "error", Error: err.Error()})
		return string(b)
	}
	if st.BackendState == "NeedsLogin" && st.AuthURL == "" && time.Since(lastLoginTry) > 30*time.Second {
		lastLoginTry = time.Now()
		_ = lc.StartLoginInteractive(ctx)
		if st2, err := lc.Status(ctx); err == nil {
			st = st2
		}
	}
	out := Status{State: st.BackendState, LoginURL: st.AuthURL, Peers: []Peer{}}
	if out.LoginURL == "" {
		out.LoginURL = loginURL
	}
	if st.Self != nil {
		out.Hostname = strings.TrimSuffix(st.Self.DNSName, ".")
		if len(st.Self.TailscaleIPs) > 0 {
			out.SelfIP = st.Self.TailscaleIPs[0].String()
		}
	}
	for _, p := range st.Peer {
		ip := ""
		if len(p.TailscaleIPs) > 0 {
			ip = p.TailscaleIPs[0].String()
		}
		out.Peers = append(out.Peers, Peer{
			Name: strings.TrimSuffix(p.DNSName, "."), IP: ip, Online: p.Online})
	}
	b, _ := json.Marshal(out)
	return string(b)
}

// ListenAndProxy 电脑端：在 tailnet 上监听 port，转发到本机中枢
func ListenAndProxy(port int, localAddr string) string {
	mu.Lock()
	s := srv
	mu.Unlock()
	if s == nil {
		return "not started"
	}
	ln, err := s.Listen("tcp", fmt.Sprintf(":%d", port))
	if err != nil {
		return err.Error()
	}
	go acceptLoop(ln, func() (net.Conn, error) {
		return net.DialTimeout("tcp", localAddr, 5*time.Second)
	})
	return "ok"
}

// StartProxy 手机端：本机 127.0.0.1:localPort 转发到 tailnet 里名为 peerPrefix 开头的设备:8765
func StartProxy(peerPrefix string, localPort int) string {
	mu.Lock()
	defer mu.Unlock()
	if srv == nil {
		return "not started"
	}
	if proxyLn != nil && proxyFor == peerPrefix {
		return "ok"
	}
	if proxyLn != nil {
		proxyLn.Close()
		proxyLn = nil
	}
	ln, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", localPort))
	if err != nil {
		return err.Error()
	}
	proxyLn = ln
	proxyFor = peerPrefix
	s := srv
	go acceptLoop(ln, func() (net.Conn, error) {
		ip := findPeerIP(s, peerPrefix)
		if ip == "" {
			return nil, fmt.Errorf("peer %s not found", peerPrefix)
		}
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		return s.Dial(ctx, "tcp", net.JoinHostPort(ip, "8765"))
	})
	return "ok"
}

func findPeerIP(s *tsnet.Server, prefix string) string {
	lc, err := s.LocalClient()
	if err != nil {
		return ""
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	st, err := lc.Status(ctx)
	if err != nil {
		return ""
	}
	best := ""
	for _, p := range st.Peer {
		name := strings.TrimSuffix(p.DNSName, ".")
		host := strings.Split(name, ".")[0]
		if host == prefix || strings.HasPrefix(host, prefix+"-") {
			if len(p.TailscaleIPs) > 0 {
				if p.Online {
					return p.TailscaleIPs[0].String()
				}
				best = p.TailscaleIPs[0].String()
			}
		}
	}
	return best
}

func acceptLoop(ln net.Listener, dial func() (net.Conn, error)) {
	for {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		go func(c net.Conn) {
			defer c.Close()
			up, err := dial()
			if err != nil {
				return
			}
			defer up.Close()
			go io.Copy(up, c)
			io.Copy(c, up)
		}(c)
	}
}

func Stop() {
	mu.Lock()
	defer mu.Unlock()
	if proxyLn != nil {
		proxyLn.Close()
		proxyLn = nil
	}
	if srv != nil {
		srv.Close()
		srv = nil
	}
}
