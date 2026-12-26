package main

import (
	"cmp"
	"fmt"
	"os"
	"strings"
)

// processTableForCommandNames lists the processes that command names are read
// from; tests replace it.
var processTableForCommandNames = readProcessTable

// processNameForMetadata returns the name that Linux keeps beside a process's
// command line, and nothing elsewhere. Tests override it.
var processNameForMetadata = func(pid int) string {
	name, _ := os.ReadFile(fmt.Sprintf("/proc/%d/comm", pid))
	return string(name)
}

// foregroundAgent identifies the process that leads a window's foreground
// process group and gave the group an agent's name. Such a leader names its
// group whatever else runs in it, so while it runs on unchanged, a refresh keeps
// the name without listing processes.
type foregroundAgent struct {
	settledAgent
	// A process can take another name, or run another program, without a new
	// command line.
	name, image string
}

// inspectForegroundAgent returns an identity that matches no other when part of
// it cannot be read. That is always so on Windows; see inspectSettledAgent.
func inspectForegroundAgent(pgrp int) foregroundAgent {
	agent := foregroundAgent{settledAgent: inspectSettledAgent(pgrp)}
	if !agent.started.IsZero() {
		// Without a separate name, ps shows the first argument.
		agent.name = cmp.Or(processNameForMetadata(pgrp), agent.command[0])
		agent.image = processImageIdentityForMetadata(pgrp)
	}
	return agent
}

func (a foregroundAgent) unchangedSince(known foregroundAgent) bool {
	return a.sameProcess(known.settledAgent) && a.name == known.name &&
		a.image != "" && a.image == known.image
}

// recheckAgentCommand returns the command name of group pgrp, last known to be
// the agent command, and the process to compare with at the next recheck.
func recheckAgentCommand(pgrp int, command string, known foregroundAgent) (string, foregroundAgent) {
	agent := inspectForegroundAgent(pgrp)
	if agent.unchangedSince(known) {
		return command, agent
	}
	command = commandNameForProcessGroup(pgrp)
	// The list can show the process before or after it ran what was inspected,
	// and the name can come from another process in the group.
	if commandNameFromProcessFields(agent.name, strings.Join(agent.command, " ")) != command {
		agent = foregroundAgent{}
	}
	return command, agent
}
