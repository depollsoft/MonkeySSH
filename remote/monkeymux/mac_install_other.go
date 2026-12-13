//go:build !darwin

package main

import "errors"

func macManagementCommand([]string) error {
	return errors.New("signed helper management requires macOS")
}

func daemonExecutable() (string, func(), error) {
	exe, err := helperExecutable()
	return exe, func() {}, err
}
