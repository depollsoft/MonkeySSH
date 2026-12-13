package main

import (
	"os"
	"strings"
)

// On Darwin a process launched through current pins this to its own build.
var helperExecutable = os.Executable

func validHelperVersion(value string) bool {
	parsed, ok := parseAnySemver(value)
	return ok && len(parsed.numbers) == 3 && !strings.ContainsAny(value, "-+")
}

func helperNewer(a, b string) bool {
	return validHelperVersion(a) && validHelperVersion(b) && !anyVersionAtLeast(b, a)
}
