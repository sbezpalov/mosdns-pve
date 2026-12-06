//go:build windows

package runtime

import "os/exec"

func configureCommand(*exec.Cmd) {}
