package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"slices"
	"sync"
)

var mcpStdioProtocolVersions = []string{"2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"}

type mcpStdioServerConfig struct {
	serverName   string
	serverTitle  string
	instructions string
	maxLineBytes int
	tools        any
	validTool    func(string) bool
	call         func(ctx context.Context, callID, tool string, args json.RawMessage) (text string, isError bool)
	// callConfirm, when set, runs in place of call and receives emit, which
	// atomically checks cancellation and writes the JSON-RPC response once.
	callConfirm func(ctx context.Context, callID, tool string, args json.RawMessage, emit func(text string, isError bool) bool) (text string, isError bool)
}

type mcpActiveCall struct {
	cancel    context.CancelFunc
	cancelled bool
}

// runMcpStdioServer speaks MCP over newline-delimited JSON-RPC until its input
// closes. Tool calls run concurrently and respect notifications/cancelled.
func runMcpStdioServer(in io.Reader, out io.Writer, cfg mcpStdioServerConfig) error {
	var writeMu sync.Mutex
	write := func(id json.RawMessage, key string, value any) {
		data, err := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": id, key: value})
		if err != nil {
			return
		}
		writeMu.Lock()
		defer writeMu.Unlock()
		_, _ = out.Write(append(data, '\n'))
	}
	fail := func(id json.RawMessage, code int, message string) {
		write(id, "error", map[string]any{"code": code, "message": message})
	}

	var callsMu sync.Mutex
	calls := map[string][]*mcpActiveCall{}
	removeCallLocked := func(key string, target *mcpActiveCall) {
		entries := calls[key]
		for i, entry := range entries {
			if entry == target {
				entries = slices.Delete(entries, i, i+1)
				if len(entries) == 0 {
					delete(calls, key)
				} else {
					calls[key] = entries
				}
				return
			}
		}
	}
	var running sync.WaitGroup
	defer func() {
		// Cancel only calls that have not committed to writing a response so an
		// in-progress stdout write cannot race a fallback wake on EOF shutdown.
		callsMu.Lock()
		for key, entries := range calls {
			for _, entry := range entries {
				entry.cancelled = true
				entry.cancel()
			}
			delete(calls, key)
		}
		callsMu.Unlock()
		running.Wait()
	}()

	reader := bufio.NewReaderSize(in, 64*1024)
	for {
		line, err := readMcpStdioLine(reader, cfg.maxLineBytes)
		if err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return err
		}
		if len(bytes.TrimSpace(line)) == 0 {
			continue
		}
		var message struct {
			ID     json.RawMessage `json:"id"`
			Method string          `json:"method"`
			Params json.RawMessage `json:"params"`
		}
		if json.Unmarshal(line, &message) != nil {
			fail(json.RawMessage(`null`), -32700, "parse error")
			continue
		}
		hasID := len(message.ID) > 0 && string(message.ID) != "null"
		switch message.Method {
		case "initialize":
			var params struct {
				ProtocolVersion string `json:"protocolVersion"`
			}
			_ = json.Unmarshal(message.Params, &params)
			version := mcpStdioProtocolVersions[0]
			if slices.Contains(mcpStdioProtocolVersions, params.ProtocolVersion) {
				version = params.ProtocolVersion
			}
			write(message.ID, "result", map[string]any{
				"protocolVersion": version,
				"capabilities":    map[string]any{"tools": map[string]any{}},
				"serverInfo": map[string]any{
					"name":    cfg.serverName,
					"title":   cfg.serverTitle,
					"version": monkeyMuxVersion,
				},
				"instructions": cfg.instructions,
			})
		case "notifications/initialized":
			// Standard MCP client ready notification; no reply.
		case "ping":
			if hasID {
				write(message.ID, "result", map[string]any{})
			}
		case "tools/list":
			if hasID {
				write(message.ID, "result", map[string]any{"tools": cfg.tools})
			}
		case "tools/call":
			var params struct {
				Name      string          `json:"name"`
				Arguments json.RawMessage `json:"arguments"`
			}
			if json.Unmarshal(message.Params, &params) != nil || !cfg.validTool(params.Name) {
				if hasID {
					fail(message.ID, -32602, "unknown tool")
				}
				continue
			}
			if !hasID {
				continue
			}
			key := string(message.ID)
			callCtx, cancel := context.WithCancel(context.Background())
			entry := &mcpActiveCall{cancel: cancel}
			callsMu.Lock()
			calls[key] = append(calls[key], entry)
			callsMu.Unlock()
			running.Add(1)
			go func() {
				defer running.Done()
				defer func() {
					callsMu.Lock()
					removeCallLocked(key, entry)
					callsMu.Unlock()
					cancel()
				}()
				var emitOnce sync.Once
				emitted := false
				emit := func(text string, isError bool) bool {
					wrote := false
					emitOnce.Do(func() {
						emitted = true
						data, err := json.Marshal(map[string]any{
							"jsonrpc": "2.0",
							"id":      message.ID,
							"result": map[string]any{
								"content": []map[string]any{{"type": "text", "text": text}},
								"isError": isError,
							},
						})
						if err != nil {
							return
						}
						// Acquire writeMu before checking cancellation so a
						// request waiting on a blocked stdout stays cancellable.
						// Removing entry before out.Write also stops EOF
						// shutdown or a late cancellation from racing an
						// in-progress write and triggering a duplicate wake.
						writeMu.Lock()
						defer writeMu.Unlock()
						callsMu.Lock()
						cancelled := entry.cancelled || callCtx.Err() != nil
						if !cancelled {
							removeCallLocked(key, entry)
						}
						callsMu.Unlock()
						if cancelled {
							return
						}
						_, err = out.Write(append(data, '\n'))
						wrote = err == nil
					})
					return wrote
				}
				var text string
				var isError bool
				if cfg.callConfirm != nil {
					text, isError = cfg.callConfirm(callCtx, key, params.Name, params.Arguments, emit)
				} else {
					text, isError = cfg.call(callCtx, key, params.Name, params.Arguments)
				}
				if !emitted {
					emit(text, isError)
				}
			}()
		case "notifications/cancelled":
			var params struct {
				RequestID json.RawMessage `json:"requestId"`
			}
			if json.Unmarshal(message.Params, &params) == nil {
				callsMu.Lock()
				key := string(params.RequestID)
				if entries := calls[key]; len(entries) > 0 {
					delete(calls, key)
					for _, entry := range entries {
						entry.cancelled = true
						entry.cancel()
					}
				}
				callsMu.Unlock()
			}
		default:
			if hasID {
				fail(message.ID, -32601, "method not found")
			}
		}
	}
}

func readMcpStdioLine(reader *bufio.Reader, maxBytes int) ([]byte, error) {
	var line []byte
	for {
		chunk, err := reader.ReadSlice('\n')
		line = append(line, chunk...)
		if len(line) > maxBytes {
			return nil, errors.New("MCP message exceeds limit")
		}
		if err == nil {
			return line, nil
		}
		if errors.Is(err, bufio.ErrBufferFull) {
			continue
		}
		if errors.Is(err, io.EOF) && len(line) > 0 {
			return line, nil
		}
		return nil, err
	}
}
