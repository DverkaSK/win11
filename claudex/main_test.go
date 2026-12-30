package main

import (
	"bytes"
	"io"
	"testing"
	"testing/iotest"
)

func TestPaletteQueries(t *testing.T) {
	input := "Привет\x1b]10;?\x1b\\💬\x1b]11;?\a\x1b[48;2;68;68;68mTest\x1b]0;Title\x07\x1b]10;"
	want := "Привет💬\x1b[48;2;68;68;68mTest\x1b]0;Title\x07\x1b]10;"
	for _, r := range []io.Reader{bytes.NewBufferString(input), iotest.OneByteReader(bytes.NewBufferString(input))} {
		var dst bytes.Buffer
		if e := relay(&dst, r); e != nil || dst.String() != want {
			t.Fatalf("%q %v", dst.String(), e)
		}
	}
}
