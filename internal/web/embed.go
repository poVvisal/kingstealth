package web

import "embed"

// StaticFS bundles the compiled web control plane directly inside the Go binary.
//
//go:embed static/*
var StaticFS embed.FS
