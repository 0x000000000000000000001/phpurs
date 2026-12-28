// Fallback stubs for Phpurs.Build.DaemonHost on the optional Go native host.
package Phpurs_Build_DaemonHost

import "os"

type DaemonServer struct{}
type DaemonConn struct{}
type DaemonLatch struct{}

type StartResult struct {
	AlreadyRunning bool
	Message        string
	Ok             bool
}

type StopResult struct {
	Message    string
	Ok         bool
	WasRunning bool
}

type StatusResult struct {
	Message string
	Running bool
}

type ClientBuildResult struct {
	ExitCode int
	Fallback bool
}

type BindServerResult struct {
	Error  string
	Ok     bool
	Server *DaemonServer
}

type DaemonReq struct {
	Args []string
	Conn *DaemonConn
	Cwd  string
	Kind string
}

type CaptureResult struct {
	ExitCode int
	Stderr   string
	Stdout   string
}

type LatchResult struct {
	Error string
	Ok    bool
}

const IsDaemonSupported = false

func DaemonEnvEnabled() bool { return false }

func IsInteractiveStderr() bool { return false }

func ExitProcessArena() {}

func CurrentWorkingDir() string {
	dir, err := os.Getwd()
	if err != nil {
		return "."
	}
	return dir
}

func DefaultSocketPath() string { return "/tmp/phpurs-daemon.sock" }

func DaemonStart(_ string) StartResult {
	return StartResult{
		Ok:      false,
		Message: "phpurs daemon requires the Rust phpurs-native binary",
	}
}

func DaemonStop(_ string) StopResult {
	return StopResult{
		Ok:      false,
		Message: "phpurs daemon requires the Rust phpurs-native binary",
	}
}

func DaemonStatus(_ string) StatusResult {
	return StatusResult{
		Running: false,
		Message: "phpurs daemon requires the Rust phpurs-native binary",
	}
}

func DaemonClientBuild(_ string, _ []string) ClientBuildResult {
	return ClientBuildResult{Fallback: true, ExitCode: 0}
}

func DaemonBind(_ string) BindServerResult {
	return BindServerResult{
		Ok:     false,
		Error:  "phpurs daemon requires the Rust phpurs-native binary",
		Server: &DaemonServer{},
	}
}

func DaemonAccept(_ *DaemonServer) DaemonReq {
	return DaemonReq{Kind: "eof", Args: []string{}, Conn: &DaemonConn{}}
}

func DaemonReplyStatus(_ *DaemonConn, _ *DaemonServer, _ int) {}
func DaemonReplyStop(_ *DaemonConn)                           {}
func DaemonReplyBuild(_ *DaemonConn, _ int, _ string, _ string) {
}
func DaemonCloseServer(_ *DaemonServer) {}

func RunCapturedInDirImpl(_ string, action func(struct{}) func() int) CaptureResult {
	return CaptureResult{ExitCode: action(struct{}{})()}
}

func RunDetachedImpl(action func(struct{}) func()) {
	action(struct{}{})()
}

func NewLatch() *DaemonLatch { return &DaemonLatch{} }

func SignalLatch(_ *DaemonLatch, _ bool, _ string) {}

func WaitLatch(_ *DaemonLatch) LatchResult { return LatchResult{Ok: true} }

func ExitWithCode(code int) { os.Exit(code) }
