// Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: MIT-0
// Client example (Go stdlib, net/http over a unix socket): read secret <name> from keyd, print only
// sha256 + length. Must run inside an app-<app>.service unit (keyd refuses other callers).
// Usage: go run client.go [name]   (default $SECRET, then $APP)
package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"time"
)

func main() {
	name := os.Getenv("SECRET")
	if name == "" {
		name = os.Getenv("APP")
	}
	if len(os.Args) > 1 {
		name = os.Args[1]
	}
	if name == "" {
		fmt.Fprintln(os.Stderr, "usage: client <secret-name> (or set SECRET / APP)")
		os.Exit(2)
	}
	sock := os.Getenv("KEYD_SOCKET")
	if sock == "" {
		sock = "/run/keyd/sock/keyd.sock"
	}
	client := &http.Client{
		Timeout: 60 * time.Second,
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				var d net.Dialer
				return d.DialContext(ctx, "unix", sock)
			},
		},
	}
	resp, err := client.Get("http://localhost/v1/secrets/" + name)
	if err != nil {
		fmt.Fprintln(os.Stderr, "request failed:", err)
		os.Exit(1)
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		fmt.Fprintln(os.Stderr, "read failed:", err)
		os.Exit(1)
	}
	out := map[string]any{"secret": name, "status": resp.StatusCode}
	if resp.StatusCode == http.StatusOK {
		sum := sha256.Sum256(body)
		out["sha256"] = hex.EncodeToString(sum[:])
		out["len"] = len(body)
	} else {
		var e map[string]any
		if json.Unmarshal(body, &e) != nil {
			e = map[string]any{"reason": "unparsable-error-body", "detail": fmt.Sprintf("%d bytes", len(body))}
		}
		out["error"] = e
	}
	line, _ := json.Marshal(out)
	fmt.Println(string(line))
	if resp.StatusCode != http.StatusOK {
		os.Exit(1)
	}
}
