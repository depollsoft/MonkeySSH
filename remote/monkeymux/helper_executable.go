package main

import (
	"os"
	"strconv"
	"strings"
)

// On Darwin a process launched through current pins this to its own build.
var helperExecutable = os.Executable

type parsedSemver struct {
	numbers []int
	pre     []string
}

func parseAnySemver(value string) (parsedSemver, bool) {
	if value == "" {
		return parsedSemver{}, false
	}
	coreAndPre := value
	if before, after, ok := strings.Cut(value, "+"); ok {
		if !validSemverSuffix(after) {
			return parsedSemver{}, false
		}
		coreAndPre = before
	}
	core := coreAndPre
	var pre []string
	if before, after, ok := strings.Cut(coreAndPre, "-"); ok {
		if !validSemverSuffix(after) {
			return parsedSemver{}, false
		}
		core = before
		pre = strings.Split(after, ".")
	}
	parts := strings.Split(core, ".")
	if len(parts) < 2 || len(parts) > 4 {
		return parsedSemver{}, false
	}
	numbers := make([]int, len(parts))
	for i, part := range parts {
		if part == "" {
			return parsedSemver{}, false
		}
		for j := 0; j < len(part); j++ {
			if part[j] < '0' || part[j] > '9' {
				return parsedSemver{}, false
			}
		}
		n, err := strconv.Atoi(part)
		if err != nil {
			return parsedSemver{}, false
		}
		numbers[i] = n
	}
	return parsedSemver{numbers: numbers, pre: pre}, true
}

func validSemverSuffix(value string) bool {
	if value == "" {
		return false
	}
	for _, part := range strings.Split(value, ".") {
		if part == "" {
			return false
		}
		for i := 0; i < len(part); i++ {
			c := part[i]
			if !((c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '-') {
				return false
			}
		}
	}
	return true
}

func anyVersionAtLeast(version, minimum string) bool {
	a, ok := parseAnySemver(version)
	if !ok {
		return false
	}
	b, ok := parseAnySemver(minimum)
	if !ok {
		return false
	}
	count := max(len(a.numbers), len(b.numbers))
	for i := 0; i < count; i++ {
		av, bv := 0, 0
		if i < len(a.numbers) {
			av = a.numbers[i]
		}
		if i < len(b.numbers) {
			bv = b.numbers[i]
		}
		if av != bv {
			return av > bv
		}
	}
	if len(a.pre) == 0 {
		return true
	}
	if len(b.pre) == 0 {
		return false
	}
	for i := 0; i < len(a.pre) && i < len(b.pre); i++ {
		av, bv := a.pre[i], b.pre[i]
		if av == bv {
			continue
		}
		an, aErr := strconv.Atoi(av)
		bn, bErr := strconv.Atoi(bv)
		if aErr == nil && bErr == nil {
			return an > bn
		}
		if aErr == nil {
			return false
		}
		if bErr == nil {
			return true
		}
		return av > bv
	}
	return len(a.pre) >= len(b.pre)
}

func validHelperVersion(value string) bool {
	parsed, ok := parseAnySemver(value)
	return ok && len(parsed.numbers) == 3 && !strings.ContainsAny(value, "-+")
}

func helperNewer(a, b string) bool {
	return validHelperVersion(a) && validHelperVersion(b) && !anyVersionAtLeast(b, a)
}
