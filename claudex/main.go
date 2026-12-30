//go:build windows

// Launch the installed Codex in a native Windows pseudoconsole. No clipboard
// access, keyboard hooks, transcript logging, or modification of Codex files.
package main

import (
	"bytes"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"time"
	"unsafe"

	w "golang.org/x/sys/windows"
)

// Codex uses its own horizontal input borders and gray user messages when
// OSC 10/11 palette queries receive no answer. Match only those exact queries.
// Retain partial sequences across reads, including split UTF-8 characters.
var probes = [][]byte{[]byte("\x1b]10;?\x1b\\"), []byte("\x1b]11;?\x1b\\"), []byte("\x1b]10;?\x07"), []byte("\x1b]11;?\x07")}

func relay(dst io.Writer, src io.Reader) error {
	in := make([]byte, 32768)
	buf := make([]byte, 0, len(in)+10)
	for {
		n, err := src.Read(in)
		buf = append(buf, in[:n]...)
		i, j := 0, 0
	scan:
		for i < len(buf) {
			if buf[i] == 27 {
				for _, q := range probes {
					if bytes.HasPrefix(buf[i:], q) {
						i += len(q)
						continue scan
					}
					if err == nil && bytes.HasPrefix(q, buf[i:]) {
						break scan
					}
				}
			}
			buf[j] = buf[i]
			i++
			j++
		}
		if j > 0 {
			if _, e := dst.Write(buf[:j]); e != nil {
				return e
			}
		}
		buf = append(buf[:0], buf[i:]...)
		if err != nil {
			if err == io.EOF {
				return nil
			}
			return err
		}
	}
}

func dimensions() (w.Coord, error) {
	var b w.ConsoleScreenBufferInfo
	err := w.GetConsoleScreenBufferInfo(w.Stdout, &b)
	return w.Coord{X: b.Window.Right - b.Window.Left + 1, Y: b.Window.Bottom - b.Window.Top + 1}, err
}

func run() (uint32, error) {
	size, err := dimensions()
	if err != nil {
		return 1, err
	}
	var oldIn, oldOut uint32
	if err = w.GetConsoleMode(w.Stdin, &oldIn); err != nil {
		return 1, err
	}
	if err = w.GetConsoleMode(w.Stdout, &oldOut); err != nil {
		return 1, err
	}
	cp, err := w.GetConsoleOutputCP()
	if err != nil {
		return 1, err
	}
	if err = w.SetConsoleOutputCP(65001); err != nil {
		return 1, err
	}
	defer w.SetConsoleOutputCP(cp)
	if err = w.SetConsoleMode(w.Stdout, oldOut|w.ENABLE_VIRTUAL_TERMINAL_PROCESSING|w.ENABLE_PROCESSED_OUTPUT); err != nil {
		return 1, err
	}
	defer w.SetConsoleMode(w.Stdout, oldOut)
	if err = w.SetConsoleMode(w.Stdin, w.ENABLE_VIRTUAL_TERMINAL_INPUT|w.ENABLE_EXTENDED_FLAGS); err != nil {
		return 1, err
	}
	defer w.SetConsoleMode(w.Stdin, oldIn)
	inR, inW, err := os.Pipe()
	if err != nil {
		return 1, err
	}
	defer inR.Close()
	defer inW.Close()
	outR, outW, err := os.Pipe()
	if err != nil {
		return 1, err
	}
	defer outR.Close()
	defer outW.Close()
	var h w.Handle
	if err = w.CreatePseudoConsole(size, w.Handle(inR.Fd()), w.Handle(outW.Fd()), 0, &h); err != nil {
		return 1, err
	}
	inR.Close()
	outW.Close()
	done := make(chan error, 1)
	go func() { done <- relay(os.Stdout, outR) }()
	defer func() {
		w.ClosePseudoConsole(h)
		select {
		case <-done:
		case <-time.After(1500 * time.Millisecond):
		}
	}()
	attrs, err := w.NewProcThreadAttributeList(1)
	if err != nil {
		return 1, err
	}
	defer attrs.Delete()
	// The pseudoconsole attribute takes the handle itself, unlike other attributes.
	if err = attrs.Update(w.PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, *(*unsafe.Pointer)(unsafe.Pointer(&h)), unsafe.Sizeof(h)); err != nil {
		return 1, err
	}
	si := w.StartupInfoEx{ProcThreadAttributeList: attrs.List()}
	si.Cb = uint32(unsafe.Sizeof(si))
	// WinGet provides a portable alias. The standalone installer uses a
	// per-user junction which may be absent after a /XJ migration.
	exe, err := exec.LookPath("codex.exe")
	if err != nil {
		exe = filepath.Join(os.Getenv("LOCALAPPDATA"), "Programs", "OpenAI", "Codex", "bin", "codex.exe")
		if _, err = os.Stat(exe); err != nil {
			return 1, err
		}
	}
	app := w.StringToUTF16Ptr(exe)
	cmd := w.StringToUTF16Ptr(w.ComposeCommandLine(append([]string{exe}, os.Args[1:]...)))
	os.Setenv("COLORTERM", "truecolor")
	if os.Getenv("TERM") == "dumb" || os.Getenv("TERM") == "" {
		os.Setenv("TERM", "xterm-256color")
	}
	os.Unsetenv("NO_COLOR")
	os.Unsetenv("FORCE_COLOR")
	var pi w.ProcessInformation
	if err = w.CreateProcess(app, cmd, nil, nil, false, w.EXTENDED_STARTUPINFO_PRESENT, nil, nil, &si.StartupInfo, &pi); err != nil {
		return 1, err
	}
	w.CloseHandle(pi.Thread)
	defer w.CloseHandle(pi.Process)
	go func() { _, _ = io.Copy(inW, os.Stdin); inW.Close() }()
	for {
		status, e := w.WaitForSingleObject(pi.Process, 120)
		if e != nil {
			return 1, e
		}
		if status == w.WAIT_OBJECT_0 {
			break
		}
		if next, e := dimensions(); e == nil && next != size && next.X > 0 && next.Y > 0 {
			if w.ResizePseudoConsole(h, next) == nil {
				size = next
			}
		}
	}
	var code uint32
	err = w.GetExitCodeProcess(pi.Process, &code)
	return code, err
}

func main() {
	code, err := run()
	if err != nil {
		fmt.Fprintln(os.Stderr, "Codex Frame:", err, ". Use codex.exe for the standard terminal.")
	}
	os.Exit(int(code))
}
