// Copyright (c) 2026 Ant Group Corporation.
// SPDX-License-Identifier: Apache-2.0

package server

import (
	"errors"
	"testing"

	api "github.com/inclusionAI/sandboxd/api/runtime/v1"
	"github.com/inclusionAI/sandboxd/config"
	"github.com/inclusionAI/sandboxd/pkg/errord"
)

func TestSeedRequestAdmission(t *testing.T) {
	cfg := config.RunscConfig{SeedHelper: "/runtime/runsc-seed", Platform: "slimvm"}
	req := &api.StartRequest{TemplateID: "warm", Envs: map[string]string{"CHILD": "1"}}
	if err := validateSeedRequest(req, cfg); err != nil {
		t.Fatal(err)
	}
	if err := validateSeedRequest(req, config.RunscConfig{}); !errors.Is(err, errord.ErrFailedPrecondition) {
		t.Fatalf("disabled seed fork: %v", err)
	}
	for _, req := range []*api.StartRequest{
		{Runtime: "runc"}, {Rootfs: &api.RootfsConfig{}}, {Mounts: []*api.Mount{{Target: "/work"}}},
		{CheckpointInfo: &api.CheckpointInfo{}}, {Command: []string{"sh"}}, {ProcessUser: &api.ProcessUser{}},
	} {
		req.TemplateID = "warm"
		if err := validateSeedRequest(req, cfg); !errors.Is(err, errord.ErrInvalidArgument) {
			t.Errorf("accepted incompatible request %v: %v", req, err)
		}
	}
}

func TestSeedRequestHostWorkspaceMount(t *testing.T) {
	cfg := config.RunscConfig{SeedHelper: "/runtime/runsc-seed", Platform: "kvm"}
	req := &api.StartRequest{TemplateID: "warm", Mounts: []*api.Mount{{
		Type: "bind", Target: "/data/work", Options: []string{"rw"},
		Source: &api.Mount_HostPath{HostPath: t.TempDir()},
	}}}
	if err := validateSeedRequest(req, cfg); err != nil {
		t.Fatalf("host workspace mount rejected: %v", err)
	}
	for _, mount := range []*api.Mount{
		{Type: "volume", Target: "/data/work", Source: &api.Mount_HostPath{HostPath: "volume-name"}},
		{Type: "bind", Target: "/", Source: &api.Mount_HostPath{HostPath: "/tmp/work"}},
		{Type: "bind", Target: "/data/../work", Source: &api.Mount_HostPath{HostPath: "/tmp/work"}},
		{Type: "bind", Target: "/data/work", Source: &api.Mount_HostPath{HostPath: "relative"}},
	} {
		req.Mounts = []*api.Mount{mount}
		if err := validateSeedRequest(req, cfg); !errors.Is(err, errord.ErrInvalidArgument) {
			t.Errorf("invalid workspace accepted: %v", mount)
		}
	}
}
