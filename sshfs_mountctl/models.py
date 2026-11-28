"""Dataclasses for mount configuration and runtime status."""

from __future__ import annotations

from dataclasses import dataclass


@dataclass
class MountConfig:
    name: str
    remote: str
    mountpoint: str
    ssh_port: int = 0                # 0 = default (22 or ~/.ssh/config)
    identity_file: str = ""          # "" = default keys / ssh-agent
    retry_secs: int = 120
    connect_timeout: int = 10
    sshfs_opts: str = "reconnect,ServerAliveInterval=15,ServerAliveCountMax=3,cache=no"
    healthcheck_enabled: bool = False
    healthcheck_host: str = ""
    healthcheck_mode: str = "ping"   # "ping" | "tcp"
    healthcheck_port: int = 22
    healthcheck_fails: int = 3
    ping_timeout: int = 2
    notifications_enabled: bool = False
    group: str = ""
    # Reverse mount: export local_path to the remote and mount it there at the
    # path part of `remote`. `mountpoint` is unused (empty) for reverse mounts.
    reverse: bool = False
    local_path: str = ""

    def target_label(self) -> str:
        """Human-readable description of what is mounted where."""
        if self.reverse:
            return f"{self.local_path} ⇒ {self.remote}"
        return self.remote


@dataclass
class MountStatus:
    enabled: bool = False
    mounted: bool = False
    service_state: str = "inactive"  # "active" | "inactive" | "failed"
