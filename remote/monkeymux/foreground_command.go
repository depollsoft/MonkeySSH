package main

import (
	"fmt"
	"os"
	"time"
)

// processTableForCommandNames lists the processes that command names are read
// from; tests replace it.
var processTableForCommandNames = readProcessTable

// processNameForMetadata returns the name that Linux keeps beside a process's
// command line, and nothing elsewhere: ps on macOS reads it from the command
// line. Tests override it.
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
		agent.name = processNameForMetadata(pgrp)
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
	processes, listed := processTableSnapshot(time.Now(), false)
	leader := processes[pgrp]
	// A list made earlier, for another window, can show the program that ran
	// before the one just inspected.
	if !listed || agentToolFromCommandName(commandNameFromProcessFields(leader.comm, leader.args)) == "" {
		agent = foregroundAgent{}
	}
	return commandNameForProcessGroupWithProcesses(pgrp, processes), agent
}
