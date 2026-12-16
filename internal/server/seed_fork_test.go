// Copyright (c) 2026 Ant Group Corporation.
// SPDX-License-Identifier: Apache-2.0

package server

import (
	"context"
	"errors"
	"path/filepath"
	"testing"

	api "github.com/inclusionAI/sandboxd/api/runtime/v1"
	"github.com/inclusionAI/sandboxd/config"
	"github.com/inclusionAI/sandboxd/pkg/errord"
	svc "github.com/inclusionAI/sandboxd/pkg/runtime"
	"github.com/stretchr/testify/require"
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

// Capture the complete service Start transaction without requiring host TAPs or KVM.
type seedStartHandler struct {
	svc.FakeRuntimeHandler
	config svc.StartConfig
	cancel context.CancelFunc
}

func (h *seedStartHandler) Start(_ context.Context, cfg svc.StartConfig) error {
	h.config = cfg
	if h.cancel != nil {
		h.cancel()
	}
	return nil
}

func TestSeedStartWithoutFilesystemPreparation(t *testing.T) {
	original := config.RuntimeResources[config.RuntimeNameRunsc]
	config.RuntimeResources[config.RuntimeNameRunsc] = []string{}
	t.Cleanup(func() { config.RuntimeResources[config.RuntimeNameRunsc] = original })
	for _, mode := range []string{"inherited", "workspace", "canceled"} {
		t.Run(mode, func(t *testing.T) {
			handler := &seedStartHandler{}
			s := newTestService(t, map[string]svc.Handler{config.RuntimeNameRunsc: handler})
			t.Cleanup(s.sandboxManager.Stop)
			s.config.RuntimeConfig.Runsc = config.RunscConfig{SeedHelper: "/runtime/runsc-seed", Platform: "kvm"}
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			if mode == "canceled" {
				handler.cancel = cancel
			}
			req := &api.StartRequest{SandboxID: "sbox-seed-" + mode, TemplateID: "warm", Envs: map[string]string{"CHILD": mode}}
			t.Cleanup(func() { s.sandboxManager.Delete(req.SandboxID) })
			if mode == "workspace" {
				req.Mounts = []*api.Mount{{Type: "bind", Target: "/work", Source: &api.Mount_HostPath{HostPath: t.TempDir()}, Options: []string{"rw"}}}
			}
			resp, err := s.Start(ctx, req)
			require.Equal(t, req.TemplateID, handler.config.TemplateID)
			require.Empty(t, handler.config.Rootfs)
			require.Empty(t, handler.config.Command)
			require.Empty(t, handler.config.Cwd)
			require.Equal(t, req.Mounts, handler.config.Mounts)
			require.Equal(t, []*api.KeyValue{{Key: "CHILD", Value: mode}}, handler.config.Envs)
			require.Equal(t, filepath.Join(s.config.RootDir, "containers", req.SandboxID, "stdout.log"), handler.config.Stdout)
			require.Empty(t, s.fsMgr.sandboxState, "seed children must not acquire ordinary rootfs ownership")
			if mode == "canceled" {
				require.ErrorIs(t, err, context.Canceled)
				_, err = s.sandboxManager.Get(req.SandboxID)
				require.ErrorIs(t, err, errord.ErrNotFound)
				_, err = s.sandboxManager.ReserveID(req.SandboxID)
				require.NoError(t, err, "rollback must release the child ID")
				s.sandboxManager.ReleaseID(req.SandboxID)
				return
			}
			require.NoError(t, err)
			require.Equal(t, int32(0), resp.Code)
			current, err := s.sandboxManager.Get(req.SandboxID)
			require.NoError(t, err)
			require.Equal(t, handler.config.Stdout, current.Metadata.Stdout)
		})
	}
}
